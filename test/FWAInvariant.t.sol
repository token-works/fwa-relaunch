// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";
import {MockVRFCoordinator} from "./FWA.t.sol";

/// @dev Drives the FWA pool with bounded, always-valid actions so the invariant runner can
///      explore deposit/acquisition/claim/withdraw sequences. Acquisitions are fully concurrent: `acquisition`
///      requests AND fulfills in one call (happy path), while `requestAcquisition` leaves an acquisition
///      pending so `fulfillPending` / `cancelPending` can exercise concurrent in-flight acquisitions,
///      live-weight selection, and the cancel-and-refund path.
contract FWAHandler is Test {
    FWA internal pool;
    MockVRFCoordinator internal wrapper;
    MockERC721 internal nft;

    address[] internal actors;
    uint256[] internal listingIds;
    uint256[] internal pendingRequests; // requestIds of acquisitions currently left pending
    uint256 internal nextTokenId = 1;

    // Ghost counters, surfaced for assertions / debugging.
    uint256 public deposits;
    uint256 public acquisitions;
    uint256 public acquisitionRequests;
    uint256 public acquisitionFulfillments;
    uint256 public acquisitionCancellations;
    uint256 public nftClaims;
    uint256 public ethClaims;
    uint256 public finalizations;
    uint256 public listingWithdrawals;

    uint256 internal constant MAX_LISTINGS = 64; // bound array growth and per-check loops
    uint256 internal constant MAX_PENDING = 32; // bound concurrent in-flight acquisitions

    constructor(FWA _fwa, MockVRFCoordinator _wrapper, MockERC721 _nft) {
        pool = _fwa;
        wrapper = _wrapper;
        nft = _nft;
        actors.push(makeAddr("h_alice"));
        actors.push(makeAddr("h_bob"));
        actors.push(makeAddr("h_carol"));
        actors.push(makeAddr("h_dave"));
    }

    /*//////////////////////////////////////////////////////////////
                                ACTIONS
    //////////////////////////////////////////////////////////////*/

    function deposit(uint256 actorSeed, uint256 value) external {
        if (listingIds.length >= MAX_LISTINGS) return;

        address actor = _actor(actorSeed);
        value = bound(value, 0.01 ether, 100 ether);

        uint256 tokenId = nextTokenId++;
        nft.mint(actor, tokenId);
        vm.deal(actor, actor.balance + value);

        vm.startPrank(actor);
        nft.approve(address(pool), tokenId);
        try pool.listNFT{value: value}(address(nft), tokenId) returns (uint256 id) {
            listingIds.push(id);
            deposits++;
        } catch {}
        vm.stopPrank();
    }

    /// @dev Happy path: request and fulfill in one action, leaving no pending acquisition.
    function acquisition(uint256 word) external {
        if (pool.totalWeight() == 0) return;

        address purchaser = _actor(word);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(purchaser, purchaser.balance + total);

        vm.prank(purchaser);
        uint256 reqId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), reqId, word);
        acquisitions++;
    }

    /// @dev Request an acquisition and leave it pending, so multiple acquisitions can be in flight at once.
    function requestAcquisition(uint256 word) external {
        if (pool.totalWeight() == 0) return;
        if (pendingRequests.length >= MAX_PENDING) return;

        address purchaser = _actor(word);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(purchaser, purchaser.balance + total);

        vm.prank(purchaser);
        uint256 reqId = pool.acquire{value: total}(0, 0);
        pendingRequests.push(reqId);
        acquisitionRequests++;
    }

    /// @dev Fulfill a pending acquisition. Never reverts: it selects against the live pool, or refunds
    ///      the purchaser if the pool emptied out from under it.
    function fulfillPending(uint256 seed, uint256 word) external {
        uint256 len = pendingRequests.length;
        if (len == 0) return;
        uint256 idx = seed % len;
        wrapper.fulfill(address(pool), pendingRequests[idx], word);
        _removePendingAt(idx);
        acquisitionFulfillments++;
    }

    /// @dev Cancel a pending acquisition after its timeout, refunding the purchaser's escrowed fee.
    function cancelPending(uint256 seed) external {
        uint256 len = pendingRequests.length;
        if (len == 0) return;
        uint256 idx = seed % len;
        vm.roll(block.number + pool.selectionTimeoutBlocks()); // make the acquisition stale
        pool.cancelAcquisition(pendingRequests[idx]);
        _removePendingAt(idx);
        acquisitionCancellations++;
    }

    function keepNFT(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Allocated);
        if (id == 0) return;
        (,, address purchaser,,,,,,,,) = pool.listings(id);
        vm.prank(purchaser);
        pool.keepNFT(id);
        nftClaims++;
    }

    function acceptDepositorBid(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Allocated);
        if (id == 0) return;
        (,, address purchaser,,,,,,,,) = pool.listings(id);
        vm.prank(purchaser);
        pool.acceptDepositorBid(id);
        ethClaims++;
    }

    function finalize(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Allocated);
        if (id == 0) return;
        vm.warp(block.timestamp + pool.finalizeWindow() + 1);
        pool.finalizeUnsettled(id);
        finalizations++;
    }

    /// @dev Depositor resolves a allocated listing themselves after the purchaser's claim window lapses,
    ///      keeping the ETH (NFT to purchaser). Mirrors `keepNFT` economics.
    function depositorReclaimBacking(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Allocated);
        if (id == 0) return;
        vm.warp(block.timestamp + pool.settlementWindow() + 1);
        (, address depositor,,,,,,,,,) = pool.listings(id);
        vm.prank(depositor);
        pool.depositorReclaimBacking(id);
    }

    /// @dev Depositor resolves a allocated listing themselves, reclaiming the NFT (purchaser gets the
    ///      settlementDiscount). Mirrors `acceptDepositorBid` economics.
    function depositorReclaimNFT(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Allocated);
        if (id == 0) return;
        vm.warp(block.timestamp + pool.settlementWindow() + 1);
        (, address depositor,,,,,,,,,) = pool.listings(id);
        vm.prank(depositor);
        pool.depositorReclaimNFT(id);
    }

    function withdrawListing(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Active);
        if (id == 0) return;
        vm.roll(block.number + pool.maxCallbackDelayBlocks() + 1); // clear any acquisition's withdrawal lock
        (, address depositor,,,,,,,,,) = pool.listings(id);
        vm.prank(depositor);
        pool.withdrawListing(id);
        listingWithdrawals++;
    }

    function withdrawEarnings(uint256 seed) external {
        address actor = _actor(seed);
        if (pool.feeCredit(actor) == 0) return;
        vm.prank(actor);
        pool.withdrawEarnings();
    }

    /// @dev Harvest an active listing's accrued fees in place (listing stays in the pool).
    function claimListingFees(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Active);
        if (id == 0) return;
        if (pool.pendingFees(id) == 0) return; // nothing to harvest -> would revert NoEarnings
        (, address depositor,,,,,,,,,) = pool.listings(id);
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(depositor);
        pool.claimListingFees(ids);
    }

    /// @dev Re-price an active listing's backing (increase or decrease), exercising the tree
    ///      re-weighting, pool-total deltas, fee re-checkpoint, and ETH top-up/refund.
    function updateBacking(uint256 seed, uint256 newBacking) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Active);
        if (id == 0) return;
        vm.roll(block.number + pool.maxCallbackDelayBlocks() + 1); // clear any acquisition's lock window
        (, address depositor,,,, uint256 oldBacking,,,,,) = pool.listings(id);
        newBacking = bound(newBacking, 0.01 ether, 100 ether);
        if (newBacking < 0.01 ether) return; // below FWA.minBacking default (getter dropped); would revert; skip
        uint256 topUp = newBacking > oldBacking ? newBacking - oldBacking : 0;
        vm.deal(depositor, depositor.balance + topUp);
        vm.prank(depositor);
        pool.updateBacking{value: topUp}(id, newBacking);
    }

    function payoutFees() external {
        if (pool.accruedOwnerFees() == 0) return;
        pool.payoutFees(); // permissionless; sends to the configured payout address
    }

    /// @dev Try to seize the grand-listing top for an active listing, exercising takeover (settling
    ///      the outgoing holder's pot), the self-claim no-op, and the threshold revert path.
    function claimTop(uint256 seed) external {
        uint256 id = _findByStatus(seed, FWA.ListingStatus.Active);
        if (id == 0) return;
        (, address depositor,,,,,,,,,) = pool.listings(id);
        vm.prank(depositor);
        try pool.claimTopSpot(id) {} catch {}
    }

    /*//////////////////////////////////////////////////////////////
                             INTROSPECTION
    //////////////////////////////////////////////////////////////*/

    function listingCount() external view returns (uint256) {
        return listingIds.length;
    }

    function listingIdAt(uint256 i) external view returns (uint256) {
        return listingIds[i];
    }

    function pendingCount() external view returns (uint256) {
        return pendingRequests.length;
    }

    function pendingAt(uint256 i) external view returns (uint256) {
        return pendingRequests[i];
    }

    function actorCount() external pure returns (uint256) {
        return 4;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _removePendingAt(uint256 idx) internal {
        uint256 last = pendingRequests.length - 1;
        if (idx != last) pendingRequests[idx] = pendingRequests[last];
        pendingRequests.pop();
    }

    /// @dev First listing (scanning from a seeded offset) in the requested status, or 0.
    function _findByStatus(uint256 seed, FWA.ListingStatus want) internal view returns (uint256) {
        uint256 n = listingIds.length;
        if (n == 0) return 0;
        uint256 start = seed % n;
        for (uint256 k; k < n; ++k) {
            uint256 id = listingIds[(start + k) % n];
            (,,,,,,,,,, FWA.ListingStatus status) = pool.listings(id);
            if (status == want) return id;
        }
        return 0;
    }
}

/// @dev Invariant suite: the contract must stay solvent and its accounting accumulators must
///      stay consistent across any sequence of actions.
contract FWAInvariant is Test {
    FWA internal pool;
    MockVRFCoordinator internal wrapper;
    MockERC721 internal nft;
    FWAHandler internal handler;

    function setUp() public {
        wrapper = new MockVRFCoordinator();
        pool = new FWA(address(wrapper), 1, bytes32(0)); // owner == this contract
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true); // open the game (deploy starts in the loading phase)
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false); // allow the handler's mock collection
        nft = new MockERC721();
        handler = new FWAHandler(pool, wrapper, nft);

        targetContract(address(handler));
    }

    /// @notice The contract balance always covers every ETH obligation: backing still owed on
    ///         Active and Allocated-but-unclaimed listings, all outstanding fee credits, and every
    ///         pending acquisition's escrowed acquisition fee (refundable on cancel, distributable on acquisition).
    function invariant_Solvent() public view {
        uint256 liabilities;

        uint256 n = handler.listingCount();
        for (uint256 i; i < n; ++i) {
            uint256 id = handler.listingIdAt(i);
            (,,,,, uint256 value,,,,, FWA.ListingStatus status) = pool.listings(id);
            if (status == FWA.ListingStatus.Active || status == FWA.ListingStatus.Allocated) {
                liabilities += value;
            }
        }

        uint256 m = handler.actorCount();
        for (uint256 i; i < m; ++i) {
            liabilities += pool.feeCredit(handler.actorAt(i));
        }
        liabilities += pool.feeCredit(pool.owner()); // retained settlementDiscounts with no active EV land here

        uint256 p = handler.pendingCount();
        for (uint256 i; i < p; ++i) {
            (,, uint256 priceEscrowed,, FWA.AcquisitionStatus st) = pool.acquisitions(handler.pendingAt(i));
            if (st == FWA.AcquisitionStatus.Pending) liabilities += priceEscrowed;
        }

        liabilities += pool.accruedOwnerFees(); // protocol fees held until the owner claims them
        liabilities += pool.topListingPot(); // accrued topListingShare owed to the current top holder
        liabilities += pool.tokenBuyAllowanceTotal(); // ETH earmarked for purchasers' FWAToken buys (Mechanism 1)
        liabilities += pool.vrfReserve(); // collected VRF service fees held for the subscription top-up

        assertGe(address(pool).balance, liabilities, "insolvent: balance < obligations");
    }

    /// @notice The segment-tree root equals the tracked total weight.
    function invariant_TreeRootEqualsTotalWeight() public view {
        assertEq(pool.treeRootWeight(), pool.totalWeight(), "tree root != totalWeight");
    }

    /// @notice `weightedBackingTotal` and `activeListingCount` match a fresh scan of active listings.
    function invariant_AccountingConsistent() public view {
        uint256 recomputedWV;
        uint256 active;
        uint256 totalW;

        uint256 n = handler.listingCount();
        for (uint256 i; i < n; ++i) {
            uint256 id = handler.listingIdAt(i);
            (,,,, uint256 weight, uint256 value,,,,, FWA.ListingStatus status) = pool.listings(id);
            if (status == FWA.ListingStatus.Active) {
                recomputedWV += weight * value;
                totalW += weight;
                active++;
            }
        }

        assertEq(recomputedWV, pool.weightedBackingTotal(), "weightedBackingTotal drift");
        assertEq(totalW, pool.totalWeight(), "totalWeight drift");
        assertEq(active, pool.activeListingCount(), "activeListingCount drift");
        // Equal-per-listing weighting: every active listing contributes a flat 1 fee share.
        assertEq(pool.feeShareTotal(), active, "feeShareTotal != activeListingCount (equal weighting)");
    }

    /// @notice The top id is always either vacant (0) or an Active listing — it is never left
    ///         pointing at a allocated/withdrawn listing (which would strand or misattribute the pot).
    function invariant_TopIsVacantOrActive() public view {
        uint256 id = pool.topListingId();
        if (id == 0) {
            assertEq(pool.topListingPot(), 0, "vacant top must hold no pot");
            return;
        }
        (,,,,,,,,,, FWA.ListingStatus status) = pool.listings(id);
        assertEq(uint256(status), uint256(FWA.ListingStatus.Active), "top points at a non-active listing");
    }

    /// @notice Every requestId the handler tracks as pending really is a Pending acquisition — no acquisition
    ///         is silently fulfilled or cancelled while still counted as in-flight (which would
    ///         throw off the escrow accounting in `invariant_Solvent`).
    function invariant_PendingAcquisitionsConsistent() public view {
        uint256 p = handler.pendingCount();
        for (uint256 i; i < p; ++i) {
            (,,,, FWA.AcquisitionStatus st) = pool.acquisitions(handler.pendingAt(i));
            assertEq(uint256(st), uint256(FWA.AcquisitionStatus.Pending), "tracked acquisition not pending");
        }
    }
}
