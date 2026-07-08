// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {FWAToken} from "../src/FWAToken.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";
import {MockVRFCoordinator} from "./FWA.t.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IAllowanceTransfer} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IAllowanceTransfer.sol";

/// @dev Drives the FWAToken emission + claim paths with bounded, valid actions. The v4 swap paths are
///      intentionally out of scope (buying only ADDS FWAToken to FWA, so it can't threaten solvency);
///      FWAToken is wired with dummy pool addresses and `forcedTokenShareBps`/`protocolFeeToTokenBps` at 0,
///      so emission distribution (Mechanism 2 √value + Mechanism 3 purchaser epochs) and its claims
///      are what get fuzzed. The invariant asserts FWA never owes more FWAToken than it holds.
contract TokenHandler is Test {
    FWA internal pool;
    FWAToken internal token;
    MockVRFCoordinator internal wrapper;
    MockERC721 internal nft;

    address[] public actors;
    uint256[] public listingIds;
    uint256 internal nextTokenId = 1;
    uint256 internal constant MAX_LISTINGS = 32;

    constructor(FWA _fwa, FWAToken _token, MockVRFCoordinator _wrapper, MockERC721 _nft) {
        pool = _fwa;
        token = _token;
        wrapper = _wrapper;
        nft = _nft;
        actors.push(makeAddr("f_alice"));
        actors.push(makeAddr("f_bob"));
        actors.push(makeAddr("f_carol"));
        actors.push(makeAddr("f_dave"));
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function listingCount() external view returns (uint256) {
        return listingIds.length;
    }

    function listingIdAt(uint256 i) external view returns (uint256) {
        return listingIds[i];
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _activeOwnedBy(uint256 seed) internal view returns (uint256 id, address depositor) {
        uint256 n = listingIds.length;
        for (uint256 k = 0; k < n; k++) {
            uint256 cand = listingIds[(seed + k) % n];
            (, address dep,,,,,,,,, FWA.ListingStatus status) = pool.listings(cand);
            if (status == FWA.ListingStatus.Active) return (cand, dep);
        }
        return (0, address(0));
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
        } catch {}
        vm.stopPrank();
    }

    function updateValue(uint256 seed, uint256 newBacking) external {
        (uint256 id, address dep) = _activeOwnedBy(seed);
        if (id == 0) return;
        newBacking = bound(newBacking, 0.01 ether, 100 ether);
        vm.roll(block.number + pool.maxCallbackDelayBlocks() + 1);
        vm.deal(dep, dep.balance + newBacking);
        vm.prank(dep);
        try pool.updateBacking{value: newBacking}(id, newBacking) {} catch {}
    }

    function withdraw(uint256 seed) external {
        (uint256 id, address dep) = _activeOwnedBy(seed);
        if (id == 0) return;
        vm.roll(block.number + pool.maxCallbackDelayBlocks() + 1);
        vm.prank(dep);
        try pool.withdrawListing(id) {} catch {}
    }

    function acquisition(uint256 word) external {
        if (pool.totalWeight() == 0) return;
        address purchaser = _actor(word);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(purchaser, purchaser.balance + total);
        vm.prank(purchaser);
        try pool.acquire{value: total}(0, 0) returns (uint256 reqId) {
            wrapper.fulfill(address(pool), reqId, word);
        } catch {}
    }

    function warpTime(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1 hours, 2 days));
    }

    function claimDepositorTokens(uint256 seed) external {
        (uint256 id, address dep) = _activeOwnedBy(seed);
        if (id == 0) return;
        uint256[] memory ids = new uint256[](1);
        ids[0] = id;
        vm.prank(dep);
        try pool.claimDepositorTokens(ids) {} catch {}
    }

    function withdrawTokens(uint256 seed) external {
        address actor = _actor(seed);
        vm.prank(actor);
        try pool.withdrawTokens() {} catch {}
    }

    function claimEpochTokens(uint256 seed, uint256 epochSeed) external {
        address actor = _actor(seed);
        uint256 cur = (block.timestamp - pool.emissionStart()) / 1 days;
        if (cur == 0) return;
        uint256 e = epochSeed % cur;
        uint256[] memory es = new uint256[](1);
        es[0] = e;
        vm.prank(actor);
        try pool.claimEpochTokens(es) {} catch {}
    }
}

contract FWATokenInvariantTest is Test {
    FWA internal pool;
    FWAToken internal token;
    MockVRFCoordinator internal wrapper;
    MockERC721 internal nft;
    TokenHandler internal handler;

    uint256 constant SUPPLY = 1_000_000_000 ether;
    uint256 constant DEPOSITOR_BUCKET = 150_000_000 ether;
    uint256 constant PURCHASER_BUCKET = 150_000_000 ether;
    uint256 constant EMISSION_DAYS = 15;

    function setUp() public {
        wrapper = new MockVRFCoordinator();
        nft = new MockERC721();
        pool = new FWA(address(wrapper), 1, bytes32(0));

        // FWAToken as a plain emission token; pool addresses are dummies (swap paths are out of scope).
        address dummyPM = makeAddr("dummyPoolManager");
        address dummyHook = makeAddr("dummyHook");
        token = new FWAToken(
            "FWA",
            "FWA",
            SUPPLY,
            0,
            dummyHook,
            IPoolManager(dummyPM),
            IPositionManager(payable(address(0xBEEF))),
            IAllowanceTransfer(address(0xBEEF))
        );

        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 0);
        pool.setToken(address(token), dummyPM, dummyHook);
        token.setDistributor(address(pool), true);
        token.transfer(address(pool), DEPOSITOR_BUCKET + PURCHASER_BUCKET);
        pool.setEmission(DEPOSITOR_BUCKET, PURCHASER_BUCKET);
        pool.setForcedTokenShareBps(0); // no surcharge -> FWAToken buys (no swap path touched)
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true); // starts the emission clock

        handler = new TokenHandler(pool, token, wrapper, nft);
        targetContract(address(handler));
    }

    /// @notice FWA always holds at least the FWAToken it owes: depositor pending (√value accumulator) +
    ///         settled depositor credit + every still-claimable purchaser-pot share. Buys/burns are
    ///         excluded by construction (no swap path), so this isolates the emission accounting.
    function invariant_TokenSolvent() public view {
        uint256 obligations;

        uint256 n = handler.listingCount();
        for (uint256 i; i < n; ++i) {
            obligations += pool.pendingDepositorTokens(handler.listingIdAt(i));
        }

        uint256 m = handler.actorCount();
        for (uint256 i; i < m; ++i) {
            obligations += pool.tokenCredit(handler.actors(i));
        }

        // Purchaser pots: every (day, actor) with acquisitions that hasn't been claimed is still owed.
        uint256 pot = pool.purchaserDailyPot();
        if (pot != 0) {
            for (uint256 e; e < EMISSION_DAYS; ++e) {
                uint256 acquisitions = pool.acquisitionsInEpoch(e);
                if (acquisitions == 0) continue;
                for (uint256 i; i < m; ++i) {
                    address actor = handler.actors(i);
                    if (pool.purchaserClaimed(e, actor)) continue;
                    obligations += pot * pool.userAcquisitionsInEpoch(e, actor) / acquisitions;
                }
            }
        }

        assertGe(token.balanceOf(address(pool)), obligations, "FWA insolvent: balance < obligations");
    }
}
