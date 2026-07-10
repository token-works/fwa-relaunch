// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";
import {VRFV2PlusClient} from "@chainlink/contracts/src/v0.8/vrf/dev/libraries/VRFV2PlusClient.sol";

/// @dev Minimal stand-in for the VRF v2.5 SUBSCRIPTION coordinator. Records requests, models a native
///      subscription balance so under-funding (fail-closed) can be exercised, and lets tests deliver
///      randomness back through the consumer's callback (authorized as the coordinator). It does NOT
///      deduct the real fulfillment cost from the balance — tests that need that assert around
///      `fundSubscriptionWithNative` / `getSubscription` directly.
contract MockVRFCoordinator {
    uint256 public nextRequestId = 1;
    uint256 public lastRequestId;
    uint256 public nextSubId = 1;

    mapping(uint256 => uint96) public subNative; // subId => native balance
    mapping(uint256 => mapping(address => bool)) public consumers;

    /// @notice When >0, `requestRandomWords` reverts unless the sub's native balance is at least this
    ///         (simulates the coordinator's fail-closed "insufficient balance" check). 0 disables.
    uint96 public minBalanceForRequest;

    function setMinBalanceForRequest(uint96 v) external {
        minBalanceForRequest = v;
    }

    function createSubscription() external returns (uint256 subId) {
        subId = nextSubId++;
    }

    function addConsumer(uint256 subId, address consumer) external {
        consumers[subId][consumer] = true;
    }

    function fundSubscriptionWithNative(uint256 subId) external payable {
        subNative[subId] += uint96(msg.value);
    }

    function getSubscription(uint256 subId)
        external
        view
        returns (uint96 balance, uint96 nativeBalance, uint64 reqCount, address owner, address[] memory consumerList)
    {
        return (0, subNative[subId], 0, address(this), new address[](0));
    }

    function requestRandomWords(VRFV2PlusClient.RandomWordsRequest calldata req)
        external
        returns (uint256 requestId)
    {
        if (minBalanceForRequest != 0 && subNative[req.subId] < minBalanceForRequest) {
            revert("VRF: insufficient balance");
        }
        requestId = nextRequestId++;
        lastRequestId = requestId;
    }

    function fulfill(address consumer, uint256 requestId, uint256 randomWord) external {
        uint256[] memory words = new uint256[](1);
        words[0] = randomWord;
        FWA(consumer).rawFulfillRandomWords(requestId, words);
    }
}

/// @dev An ERC721 whose transfers can be toggled to revert — stands in for a pausable,
///      non-standard, or maliciously self-authored collection. Starts deliverable so deposits
///      succeed; flip `reverting` on to simulate the collection breaking before resolution.
///      Overriding `transferFrom` also breaks `safeTransferFrom` (it routes through it in Solady).
contract MockRevertingERC721 is MockERC721 {
    bool public reverting;

    function setReverting(bool v) external {
        reverting = v;
    }

    function transferFrom(address from, address to, uint256 id) public payable override {
        require(!reverting, "NFT_TRANSFER_REVERT");
        super.transferFrom(from, to, id);
    }
}

contract FWATest is Test {
    // Mirrors of FWA constants/config defaults whose public getters were dropped for bytecode size.
    uint256 internal constant INVERSE_WEIGHT_NUMERATOR = 1e36;
    uint256 internal constant MIN_SETTLEMENT_DISCOUNT_BPS = 5_000;
    uint256 internal constant MAX_WINDOW_BLOCKS = 7_200;
    uint256 internal constant SURCHARGE_BPS = 1_000;
    uint256 internal constant REQUEST_CONFIRMATIONS = 3;
    uint256 internal constant MAX_ACQUISITIONS_PER_TX = 5;
    uint256 internal constant SUB_ID = 1; // the subId setUp constructs the pool with

    FWA internal pool;
    MockVRFCoordinator internal wrapper;
    MockERC721 internal nft;

    address internal owner = address(this);
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal purchaser = makeAddr("purchaser");

    uint256 internal nextTokenId = 1;

    /// @dev Mirrors the removed FWA.quoteAcquisitionPriceBatch (dropped for bytecode size):
    /// count * (acquisitionFee + vrfServiceFee).
    function _quoteBatch(uint256 count) internal view returns (uint256) {
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        return count * total;
    }

    function setUp() public {
        wrapper = new MockVRFCoordinator();
        pool = new FWA(address(wrapper), 1, bytes32(0));
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true); // open the game (deploy starts in the loading phase)
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false); // allow any collection; whitelist behaviour has dedicated tests
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 0); // isolate the equal fee-split here; grand-listing tests re-enable it
        // Disable the (now non-zero) default backing floor so the many small/fuzzed-backing tests here
        // exercise their target mechanics unimpeded; the default floor is covered by its own test.
        pool.setUint(FWAConfigKeys.MIN_BACKING, 0);
        nft = new MockERC721();

        vm.deal(alice, 1_000 ether);
        vm.deal(bob, 1_000 ether);
        vm.deal(carol, 1_000 ether);
        vm.deal(purchaser, 1_000 ether);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    /// @dev Mint a fresh token to `depositor`, approve the pool, and deposit it as a listing.
    ///      Acquisition weight is the backing value, so `value` alone parameterizes a listing.
    function _deposit(address depositor, uint256 value) internal returns (uint256 listingId, uint256 tokenId) {
        tokenId = nextTokenId++;
        nft.mint(depositor, tokenId);
        vm.deal(depositor, depositor.balance + value); // top up so large fuzz backings are affordable
        vm.startPrank(depositor);
        nft.approve(address(pool), tokenId);
        listingId = pool.listNFT{value: value}(address(nft), tokenId);
        vm.stopPrank();
    }

    /// @dev Acquisition an acquisition and force the VRF to land on `randomWord`. Returns the listingId won.
    function _acquisitionTo(uint256 randomWord) internal returns (uint256 listingId) {
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, randomWord);
        (,,, listingId,) = pool.acquisitions(requestId);
    }

    function _drawStatus(uint256 requestId) internal view returns (FWA.AcquisitionStatus) {
        (,,,, FWA.AcquisitionStatus status) = pool.acquisitions(requestId);
        return status;
    }

    /// @dev Advance past the exit gate of the most recent acquisition (blocks withdrawals/re-prices
    ///      while an honorable VRF word could still exist). The gate reopens strictly after
    ///      `lastSelectionBlock + maxCallbackDelayBlocks`, so roll one block past that horizon.
    function _clearWithdrawLock() internal {
        vm.roll(block.number + pool.maxCallbackDelayBlocks() + 1);
    }

    function _status(uint256 listingId) internal view returns (FWA.ListingStatus) {
        (,,,,,,,,,, FWA.ListingStatus status) = pool.listings(listingId);
        return status;
    }

    function _listingValue(uint256 listingId) internal view returns (uint256 value) {
        (,,,,, value,,,,,) = pool.listings(listingId);
    }

    function _listingWeight(uint256 listingId) internal view returns (uint256 weight) {
        (,,,, weight,,,,,,) = pool.listings(listingId);
    }

    function _listingFeeShare(uint256 listingId) internal view returns (uint256 feeShare) {
        (,,,,,, feeShare,,,,) = pool.listings(listingId);
    }

    function _listingPurchaser(uint256 listingId) internal view returns (address purchaser) {
        (,, purchaser,,,,,,,,) = pool.listings(listingId);
    }

    function _drawnAt(uint256 listingId) internal view returns (uint64 allocatedAt) {
        (,,,,,,,,, allocatedAt,) = pool.listings(listingId);
    }

    /// @dev Inverse selection weight for a backing value, mirroring the contract.
    function _weight(uint256 value) internal view returns (uint256) {
        return INVERSE_WEIGHT_NUMERATOR / value;
    }

    /// @dev Fee-distribution share key: a flat 1 per listing (equal-per-listing split).
    function _feeShare(uint256) internal pure returns (uint256) {
        return 1;
    }

    /*//////////////////////////////////////////////////////////////
                            1. DEPOSIT
    //////////////////////////////////////////////////////////////*/

    function test_Deposit_EscrowsNFTAndETH_UpdatesAccumulators() public {
        (uint256 listingId, uint256 tokenId) = _deposit(alice, 5 ether);

        assertEq(nft.ownerOf(tokenId), address(pool), "NFT escrowed");
        assertEq(address(pool).balance, 5 ether, "backing escrowed");
        // Inverse selection weight: weight == NUM / value; EV contribution == weight * value (≈ NUM).
        assertEq(pool.totalWeight(), _weight(5 ether), "totalWeight == NUM/value");
        assertEq(pool.weightedBackingTotal(), _weight(5 ether) * 5 ether, "weightedBackingTotal == weight*value");
        assertEq(pool.activeListingCount(), 1);
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Active));
    }

    function test_Deposit_RevertsOnZeroBacking() public {
        uint256 tokenId = nextTokenId++;
        nft.mint(alice, tokenId);
        vm.startPrank(alice);
        nft.approve(address(pool), tokenId);
        vm.expectRevert(FWA.ZeroBacking.selector);
        pool.listNFT{value: 0}(address(nft), tokenId);
        vm.stopPrank();
    }

    function test_MinBacking_RevertsBelowFloor() public {
        pool.setUint(FWAConfigKeys.MIN_BACKING, 1 ether);

        uint256 tokenId = nextTokenId++;
        nft.mint(alice, tokenId);
        vm.startPrank(alice);
        nft.approve(address(pool), tokenId);
        vm.expectRevert(FWA.BelowMinBacking.selector);
        pool.listNFT{value: 1 ether - 1}(address(nft), tokenId);
        vm.stopPrank();
    }

    function test_MinBacking_AllowsAtOrAboveFloor() public {
        pool.setUint(FWAConfigKeys.MIN_BACKING, 1 ether);
        (uint256 listingId,) = _deposit(alice, 1 ether); // exactly at the floor
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Active));
    }

    function test_MinBacking_DefaultIsNonZeroFloor() public {
        // Fresh pool (this suite's setUp zeroes the floor): the contract ships with a non-zero default
        // floor, which raises the capital cost of sybil dust fee-farming.
        FWA fresh = new FWA(address(wrapper), 1, bytes32(0));
        fresh.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);
        // (No direct getter — the floor's presence is proven by the BelowMinBacking revert below.)

        uint256 tokenId = nextTokenId++;
        nft.mint(alice, tokenId);
        vm.startPrank(alice);
        nft.approve(address(fresh), tokenId);
        vm.expectRevert(FWA.BelowMinBacking.selector);
        fresh.listNFT{value: 0.01 ether - 1}(address(nft), tokenId);
        vm.stopPrank();
    }

    function test_MinBacking_ZeroDisablesFloor() public {
        // setUp already set the floor to 0; a 1-wei backing is accepted.
        (uint256 listingId,) = _deposit(alice, 1);
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Active));
    }

    function test_SetMinBacking_OnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert(); // solady Ownable: Unauthorized
        pool.setUint(FWAConfigKeys.MIN_BACKING, 1 ether);
    }

    /*//////////////////////////////////////////////////////////////
                          COLLECTION WHITELIST
    //////////////////////////////////////////////////////////////*/

    /// @dev Mint + approve a token and attempt a deposit as `alice`, returning the raw call result
    ///      so a test can assert success or a specific revert without the `_deposit` helper.
    function _tryDeposit(address collection, uint256 value) internal returns (bool ok, bytes memory ret) {
        uint256 tokenId = nextTokenId++;
        MockERC721(collection).mint(alice, tokenId);
        vm.deal(alice, alice.balance + value);
        vm.startPrank(alice);
        MockERC721(collection).approve(address(pool), tokenId);
        (ok, ret) = address(pool).call{value: value}(
            abi.encodeCall(pool.listNFT, (collection, tokenId))
        );
        vm.stopPrank();
    }

    function test_Whitelist_DefaultEnabledOnDeploy() public {
        // A fresh deploy (independent of this suite's setUp, which disables the list) gates deposits.
        FWA fresh = new FWA(address(wrapper), 1, bytes32(0));
        // (No direct getter — the default-on gate is proven by the CollectionNotWhitelisted revert below.)

        uint256 tokenId = nextTokenId++;
        nft.mint(alice, tokenId);
        vm.startPrank(alice);
        nft.approve(address(fresh), tokenId);
        vm.expectRevert(FWA.CollectionNotWhitelisted.selector);
        fresh.listNFT{value: 1 ether}(address(nft), tokenId);
        vm.stopPrank();
    }

    function test_Whitelist_BlocksNonWhitelistedDeposit() public {
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);
        (bool ok, bytes memory ret) = _tryDeposit(address(nft), 1 ether);
        assertFalse(ok, "non-whitelisted deposit reverts");
        assertEq(bytes4(ret), FWA.CollectionNotWhitelisted.selector, "CollectionNotWhitelisted");
    }

    /// @dev One-element wrapper for the batch whitelist setter (the singular variant was dropped
    ///      for bytecode size).
    function _setWhitelisted(address collection, bool allowed) internal {
        address[] memory cols = new address[](1);
        cols[0] = collection;
        pool.setCollectionsWhitelisted(cols, allowed);
    }

    function test_Whitelist_AllowsWhitelistedDeposit() public {
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);

        vm.expectEmit(true, false, false, true, address(pool));
        emit FWA.CollectionWhitelistSet(address(nft), true);
        _setWhitelisted(address(nft), true);

        (bool ok,) = _tryDeposit(address(nft), 1 ether);
        assertTrue(ok, "whitelisted deposit succeeds");
    }

    function test_Whitelist_RemovalBlocksFutureDeposits_ExistingUnaffected() public {
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);
        _setWhitelisted(address(nft), true);

        // An existing listing from while the collection was allowed.
        (uint256 pA,) = _deposit(alice, 5 ether);
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Active));

        // Remove the collection: only NEW deposits are gated.
        _setWhitelisted(address(nft), false);
        (bool ok, bytes memory ret) = _tryDeposit(address(nft), 1 ether);
        assertFalse(ok, "future deposit blocked after removal");
        assertEq(bytes4(ret), FWA.CollectionNotWhitelisted.selector, "CollectionNotWhitelisted");

        // The existing listing is untouched and still drawable.
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Active), "existing listing unaffected");
        uint256 won = _acquisitionTo(0);
        assertEq(won, pA, "existing listing still acquisitions normally");
    }

    function test_Whitelist_DisabledAllowsAnyCollection() public {
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);
        _setWhitelisted(address(nft), false);

        // Turning the list off lets any collection through, no per-collection entry needed.
        vm.expectEmit(true, false, false, true, address(pool));
        emit FWA.ConfigSet(FWAConfigKeys.WHITELIST_ENABLED, 0);
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);

        (bool ok,) = _tryDeposit(address(nft), 1 ether);
        assertTrue(ok, "deposit allowed when whitelist disabled");
    }

    function test_Whitelist_BatchSet() public {
        MockERC721 other = new MockERC721();
        address[] memory cols = new address[](2);
        cols[0] = address(nft);
        cols[1] = address(other);

        pool.setCollectionsWhitelisted(cols, true);
        assertTrue(pool.collectionWhitelisted(address(nft)), "first whitelisted");
        assertTrue(pool.collectionWhitelisted(address(other)), "second whitelisted");

        pool.setCollectionsWhitelisted(cols, false);
        assertFalse(pool.collectionWhitelisted(address(nft)), "first removed");
        assertFalse(pool.collectionWhitelisted(address(other)), "second removed");
    }

    function test_Whitelist_SettersOnlyOwner() public {
        address[] memory cols = new address[](1);
        cols[0] = address(nft);

        vm.startPrank(alice);
        vm.expectRevert(); // solady Ownable: Unauthorized
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);
        vm.expectRevert(); // not owner, not whitelistManager
        pool.setCollectionsWhitelisted(cols, true);
        vm.stopPrank();
    }

    function test_WhitelistManager_CanUpdateWhitelist() public {
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);
        address mgr = makeAddr("whitelistManager");
        pool.setAddr(FWAConfigKeys.WHITELIST_MANAGER, mgr);

        address[] memory cols = new address[](1);
        cols[0] = address(nft);
        vm.prank(mgr);
        pool.setCollectionsWhitelisted(cols, true);
        assertTrue(pool.collectionWhitelisted(address(nft)), "manager add failed");

        (bool ok,) = _tryDeposit(address(nft), 1 ether);
        assertTrue(ok, "deposit gated despite manager whitelisting");

        vm.prank(mgr);
        pool.setCollectionsWhitelisted(cols, false);
        assertFalse(pool.collectionWhitelisted(address(nft)), "manager remove failed");
    }

    function test_WhitelistManager_OwnerStillAllowed() public {
        pool.setAddr(FWAConfigKeys.WHITELIST_MANAGER, makeAddr("whitelistManager"));
        _setWhitelisted(address(nft), true); // owner path, with a manager set
        assertTrue(pool.collectionWhitelisted(address(nft)));
    }

    function test_WhitelistManager_ZeroRevokes() public {
        address mgr = makeAddr("whitelistManager");
        pool.setAddr(FWAConfigKeys.WHITELIST_MANAGER, mgr);
        // Zero is allowed for THIS key only: it revokes the manager.
        pool.setAddr(FWAConfigKeys.WHITELIST_MANAGER, address(0));

        address[] memory cols = new address[](1);
        cols[0] = address(nft);
        vm.prank(mgr);
        vm.expectRevert(); // solady Ownable: Unauthorized
        pool.setCollectionsWhitelisted(cols, true);

        // Other addr keys still reject zero.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setAddr(FWAConfigKeys.PAYOUT_ADDRESS, address(0));
    }

    function test_ConfigDispatcher_WhitelistManager() public {
        address mgr = makeAddr("whitelistManager");
        vm.expectEmit(false, false, false, true, address(pool));
        emit FWA.ConfigSet(FWAConfigKeys.WHITELIST_MANAGER, uint256(uint160(mgr)));
        pool.setAddr(FWAConfigKeys.WHITELIST_MANAGER, mgr);
    }

    /*//////////////////////////////////////////////////////////////
                            2. ACQUISITION PRICE
    //////////////////////////////////////////////////////////////*/

    function test_AcquisitionPrice_EqualsExpectedValueTimesSurcharge() public {
        uint256 vA = 5 ether;
        uint256 vB = 1 ether;
        _deposit(alice, vA); // weight NUM/vA
        _deposit(bob, vB); // weight NUM/vB

        // Inverse selection weight: weight = NUM/value, so EV = Σ(wᵢvᵢ)/Σwᵢ = harmonic mean of the values.
        uint256 wA = _weight(vA);
        uint256 wB = _weight(vB);
        uint256 expectedEV = (wA * vA + wB * vB) / (wA + wB);
        uint256 expectedFee = expectedEV * (pool.BPS() + SURCHARGE_BPS) / pool.BPS();

        assertEq(pool.acquisitionFee(), expectedFee, "acquisition fee = EV*(1+surcharge)");
        (uint256 fee, uint256 vrfFee, uint256 total) = pool.quoteAcquisitionPrice();
        assertEq(fee, expectedFee);
        assertEq(vrfFee, 0);
        assertEq(total, expectedFee);
    }

    function test_RequestAcquisition_RevertsOnUnderpayment() public {
        _deposit(alice, 5 ether);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        vm.expectRevert(FWA.InsufficientPayment.selector);
        pool.acquire{value: total - 1}(0, 0);
    }

    function test_RequestAcquisition_RefundsOverpayment() public {
        _deposit(alice, 5 ether);
        (,, uint256 total) = pool.quoteAcquisitionPrice();

        uint256 before = purchaser.balance;
        vm.prank(purchaser);
        pool.acquire{value: total + 3 ether}(0, 0);
        // Only `total` (the acquisition fee, VRF fee is 0 here) should be consumed.
        assertEq(purchaser.balance, before - total, "overpayment refunded");
    }

    function test_RequestAcquisition_PaysVRFFeeAndRefundsRest() public {
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 0.1 ether);
        _deposit(alice, 5 ether);

        (uint256 fee, uint256 vrfFee, uint256 total) = pool.quoteAcquisitionPrice();
        assertEq(vrfFee, 0.1 ether);

        uint256 before = purchaser.balance;
        vm.prank(purchaser);
        pool.acquire{value: total + 1 ether}(0, 0);
        // Purchaser pays exactly fee + vrfFee; the rest is refunded.
        assertEq(purchaser.balance, before - total, "charged fee + vrf only");
        // The VRF fee left the contract to the wrapper; backing + acquisition fee remain.
        assertEq(address(pool).balance, 5 ether + fee, "vrf fee forwarded");
    }

    /*//////////////////////////////////////////////////////////////
                        2b. SLIPPAGE GUARDS
    //////////////////////////////////////////////////////////////*/

    function test_Guard_MaxAcquisitionFee_RevertsWhenFeeRose() public {
        _deposit(alice, 5 ether);
        uint256 fee = pool.acquisitionFee();

        // A deposit front-runs the purchaser, raising EV and therefore the acquisition fee.
        _deposit(bob, 10 ether);
        assertGt(pool.acquisitionFee(), fee, "fee rose");

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        vm.expectRevert(FWA.AcquisitionFeeTooHigh.selector);
        pool.acquire{value: total}(fee, 0); // capped at the fee the purchaser quoted
    }

    function test_Guard_MaxAcquisitionFee_PassesWhenFeeWithinCap() public {
        _deposit(alice, 5 ether);
        uint256 fee = pool.acquisitionFee();
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(fee, 0); // exactly at cap -> allowed
        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Pending));
    }

    function test_Guard_MinWeightedValue_RevertsWhenPoolDrained() public {
        _deposit(alice, 5 ether);
        (uint256 pBob,) = _deposit(bob, 10 ether);
        uint256 snapshot = pool.weightedBackingTotal();

        // A withdrawal front-runs the purchaser, pulling value out of the pool.
        vm.prank(bob);
        pool.withdrawListing(pBob);
        assertLt(pool.weightedBackingTotal(), snapshot, "pool value dropped");

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        vm.expectRevert(FWA.PoolValueTooLow.selector);
        pool.acquire{value: total + 1 ether}(0, snapshot); // require the pool I saw
    }

    function test_Guard_MinWeightedValue_PassesWhenPoolIntact() public {
        _deposit(alice, 5 ether);
        uint256 snapshot = pool.weightedBackingTotal();
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, snapshot); // pool unchanged -> allowed
        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Pending));
    }

    /*//////////////////////////////////////////////////////////////
                            3. FULL ACQUISITION
    //////////////////////////////////////////////////////////////*/

    function test_Acquisition_AcquisitionsListing_AcquisitionStatusTransitions() public {
        (uint256 listingId,) = _deposit(alice, 5 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Pending), "pending after request");

        wrapper.fulfill(address(pool), requestId, 12345);

        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Fulfilled), "fulfilled after callback");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Allocated));
        assertEq(_listingPurchaser(listingId), purchaser, "purchaser is purchaser");
        assertEq(pool.totalWeight(), 0, "listing removed from pool");
        assertEq(pool.weightedBackingTotal(), 0);
    }

    /// @dev Deposits are no longer blocked while an acquisition is pending: pool growth never
    ///      invalidates a live-weight acquisition.
    function test_DepositWhileAcquisitionPending_IsStagedThenActivates() public {
        _deposit(alice, 5 ether);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0); // one word now live -> deposits stage

        // A deposit landing while an acquisition is pending is parked in the staging queue, NOT added
        // to the selectable pool — so it can never be informed by the in-flight VRF word.
        (uint256 listingId,) = _deposit(bob, 1 ether);
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Staged), "staged while pending");
        assertEq(pool.activeListingCount(), 1, "staged listing not yet in the active pool");
        assertEq(nft.ownerOf(2), address(pool), "NFT still escrowed while staged");

        // It matures after activationDelayBlocks; a permissionless prefix drain then activates it.
        vm.roll(block.number + pool.activationDelayBlocks());
        pool.activateListings(10);
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Active), "activated after maturity");
        assertEq(pool.activeListingCount(), 2, "now in the active pool");
    }

    function test_DepositWhenNoAcquisitionPending_ActivatesImmediately() public {
        // Fast path: with no live word, a deposit activates inline exactly as before.
        (uint256 listingId,) = _deposit(bob, 1 ether);
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Active), "instant activation");
        assertEq(pool.activeListingCount(), 1);
    }

    /*//////////////////////////////////////////////////////////////
                            4-6. CLAIMS
    //////////////////////////////////////////////////////////////*/

    function test_KeepNFT_PurchaserGetsNFT_DepositorGetsBacking() public {
        (uint256 listingId, uint256 tokenId) = _deposit(alice, 5 ether);
        _acquisitionTo(0); // single listing -> always wins listingId

        uint256 aliceBefore = alice.balance;
        uint256 ownerFeesBefore = pool.accruedOwnerFees();
        uint256 ownerCut = 5 ether * pool.ownerSettlementFeeBps() / pool.BPS(); // 1% = 0.05 ether

        vm.prank(purchaser);
        pool.keepNFT(listingId);

        assertEq(nft.ownerOf(tokenId), purchaser, "purchaser gets NFT");
        // Owner's cut applies on the NFT outcome too, out of the depositor's backing return.
        assertEq(alice.balance, aliceBefore + 5 ether - ownerCut, "depositor gets backing minus owner cut");
        assertEq(pool.accruedOwnerFees(), ownerFeesBefore + ownerCut, "owner accrues NFT-claim cut");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled));
    }

    function test_AcceptDepositorBid_PurchaserGetsSettlementDiscount_DepositorGetsNFT() public {
        (uint256 listingId, uint256 tokenId) = _deposit(alice, 5 ether);
        _acquisitionTo(0);

        uint256 purchaserBefore = purchaser.balance;
        uint256 ownerFeesBefore = pool.accruedOwnerFees();
        uint256 payout = 5 ether * pool.settlementDiscountBps() / pool.BPS(); // 90% = 4.5 ether
        uint256 retained = 5 ether - payout; // 10% settlement penalty

        vm.prank(purchaser);
        pool.acceptDepositorBid(listingId);

        // No separate owner cut on a settlement: the purchaser keeps the full settlementDiscount.
        assertEq(purchaser.balance, purchaserBefore + payout, "purchaser gets the full settlementDiscount");
        assertEq(nft.ownerOf(tokenId), alice, "depositor gets NFT back");
        // The retained 10% is the protocol's whole take on the settlement (retainedToProtocol default).
        assertEq(pool.accruedOwnerFees(), ownerFeesBefore + retained, "retained accrues to fees");
        assertEq(pool.feeCredit(owner), 0, "nothing routed to owner depositor credit");
    }

    function test_FinalizeUnclaimed_RevertsBeforeWindow_SucceedsAfter() public {
        (uint256 listingId, uint256 tokenId) = _deposit(alice, 5 ether);
        _acquisitionTo(0);

        // Permissionless finalize needs the full finalizeWindow (7d) — still reverts at 24h.
        vm.expectRevert(FWA.SettlementWindowNotElapsed.selector);
        pool.finalizeUnsettled(listingId);
        vm.warp(block.timestamp + pool.settlementWindow());
        vm.expectRevert(FWA.SettlementWindowNotElapsed.selector);
        pool.finalizeUnsettled(listingId);

        vm.warp(block.timestamp + pool.finalizeWindow());

        uint256 aliceBefore = alice.balance;
        uint256 ownerCut = 5 ether * pool.ownerSettlementFeeBps() / pool.BPS();
        pool.finalizeUnsettled(listingId);

        assertEq(nft.ownerOf(tokenId), purchaser, "default: NFT to purchaser");
        // NFT outcome: owner's cut comes out of the depositor's backing return.
        assertEq(alice.balance, aliceBefore + 5 ether - ownerCut, "default: backing minus owner cut to depositor");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled));
    }

    /*//////////////////////////////////////////////////////////////
                  6b. DEPOSITOR RESOLUTION (after settlementWindow)
    //////////////////////////////////////////////////////////////*/

    /// @dev Deposit a single listing and acquisition it so `purchaser` is the purchaser; returns the ids.
    function _drawSingle() internal returns (uint256 listingId, uint256 tokenId) {
        (listingId, tokenId) = _deposit(alice, 5 ether);
        _acquisitionTo(0); // single listing -> purchaser wins listingId
    }

    function test_DepositorTakeETH_AfterClaimWindow() public {
        (uint256 listingId, uint256 tokenId) = _drawSingle();

        // Before the purchaser's window lapses, the depositor cannot resolve.
        vm.prank(alice);
        vm.expectRevert(FWA.SettlementWindowNotElapsed.selector);
        pool.depositorReclaimBacking(listingId);

        vm.warp(block.timestamp + pool.settlementWindow());

        uint256 aliceBefore = alice.balance;
        uint256 ownerCut = 5 ether * pool.ownerSettlementFeeBps() / pool.BPS();

        vm.prank(alice);
        pool.depositorReclaimBacking(listingId);

        // Same economics as keepNFT: depositor keeps backing minus owner cut, NFT to purchaser.
        assertEq(alice.balance, aliceBefore + 5 ether - ownerCut, "depositor keeps backing minus owner cut");
        assertEq(nft.ownerOf(tokenId), purchaser, "NFT goes to the purchaser");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled));
    }

    function test_DepositorTakeNFT_AfterClaimWindow() public {
        (uint256 listingId, uint256 tokenId) = _drawSingle();

        vm.prank(alice);
        vm.expectRevert(FWA.SettlementWindowNotElapsed.selector);
        pool.depositorReclaimNFT(listingId);

        vm.warp(block.timestamp + pool.settlementWindow());

        uint256 purchaserBefore = purchaser.balance;
        uint256 payout = 5 ether * pool.settlementDiscountBps() / pool.BPS();

        vm.prank(alice);
        pool.depositorReclaimNFT(listingId);

        // Same economics as acceptDepositorBid: depositor reclaims NFT, purchaser gets the full settlementDiscount.
        assertEq(nft.ownerOf(tokenId), alice, "depositor reclaims the NFT");
        assertEq(purchaser.balance, purchaserBefore + payout, "purchaser gets the full settlementDiscount");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled));
    }

    function test_DepositorTake_RevertsForNonDepositor() public {
        (uint256 listingId,) = _drawSingle();
        vm.warp(block.timestamp + pool.settlementWindow());

        vm.prank(bob);
        vm.expectRevert(FWA.NotDepositor.selector);
        pool.depositorReclaimBacking(listingId);

        vm.prank(bob);
        vm.expectRevert(FWA.NotDepositor.selector);
        pool.depositorReclaimNFT(listingId);
    }

    function test_DepositorTake_RevertsOnceResolved() public {
        (uint256 listingId,) = _drawSingle();
        vm.warp(block.timestamp + pool.settlementWindow());

        vm.prank(alice);
        pool.depositorReclaimBacking(listingId); // resolves -> Settled

        vm.prank(alice);
        vm.expectRevert(FWA.ListingNotAllocated.selector);
        pool.depositorReclaimNFT(listingId);
    }

    function test_PurchaserCanStillClaimDuringDepositorWindow() public {
        (uint256 listingId, uint256 tokenId) = _drawSingle();

        // Past the purchaser's exclusive window but before permissionless finalize.
        vm.warp(block.timestamp + pool.settlementWindow() + 1);
        assertLt(block.timestamp, uint256(_drawnAt(listingId)) + pool.finalizeWindow(), "still before finalize");

        vm.prank(purchaser);
        pool.keepNFT(listingId); // purchaser's right is not revoked

        assertEq(nft.ownerOf(tokenId), purchaser, "purchaser can still claim during the depositor window");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled));
    }

    function test_SetFinalizeWindow_EnforcesOrderingWithClaimWindow() public {
        // Evaluate the view args first so expectRevert binds to the setter, not the getter.
        uint256 belowClaim = pool.settlementWindow() - 1;
        uint256 aboveFinalize = pool.finalizeWindow() + 1;

        // finalizeWindow must stay >= settlementWindow.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.FINALIZE_WINDOW, belowClaim);

        // settlementWindow must stay <= finalizeWindow.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SETTLEMENT_WINDOW, aboveFinalize);

        // A valid update sticks.
        pool.setUint(FWAConfigKeys.FINALIZE_WINDOW, 10 days);
        assertEq(pool.finalizeWindow(), 10 days);
    }

    function test_Claim_RevertsForNonPurchaser() public {
        (uint256 listingId,) = _deposit(alice, 5 ether);
        _acquisitionTo(0);
        vm.prank(bob);
        vm.expectRevert(FWA.NotPurchaser.selector);
        pool.keepNFT(listingId);
    }

    /*//////////////////////////////////////////////////////////////
                  6b''. RELIST (purchaser re-lists the won NFT)
    //////////////////////////////////////////////////////////////*/

    function test_RelistNFT_PaysOldDepositor_CreatesNewListing() public {
        (uint256 listingId, uint256 tokenId) = _drawSingle();

        uint256 aliceBefore = alice.balance;
        uint256 ownerFeesBefore = pool.accruedOwnerFees();
        uint256 ownerCut = 5 ether * pool.ownerSettlementFeeBps() / pool.BPS();
        uint256 newListingId = pool.nextListingId();

        vm.expectEmit(true, true, false, true, address(pool));
        emit FWA.NFTRelisted(listingId, newListingId, 5 ether - ownerCut);
        vm.prank(purchaser);
        pool.relistNFT{value: 2 ether}(listingId);

        // The old listing settles exactly like keepNFT, minus the NFT ever moving.
        assertEq(alice.balance, aliceBefore + 5 ether - ownerCut, "old depositor gets backing minus owner cut");
        assertEq(pool.accruedOwnerFees(), ownerFeesBefore + ownerCut, "owner accrues the keepNFT-style cut");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled));
        assertEq(nft.ownerOf(tokenId), address(pool), "NFT never leaves custody");

        // The new listing is live at the new price with the purchaser as depositor.
        (, address newDepositor,, uint256 newTokenId,,,,,,,) = pool.listings(newListingId);
        assertEq(newDepositor, purchaser, "purchaser is the new depositor");
        assertEq(newTokenId, tokenId, "same NFT under the new listing");
        assertEq(_listingValue(newListingId), 2 ether, "re-priced to the fresh backing");
        assertEq(uint256(_status(newListingId)), uint256(FWA.ListingStatus.Active), "instantly active with no live word");
        assertEq(pool.activeListingCount(), 1);
        assertEq(pool.totalWeight(), _weight(2 ether), "selection weight from the new price");
        assertEq(pool.weightedBackingTotal(), _weight(2 ether) * 2 ether);
        assertGt(pool.listingSqrtBacking(newListingId), 0, "fresh emission share key");
    }

    function test_RelistNFT_StagedWhilePendingAcquisition() public {
        (uint256 wonId,) = _drawSingle();
        _deposit(bob, 1 ether); // a fresh active listing so a new acquisition can open

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0); // live word -> new listings must stage

        uint256 newListingId = pool.nextListingId();
        vm.prank(purchaser);
        pool.relistNFT{value: 2 ether}(wonId);

        // A purchaser-priced relist is a new deposit: parked in the staging queue, never
        // selectable by the in-flight word.
        assertEq(uint256(_status(newListingId)), uint256(FWA.ListingStatus.Staged), "staged while a word is live");
        assertEq(pool.activeListingCount(), 1, "not yet in the selectable pool");

        vm.roll(block.number + pool.activationDelayBlocks());
        pool.activateListings(10);
        assertEq(uint256(_status(newListingId)), uint256(FWA.ListingStatus.Active), "activated after maturity");
        assertEq(pool.activeListingCount(), 2);
    }

    function test_RelistNFT_RevertsForNonPurchaser() public {
        (uint256 listingId,) = _drawSingle();
        vm.deal(bob, 1 ether);
        vm.prank(bob);
        vm.expectRevert(FWA.NotPurchaser.selector);
        pool.relistNFT{value: 1 ether}(listingId);
    }

    function test_RelistNFT_RevertsOnceResolved() public {
        (uint256 listingId,) = _drawSingle();
        vm.prank(purchaser);
        pool.keepNFT(listingId);

        vm.prank(purchaser);
        vm.expectRevert(FWA.ListingNotAllocated.selector);
        pool.relistNFT{value: 1 ether}(listingId);
    }

    function test_RelistNFT_RevertsOnZeroAndBelowMinBacking() public {
        (uint256 listingId,) = _drawSingle();

        vm.prank(purchaser);
        vm.expectRevert(FWA.ZeroBacking.selector);
        pool.relistNFT{value: 0}(listingId);

        pool.setUint(FWAConfigKeys.MIN_BACKING, 1 ether);
        vm.prank(purchaser);
        vm.expectRevert(FWA.BelowMinBacking.selector);
        pool.relistNFT{value: 1 ether - 1}(listingId);
    }

    function test_RelistNFT_BlockedInWithdrawOnly() public {
        (uint256 listingId, uint256 tokenId) = _drawSingle();
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);

        vm.prank(purchaser);
        vm.expectRevert(FWA.WithdrawOnlyActive.selector);
        pool.relistNFT{value: 1 ether}(listingId);

        // The purchaser is never stuck: keepNFT stays available in wind-down.
        vm.prank(purchaser);
        pool.keepNFT(listingId);
        assertEq(nft.ownerOf(tokenId), purchaser);
    }

    function test_RelistNFT_RevertsWhenCollectionNotWhitelisted() public {
        (uint256 listingId,) = _drawSingle();
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true); // setUp never whitelists `nft`

        vm.prank(purchaser);
        vm.expectRevert(FWA.CollectionNotWhitelisted.selector);
        pool.relistNFT{value: 1 ether}(listingId);
    }

    function test_RelistNFT_ThenWithdraw_ReturnsNFTAndBackingToPurchaser() public {
        (uint256 listingId, uint256 tokenId) = _drawSingle();

        uint256 newListingId = pool.nextListingId();
        vm.prank(purchaser);
        pool.relistNFT{value: 2 ether}(listingId);

        _clearWithdrawLock();
        uint256 purchaserBefore = purchaser.balance;
        vm.prank(purchaser);
        pool.withdrawListing(newListingId);

        assertEq(nft.ownerOf(tokenId), purchaser, "purchaser exits with the NFT");
        assertEq(purchaser.balance, purchaserBefore + 2 ether, "fresh backing returned in full");
        assertEq(uint256(_status(newListingId)), uint256(FWA.ListingStatus.Withdrawn));
    }

    function test_RelistNFT_BlocksDepositorFallback() public {
        (uint256 listingId,) = _drawSingle();

        vm.prank(purchaser);
        pool.relistNFT{value: 1 ether}(listingId);

        vm.warp(block.timestamp + pool.settlementWindow());
        vm.prank(alice);
        vm.expectRevert(FWA.ListingNotAllocated.selector);
        pool.depositorReclaimBacking(listingId);
    }

    function testFuzz_RelistNFT_KeepEconomics(uint256 value, uint256 newValue) public {
        value = bound(value, 1, 1_000 ether);
        newValue = bound(newValue, 1, 1_000 ether);

        (uint256 listingId, uint256 tokenId) = _deposit(alice, value);
        vm.deal(purchaser, purchaser.balance + 2 * value); // acquisition fee scales with the pool EV
        _acquisitionTo(0);

        uint256 aliceBefore = alice.balance;
        uint256 ownerCut = value * pool.ownerSettlementFeeBps() / pool.BPS();
        uint256 newListingId = pool.nextListingId();

        vm.deal(purchaser, purchaser.balance + newValue);
        vm.prank(purchaser);
        pool.relistNFT{value: newValue}(listingId);

        assertEq(alice.balance, aliceBefore + value - ownerCut, "keepNFT economics for the old depositor");
        assertEq(_listingValue(newListingId), newValue, "new listing carries the new price");
        assertEq(nft.ownerOf(tokenId), address(pool), "custody unchanged");
    }

    /*//////////////////////////////////////////////////////////////
                  6c. NFT DELIVERY ROBUSTNESS (best-effort)
    //////////////////////////////////////////////////////////////*/

    /// @dev Deposit alice's listing on a collection that can refuse transfers, acquisition it (purchaser wins),
    ///      then break the collection so resolution must deliver the NFT best-effort.
    function _drawReverting(uint256 backing)
        internal
        returns (MockRevertingERC721 bad, uint256 listingId, uint256 tokenId)
    {
        bad = new MockRevertingERC721();
        tokenId = nextTokenId++;
        bad.mint(alice, tokenId);
        vm.deal(alice, alice.balance + backing);
        vm.startPrank(alice);
        bad.approve(address(pool), tokenId);
        listingId = pool.listNFT{value: backing}(address(bad), tokenId);
        vm.stopPrank();
        _acquisitionTo(0); // single listing -> purchaser wins it
        bad.setReverting(true); // collection breaks before resolution
    }

    function test_AcceptDepositorBid_NFTDeliveryFailsButETHSettles() public {
        (, uint256 listingId,) = _drawReverting(5 ether);

        uint256 purchaserBefore = purchaser.balance;
        uint256 payout = 5 ether * pool.settlementDiscountBps() / pool.BPS();

        vm.prank(purchaser);
        pool.acceptDepositorBid(listingId); // NFT return to depositor fails -> best-effort

        assertEq(purchaser.balance, purchaserBefore + payout, "purchaser still paid despite NFT failure");
        assertEq(pool.stuckNFTRecipient(listingId), alice, "NFT recorded claimable by depositor");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled), "resolved, not locked");
    }

    function test_FinalizeUnclaimed_NFTDeliveryFailsButBackingSettles() public {
        (, uint256 listingId,) = _drawReverting(5 ether);
        vm.warp(block.timestamp + pool.finalizeWindow());

        uint256 aliceBefore = alice.balance;
        uint256 ownerCut = 5 ether * pool.ownerSettlementFeeBps() / pool.BPS();

        pool.finalizeUnsettled(listingId); // would have reverted and locked the listing before the fix

        assertEq(alice.balance, aliceBefore + 5 ether - ownerCut, "depositor still gets backing");
        assertEq(pool.stuckNFTRecipient(listingId), purchaser, "NFT recorded claimable by purchaser");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled), "resolved, not locked");
    }

    function test_DepositorTakeETH_NFTDeliveryFailsButBackingSettles() public {
        (, uint256 listingId,) = _drawReverting(5 ether);
        vm.warp(block.timestamp + pool.settlementWindow());

        uint256 aliceBefore = alice.balance;
        uint256 ownerCut = 5 ether * pool.ownerSettlementFeeBps() / pool.BPS();

        vm.prank(alice);
        pool.depositorReclaimBacking(listingId);

        assertEq(alice.balance, aliceBefore + 5 ether - ownerCut, "depositor gets backing");
        assertEq(pool.stuckNFTRecipient(listingId), purchaser, "NFT stuck for purchaser");
        assertEq(uint256(_status(listingId)), uint256(FWA.ListingStatus.Settled));
    }

    function test_KeepNFT_StrictRevertsThenPurchaserFallsBackToETH() public {
        (, uint256 listingId,) = _drawReverting(5 ether);

        // Strict path: keepNFT reverts so the purchaser isn't committed to an undeliverable NFT.
        vm.prank(purchaser);
        vm.expectRevert(bytes("NFT_TRANSFER_REVERT"));
        pool.keepNFT(listingId);

        // Purchaser falls back to ETH, which settles (NFT return is best-effort).
        uint256 purchaserBefore = purchaser.balance;
        uint256 payout = 5 ether * pool.settlementDiscountBps() / pool.BPS();
        vm.prank(purchaser);
        pool.acceptDepositorBid(listingId);

        assertEq(purchaser.balance, purchaserBefore + payout, "purchaser falls back to ETH");
        assertEq(pool.stuckNFTRecipient(listingId), alice, "NFT stuck for depositor");
    }

    function test_ClaimStuckNFT_PullsAfterRecovery() public {
        (MockRevertingERC721 bad, uint256 listingId, uint256 tokenId) = _drawReverting(5 ether);

        vm.prank(purchaser);
        pool.acceptDepositorBid(listingId); // NFT stuck for alice (depositor)
        assertEq(pool.stuckNFTRecipient(listingId), alice);

        // Still failing -> the pull reverts and the entitlement is preserved for a retry.
        vm.prank(alice);
        vm.expectRevert(bytes("NFT_TRANSFER_REVERT"));
        pool.recoverStuckNFT(listingId);
        assertEq(pool.stuckNFTRecipient(listingId), alice, "entitlement preserved on failed pull");

        // Collection recovers; the depositor pulls successfully.
        bad.setReverting(false);
        vm.prank(alice);
        pool.recoverStuckNFT(listingId);

        assertEq(bad.ownerOf(tokenId), alice, "NFT delivered on retry");
        assertEq(pool.stuckNFTRecipient(listingId), address(0), "entitlement cleared");
    }

    function test_ClaimStuckNFT_RevertsForNonClaimant() public {
        (, uint256 listingId,) = _drawReverting(5 ether);
        vm.prank(purchaser);
        pool.acceptDepositorBid(listingId); // stuck for alice

        vm.prank(bob);
        vm.expectRevert(FWA.NotStuckRecipient.selector);
        pool.recoverStuckNFT(listingId);
    }

    function test_ClaimStuckNFT_RevertsWhenNothingStuck() public {
        (uint256 listingId,) = _drawSingle(); // normal collection, delivers fine
        vm.prank(purchaser);
        pool.acceptDepositorBid(listingId); // NFT delivered to depositor, nothing stuck

        vm.prank(alice);
        vm.expectRevert(FWA.NotStuckRecipient.selector);
        pool.recoverStuckNFT(listingId);
    }

    /*//////////////////////////////////////////////////////////////
                        7. FEE SHARE FAIRNESS
    //////////////////////////////////////////////////////////////*/

    function test_FeeSplit_EqualPerListing() public {
        // Fees are shared EQUALLY per active listing regardless of backing, so two listings split 1:1.
        uint256 vA = 5 ether;
        uint256 vB = 1 ether;
        _deposit(alice, vA);
        (uint256 listingB,) = _deposit(bob, vB);

        uint256 fee = pool.acquisitionFee();
        // The escrowed acquisition fee is distributed across the pool {A, B} at fulfillment. Land the
        // acquisition on A: A's share settles into alice's credit; B survives with its share pending.
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, 0); // target 0 -> listing A wins

        uint256 pa = pool.feeCredit(alice); // A's share, settled on its acquisition
        uint256 pb = pool.pendingFees(listingB); // B's share, still active

        // Shares are equal per listing, and pa+pb ~= the depositor share of the fee.
        uint256 distributable = fee * (pool.BPS() - pool.ownerAcquisitionFeeBps()) / pool.BPS();
        uint256 sA = _feeShare(vA);
        uint256 sB = _feeShare(vB);
        assertApproxEqRel(pa, distributable * sA / (sA + sB), 1e12, "A's equal share");
        assertApproxEqRel(pb, distributable * sB / (sA + sB), 1e12, "B's equal share");
        assertApproxEqRel(pa, pb * sA / sB, 1e14, "split ratio is 1 : 1"); // 1e-4 tolerance
        assertApproxEqAbs(pa + pb, distributable, 1e6, "fees sum to the depositor share");
    }

    function test_FeeSettlement_CreditsWonDepositor() public {
        uint256 vA = 5 ether;
        uint256 vB = 1 ether;
        (uint256 listingA,) = _deposit(alice, vA);
        _deposit(bob, vB);

        assertEq(pool.pendingFees(listingA), 0, "no fees before any acquisition");

        uint256 fee = pool.acquisitionFee();
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        // Fee is escrowed, not distributed yet: nothing accrues until the callback lands.
        assertEq(pool.pendingFees(listingA), 0, "fee escrowed, not distributed at request");

        wrapper.fulfill(address(pool), requestId, 0); // target 0 -> slot 1 -> listing A

        // The escrowed fee, minus the owner's acquisition cut, is distributed equally across {A, B} at
        // fulfillment; A (the won listing) takes its equal share into credit as it leaves the pool.
        uint256 distributable = fee * (pool.BPS() - pool.ownerAcquisitionFeeBps()) / pool.BPS();
        uint256 sA = _feeShare(vA);
        uint256 sB = _feeShare(vB);
        uint256 expectedAShare = distributable * sA / (sA + sB);
        assertApproxEqRel(pool.feeCredit(alice), expectedAShare, 1e12, "won listing fees settled to depositor");
        assertGt(pool.feeCredit(alice), 0, "settlement credited a positive amount");
    }

    event EarningsAccrued(address indexed depositor, uint256 indexed listingId, uint256 amount);

    function test_WinningsAccrued_EmittedOnSettlement() public {
        (uint256 listingA,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);

        // Settling listing A (allocated) must log the accrual so an indexer can track credit balances.
        // Match the indexed (depositor, listingId); the exact amount is asserted elsewhere.
        vm.expectEmit(true, true, false, false, address(pool));
        emit EarningsAccrued(alice, listingA, 0);
        wrapper.fulfill(address(pool), requestId, 0); // target 0 -> listing A
    }

    /*//////////////////////////////////////////////////////////////
                        8-9. WITHDRAWALS
    //////////////////////////////////////////////////////////////*/

    function test_WithdrawListing_ReturnsNFTBackingAndFees() public {
        (uint256 listingA, uint256 tokenA) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        // One acquisition distributes fees to both; force it to land on B so A survives.
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        // A occupies slot-1 range [0, wA); a target of wA lands in B's range so A survives.
        wrapper.fulfill(address(pool), requestId, _weight(5 ether));
        // Fee is distributed at fulfillment; A keeps its share pending until it leaves the pool.
        uint256 aPending = pool.pendingFees(listingA);
        assertGt(aPending, 0, "A accrued a fee share");

        _clearWithdrawLock(); // past the acquisition's withdrawal lock window

        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        pool.withdrawListing(listingA);

        assertEq(nft.ownerOf(tokenA), alice, "NFT returned");
        assertEq(alice.balance, aliceBefore + 5 ether, "backing returned");
        assertEq(pool.feeCredit(alice), aPending, "accrued fees settled to credit");
        assertEq(uint256(_status(listingA)), uint256(FWA.ListingStatus.Withdrawn));
    }

    function test_WithdrawWinnings_PaysOutCredit() public {
        _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, 0); // A wins -> alice credited

        uint256 credit = pool.feeCredit(alice);
        assertGt(credit, 0, "alice has earnings");

        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        pool.withdrawEarnings();
        assertEq(alice.balance, aliceBefore + credit, "earnings paid out");
        assertEq(pool.feeCredit(alice), 0, "credit zeroed");

        vm.prank(bob);
        vm.expectRevert(FWA.NoEarnings.selector);
        pool.withdrawEarnings(); // bob's listing A wasn't his; his is still active w/ pending, not credit
    }

    /*//////////////////////////////////////////////////////////////
                  9b. CLAIM LISTING FEES (still-active listing)
    //////////////////////////////////////////////////////////////*/

    /// @dev Land an acquisition on B (target wA, past A's slot-0 range [0, wA)) so A survives with a
    ///      pending fee share, then return A's listingId.
    function _acquisitionSparingA() internal returns (uint256 listingA) {
        (listingA,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, _weight(5 ether)); // B wins, A survives
    }

    function test_ClaimListingFees_HarvestsActiveListingAndPaysOut() public {
        uint256 listingA = _acquisitionSparingA();

        uint256 pending = pool.pendingFees(listingA);
        assertGt(pending, 0, "A accrued a pending fee share");

        uint256 wvtBefore = pool.weightedBackingTotal();
        uint256 fstBefore = pool.feeShareTotal();
        uint256 aliceBefore = alice.balance;

        uint256[] memory ids = new uint256[](1);
        ids[0] = listingA;
        vm.prank(alice);
        uint256 paid = pool.claimListingFees(ids);

        assertEq(paid, pending, "returns the harvested amount");
        assertEq(alice.balance, aliceBefore + pending, "ETH paid directly to depositor");
        assertEq(pool.pendingFees(listingA), 0, "pending zeroed after harvest");
        assertEq(uint256(_status(listingA)), uint256(FWA.ListingStatus.Active), "listing stays active");
        assertEq(pool.weightedBackingTotal(), wvtBefore, "pool pricing total untouched");
        assertEq(pool.feeShareTotal(), fstBefore, "fee-share total untouched");
        assertEq(pool.feeCredit(alice), 0, "paid directly, not parked in feeCredit");
    }

    function test_ClaimListingFees_KeepsEarningAfterHarvest() public {
        uint256 listingA = _acquisitionSparingA();

        uint256[] memory ids = new uint256[](1);
        ids[0] = listingA;
        vm.prank(alice);
        pool.claimListingFees(ids);
        assertEq(pool.pendingFees(listingA), 0, "harvested to zero");

        // A new sacrificial listing, then another acquisition that spares A: it must accrue again.
        _deposit(carol, 1 ether);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, _weight(5 ether)); // past A's range -> not A

        assertGt(pool.pendingFees(listingA), 0, "A keeps earning after a harvest");
    }

    function test_ClaimListingFees_RevertsWhenNothingPending() public {
        uint256 listingA = _acquisitionSparingA();

        uint256[] memory ids = new uint256[](1);
        ids[0] = listingA;
        vm.prank(alice);
        pool.claimListingFees(ids); // first claim drains the pending share

        vm.prank(alice);
        vm.expectRevert(FWA.NoEarnings.selector);
        pool.claimListingFees(ids); // nothing left to harvest
    }

    function test_ClaimListingFees_RevertsForNonDepositor() public {
        uint256 listingA = _acquisitionSparingA();

        uint256[] memory ids = new uint256[](1);
        ids[0] = listingA;
        vm.prank(bob); // not A's depositor
        vm.expectRevert(FWA.NotDepositor.selector);
        pool.claimListingFees(ids);
    }

    function test_ClaimListingFees_RevertsForInactiveListing() public {
        (uint256 listingA,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, 0); // A wins -> allocated and removed from the pool

        uint256[] memory ids = new uint256[](1);
        ids[0] = listingA;
        vm.prank(alice);
        vm.expectRevert(FWA.ListingNotActive.selector);
        pool.claimListingFees(ids);
    }

    function test_ClaimListingFees_BatchHarvestsAllOwnListings() public {
        (uint256 a1,) = _deposit(alice, 5 ether);
        (uint256 a2,) = _deposit(alice, 4 ether);
        _deposit(bob, 1 ether); // sacrificial: slot 2, the top of the weight range

        // Target wA1 + wA2 lands at the start of bob's slot-2 range, so both of alice's survive.
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, _weight(5 ether) + _weight(4 ether)); // bob wins

        uint256 p1 = pool.pendingFees(a1);
        uint256 p2 = pool.pendingFees(a2);
        assertGt(p1, 0, "a1 accrued");
        assertGt(p2, 0, "a2 accrued");

        uint256 aliceBefore = alice.balance;
        uint256[] memory ids = new uint256[](2);
        ids[0] = a1;
        ids[1] = a2;
        vm.prank(alice);
        uint256 paid = pool.claimListingFees(ids);

        assertEq(paid, p1 + p2, "harvests both listings in one call");
        assertEq(alice.balance, aliceBefore + p1 + p2, "paid the sum directly");
        assertEq(pool.pendingFees(a1), 0, "a1 drained");
        assertEq(pool.pendingFees(a2), 0, "a2 drained");
    }

    /*//////////////////////////////////////////////////////////////
                        9d. UPDATE LISTING BACKING
    //////////////////////////////////////////////////////////////*/

    function test_UpdateBacking_IncreaseReweighs() public {
        (uint256 listingId,) = _deposit(alice, 5 ether);

        uint256 wvtBefore = pool.weightedBackingTotal();
        uint256 fstBefore = pool.feeShareTotal();
        uint256 contractBefore = address(pool).balance;

        _clearWithdrawLock(); // no acquisition yet, but be explicit; lastSelectionBlock == 0 so it's open anyway
        vm.deal(alice, alice.balance + 5 ether);
        vm.prank(alice);
        pool.updateBacking{value: 5 ether}(listingId, 10 ether);

        assertEq(_listingValue(listingId), 10 ether, "value updated");
        assertEq(_listingWeight(listingId), INVERSE_WEIGHT_NUMERATOR / 10 ether, "weight re-priced");
        assertEq(_listingFeeShare(listingId), 1, "fee share stays 1 (equal-per-listing)");
        assertEq(address(pool).balance, contractBefore + 5 ether, "extra backing escrowed");
        // Totals move by the deltas; weightedBackingTotal barely changes (each term is ~NUM). The
        // equal fee share is unchanged by a re-price, so feeShareTotal is unchanged.
        assertEq(pool.feeShareTotal(), fstBefore, "equal fee share: re-price leaves feeShareTotal");
        assertEq(pool.totalWeight(), _listingWeight(listingId), "single-listing total weight == its weight");
        assertEq(pool.treeRootWeight(), pool.totalWeight(), "tree root tracks total weight");
        wvtBefore; // touched for clarity; exact value asserted via tree/weight invariants elsewhere
    }

    function test_UpdateBacking_DecreaseRefunds() public {
        (uint256 listingId,) = _deposit(alice, 10 ether);

        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        pool.updateBacking(listingId, 4 ether); // no msg.value on a decrease

        assertEq(_listingValue(listingId), 4 ether, "value decreased");
        assertEq(alice.balance, aliceBefore + 6 ether, "freed backing refunded");
        assertEq(_listingWeight(listingId), INVERSE_WEIGHT_NUMERATOR / 4 ether, "weight re-priced up");
        assertEq(pool.treeRootWeight(), pool.totalWeight(), "tree consistent after decrease");
    }

    function test_UpdateBacking_RefundsOverpayment() public {
        (uint256 listingId,) = _deposit(alice, 5 ether);

        vm.deal(alice, alice.balance + 5 ether);
        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        pool.updateBacking{value: 5 ether}(listingId, 8 ether); // delta 3, overpay 2

        assertEq(_listingValue(listingId), 8 ether);
        assertEq(alice.balance, aliceBefore - 3 ether, "only the 3 ETH shortfall is kept");
    }

    function test_UpdateBacking_SettlesFeesAtOldShareThenKeepsEarning() public {
        (uint256 listingA,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        // Land the acquisition on B so A survives with a pending fee share.
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, _weight(5 ether)); // B wins, A survives
        uint256 pending = pool.pendingFees(listingA);
        assertGt(pending, 0, "A accrued a pending share");

        _clearWithdrawLock(); // past the acquisition's lock so the update is allowed
        vm.deal(alice, alice.balance + 5 ether);
        vm.prank(alice);
        pool.updateBacking{value: 5 ether}(listingA, 10 ether);

        // Pending settled to credit at the OLD share; re-checkpointed so it now reads ~0.
        assertEq(pool.feeCredit(alice), pending, "pending settled to credit on update");
        assertEq(pool.pendingFees(listingA), 0, "fee debt re-checkpointed");

        // A keeps earning at its new share on the next acquisition (target spares A).
        _deposit(carol, 1 ether);
        (,, uint256 t2) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r2 = pool.acquire{value: t2}(0, 0);
        wrapper.fulfill(address(pool), r2, _weight(10 ether)); // past A's range -> not A
        assertGt(pool.pendingFees(listingA), 0, "A earns again at its new share");
    }

    function test_UpdateBacking_RevertsForNonDepositor() public {
        (uint256 listingId,) = _deposit(alice, 5 ether);
        vm.deal(bob, bob.balance + 5 ether);
        vm.prank(bob);
        vm.expectRevert(FWA.NotDepositor.selector);
        pool.updateBacking{value: 5 ether}(listingId, 10 ether);
    }

    function test_UpdateBacking_RevertsBelowFloorAndZero() public {
        pool.setUint(FWAConfigKeys.MIN_BACKING, 1 ether);
        (uint256 listingId,) = _deposit(alice, 5 ether);

        vm.prank(alice);
        vm.expectRevert(FWA.BelowMinBacking.selector);
        pool.updateBacking(listingId, 0.5 ether);

        pool.setUint(FWAConfigKeys.MIN_BACKING, 0);
        vm.prank(alice);
        vm.expectRevert(FWA.ZeroBacking.selector);
        pool.updateBacking(listingId, 0);
    }

    function test_UpdateBacking_RevertsOnInsufficientPayment() public {
        (uint256 listingId,) = _deposit(alice, 5 ether);
        vm.deal(alice, alice.balance + 5 ether);
        vm.prank(alice);
        vm.expectRevert(FWA.InsufficientPayment.selector);
        pool.updateBacking{value: 1 ether}(listingId, 10 ether); // needs 5, sent 1
    }

    function test_UpdateBacking_BlockedWithinWindow_AllowedAfter() public {
        (uint256 listingId,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether); // keep the pool non-empty

        // Leave an acquisition genuinely pending so the exit gate is armed (pendingAcquisitionCount > 0).
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0);

        // Within the gate window a re-price is blocked (an increase steers just like a withdrawal).
        vm.deal(alice, alice.balance + 10 ether);
        vm.prank(alice);
        vm.expectRevert(FWA.WithdrawLocked.selector);
        pool.updateBacking{value: 5 ether}(listingId, 10 ether);

        // Past the horizon the gate reopens even with the request still pending (now refund-only).
        _clearWithdrawLock();
        vm.prank(alice);
        pool.updateBacking{value: 5 ether}(listingId, 10 ether);
        assertEq(_listingValue(listingId), 10 ether, "update allowed past the gate window");
    }

    function test_UpdateBacking_IncreaseHaltedInWithdrawOnly_DecreaseAllowed() public {
        (uint256 listingId,) = _deposit(alice, 10 ether);
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);

        // Increase adds capital -> halted like a deposit.
        vm.deal(alice, alice.balance + 5 ether);
        vm.prank(alice);
        vm.expectRevert(FWA.WithdrawOnlyActive.selector);
        pool.updateBacking{value: 5 ether}(listingId, 15 ether);

        // Decrease returns capital -> allowed (and bypasses the lock).
        uint256 aliceBefore = alice.balance;
        vm.prank(alice);
        pool.updateBacking(listingId, 4 ether);
        assertEq(_listingValue(listingId), 4 ether);
        assertEq(alice.balance, aliceBefore + 6 ether, "decrease refunds in withdraw-only");
    }

    /*//////////////////////////////////////////////////////////////
                        10. SOLVENCY
    //////////////////////////////////////////////////////////////*/

    /// @dev After a scripted sequence, the contract balance must cover every liability:
    ///      active backing + allocated-unclaimed backing + outstanding fee credits.
    function test_Solvency_HoldsAcrossSequence() public {
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 0.05 ether);

        (uint256 pA,) = _deposit(alice, 5 ether);
        (uint256 pB,) = _deposit(bob, 1 ether);
        (uint256 pC,) = _deposit(carol, 3 ether);

        // Acquisition 1 -> lands on B (target wA is past A's slot-1 range [0, wA), inside B's).
        uint256 r1 = _acquisitionToVrf(_weight(5 ether));
        // Acquisition 2 -> lands on A (target 0).
        uint256 r2 = _acquisitionToVrf(0);

        (,,, uint256 wonB,) = pool.acquisitions(r1);
        (,,, uint256 wonA,) = pool.acquisitions(r2);
        assertEq(wonB, pB);
        assertEq(wonA, pA);

        // B's purchaser takes ETH; A's purchaser relists at a new price (keepNFT economics for
        // alice, with the NFT re-entering the pool under a fresh listing) and later exits it.
        vm.prank(purchaser);
        pool.acceptDepositorBid(pB);
        uint256 relistedId = pool.nextListingId();
        vm.prank(purchaser);
        pool.relistNFT{value: 2 ether}(pA);

        // carol withdraws her still-active listing (past the acquisition's withdrawal lock window),
        // and the purchaser exits the relisted listing the same way.
        _clearWithdrawLock();
        vm.prank(carol);
        pool.withdrawListing(pC);
        vm.prank(purchaser);
        pool.withdrawListing(relistedId);

        _assertSolvent(pA, pB, pC);
    }

    /// @dev Like `_acquisitionTo` but accounts for a nonzero VRF price in the quote.
    function _acquisitionToVrf(uint256 randomWord) internal returns (uint256 requestId) {
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, randomWord);
    }

    function _assertSolvent(uint256 pA, uint256 pB, uint256 pC) internal view {
        uint256 liabilities;
        uint256[3] memory ids = [pA, pB, pC];
        for (uint256 i; i < ids.length; ++i) {
            FWA.ListingStatus st = _status(ids[i]);
            // Backing is still owed while a listing is Active or Allocated-but-unclaimed.
            if (st == FWA.ListingStatus.Active || st == FWA.ListingStatus.Allocated) {
                liabilities += _listingValue(ids[i]);
            }
        }
        liabilities += pool.feeCredit(alice) + pool.feeCredit(bob) + pool.feeCredit(carol)
            + pool.feeCredit(owner) + pool.feeCredit(purchaser);
        liabilities += pool.accruedOwnerFees(); // protocol fees held until the owner claims them

        assertGe(address(pool).balance, liabilities, "contract solvent for all liabilities");
    }

    /*//////////////////////////////////////////////////////////////
                            11. FUZZ (STATELESS)
    //////////////////////////////////////////////////////////////*/

    function testFuzz_Deposit_UpdatesAccumulators(uint256 value) public {
        value = bound(value, 1, 1e30); // weight = NUM/value stays > 0 and accumulators in range
        (uint256 listingId,) = _deposit(alice, value);

        assertEq(pool.totalWeight(), _weight(value), "weight == NUM/value");
        assertEq(pool.weightedBackingTotal(), _weight(value) * value, "weightedBackingTotal == weight*value");
        assertEq(_listingValue(listingId), value, "stored backing");
        assertEq(address(pool).balance, value, "backing escrowed");
    }

    function testFuzz_AcquisitionFee_MatchesFormula(uint256 vA, uint256 vB) public {
        vA = bound(vA, 1, 1e27);
        vB = bound(vB, 1, 1e27);
        _deposit(alice, vA);
        _deposit(bob, vB);

        // Inverse selection weight: EV = Σ(wᵢvᵢ)/Σwᵢ (harmonic mean of values); fee = EV·(1+surcharge).
        uint256 wA = _weight(vA);
        uint256 wB = _weight(vB);
        uint256 expectedEV = (wA * vA + wB * vB) / (wA + wB);
        uint256 expectedFee = expectedEV * (pool.BPS() + SURCHARGE_BPS) / pool.BPS();
        assertEq(pool.acquisitionFee(), expectedFee, "acquisitionFee matches EV formula");
    }

    /// @dev Selection must pick the listing whose cumulative weight range contains
    ///      `randomWord % totalWeight`. Slots are assigned in deposit order (1,2,3).
    function testFuzz_Selection_PicksListingContainingTarget(uint256 vA, uint256 vB, uint256 vC, uint256 word)
        public
    {
        vA = bound(vA, 1, 1e24);
        vB = bound(vB, 1, 1e24);
        vC = bound(vC, 1, 1e24);
        (uint256 pA,) = _deposit(alice, vA);
        (uint256 pB,) = _deposit(bob, vB);
        (uint256 pC,) = _deposit(carol, vC);

        // Inverse weights: cumulative ranges [0,wA), [wA,wA+wB), [wA+wB,total).
        uint256 wA = _weight(vA);
        uint256 wB = _weight(vB);
        uint256 wC = _weight(vC);
        uint256 total = wA + wB + wC;
        uint256 target = word % total;
        uint256 expected = target < wA ? pA : (target < wA + wB ? pB : pC);

        (,, uint256 reqTotal) = pool.quoteAcquisitionPrice();
        vm.deal(purchaser, purchaser.balance + reqTotal); // large backings -> large acquisition fee
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: reqTotal}(0, 0);
        wrapper.fulfill(address(pool), requestId, word);

        (,,, uint256 won,) = pool.acquisitions(requestId);
        assertEq(won, expected, "selected listing contains target");
    }

    function testFuzz_AcceptDepositorBid_SettlementDiscountMath(uint256 value, uint256 settlementDiscount) public {
        value = bound(value, 1, 100 ether);
        settlementDiscount = bound(settlementDiscount, MIN_SETTLEMENT_DISCOUNT_BPS, pool.BPS());
        pool.setUint(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, settlementDiscount);

        (uint256 listingId, uint256 tokenId) = _deposit(alice, value);
        _acquisitionTo(0); // single listing -> purchaser wins it

        // Purchaser gets the full settlementDiscount; no separate owner cut on a settlement.
        uint256 payout = value * settlementDiscount / pool.BPS();
        uint256 retained = value - payout; // the settlement penalty -> protocol (retainedToProtocol default)
        uint256 purchaserBefore = purchaser.balance;
        uint256 ownerFeesBefore = pool.accruedOwnerFees();

        vm.prank(purchaser);
        pool.acceptDepositorBid(listingId);

        assertEq(purchaser.balance, purchaserBefore + payout, "purchaser gets the full settlementDiscount");
        // The retained settlementDiscount is the protocol's whole take on the settlement.
        assertEq(pool.accruedOwnerFees(), ownerFeesBefore + retained, "owner accrues the retained settlementDiscount");
        assertEq(nft.ownerOf(tokenId), alice, "depositor gets NFT back");
        // Payout never exceeds the escrowed backing.
        assertLe(payout, value, "payout bounded by backing");
    }

    function testFuzz_RequestAcquisition_RefundsExcess(uint256 extra) public {
        extra = bound(extra, 0, 500 ether);
        _deposit(alice, 5 ether);
        (,, uint256 total) = pool.quoteAcquisitionPrice();

        uint256 before = purchaser.balance;
        vm.prank(purchaser);
        pool.acquire{value: total + extra}(0, 0);
        assertEq(purchaser.balance, before - total, "charged exactly the quoted total");
    }

    /*//////////////////////////////////////////////////////////////
                        12. CONCURRENT ACQUISITIONS
    //////////////////////////////////////////////////////////////*/

    /// @dev The motivating scenario: two acquisitions are in flight at once. The first wins the
    ///      largest listing and removes it; the second's callback must still acquisition a valid
    ///      remaining listing — never revert or strand.
    /// @dev Two acquisitions queued in one block both lock in the same cheap acquisition fee. Once the first
    ///      callback removes a listing, the thin pool's price has drifted past `selectionSlippageBps`, so
    ///      the second acquisition is refunded instead of paid — it cannot scoop the remaining listing at
    ///      the stale price. This is the core defence against the concurrent-drain exploit.
    function test_ConcurrentAcquisitions_SecondRefundedOnSlippage() public {
        (uint256 pA,) = _deposit(alice, 10 ether); // slot 1 (inverse selection weight: lowest weight)
        (uint256 pB,) = _deposit(bob, 1 ether); // slot 2
        (uint256 pC,) = _deposit(carol, 2 ether); // slot 3

        // Queue both acquisitions before any callback lands; both escrow the 3-listing acquisition fee.
        (,, uint256 total1) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r1 = pool.acquire{value: total1}(0, 0);
        (,, uint256 total2) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r2 = pool.acquire{value: total2}(0, 0);

        assertEq(uint256(_drawStatus(r1)), uint256(FWA.AcquisitionStatus.Pending));
        assertEq(uint256(_drawStatus(r2)), uint256(FWA.AcquisitionStatus.Pending));

        // Acquisition #1 wins A (target 0 -> slot 1), removing it. Live weight drops to wB + wC and the
        // acquisition fee shifts well past the 5% tolerance.
        wrapper.fulfill(address(pool), r1, 0);
        (,,, uint256 wonA,) = pool.acquisitions(r1);
        assertEq(wonA, pA, "acquisition 1 won listing A");
        assertEq(pool.totalWeight(), _weight(1 ether) + _weight(2 ether), "A removed from live pool");

        // Acquisition #2's escrowed fee is refunded; no listing is allocated and the pool is untouched.
        (,, uint256 escrowed2,,) = pool.acquisitions(r2);
        uint256 purchaserBefore = purchaser.balance;
        wrapper.fulfill(address(pool), r2, _weight(1 ether));

        assertEq(uint256(_drawStatus(r2)), uint256(FWA.AcquisitionStatus.Refunded), "acquisition 2 refunded on slippage");
        assertEq(purchaser.balance, purchaserBefore + escrowed2, "escrowed fee refunded to purchaser");
        assertEq(uint256(_status(pB)), uint256(FWA.ListingStatus.Active), "remaining listings stay active");
        assertEq(uint256(_status(pC)), uint256(FWA.ListingStatus.Active), "remaining listings stay active");
        assertEq(pool.totalWeight(), _weight(1 ether) + _weight(2 ether), "pool unchanged by the refund");
    }

    /// @dev The user's scenario: listings worth 1 ETH and 30 ETH, acquisition fee ~2 ETH. Draining both
    ///      via two same-block acquisitions is blocked — the first acquisition removing the 1 ETH listing spikes
    ///      the live price (up drift), so the second acquisition refunds rather than scooping the 30 ETH.
    function test_AcquisitionSlippage_ThinPool_UpDrift_Refunds() public {
        (uint256 pSmall,) = _deposit(alice, 1 ether); // slot 1, highest weight
        (uint256 pBig,) = _deposit(bob, 30 ether); // slot 2

        (,, uint256 total1) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r1 = pool.acquire{value: total1}(0, 0);
        (,, uint256 total2) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r2 = pool.acquire{value: total2}(0, 0);

        // Acquisition #1 acquisitions the cheap listing (target 0 -> slot 1). Pool collapses to just the 30 ETH
        // listing, so acquisitionFee leaps from ~2 ETH toward ~33 ETH.
        wrapper.fulfill(address(pool), r1, 0);
        (,,, uint256 won1,) = pool.acquisitions(r1);
        assertEq(won1, pSmall, "acquisition 1 took the cheap listing");

        (,, uint256 escrowed2,,) = pool.acquisitions(r2);
        uint256 purchaserBefore = purchaser.balance;
        // Any target lands in the lone remaining listing's range, but the acquisition refunds first.
        wrapper.fulfill(address(pool), r2, 0);

        assertEq(uint256(_drawStatus(r2)), uint256(FWA.AcquisitionStatus.Refunded), "acquisition 2 refunded, big listing safe");
        assertEq(purchaser.balance, purchaserBefore + escrowed2, "escrowed fee refunded");
        assertEq(uint256(_status(pBig)), uint256(FWA.ListingStatus.Active), "30 ETH listing never allocated");
    }

    /// @dev On a healthy pool of equal-value listings the harmonic-mean price is unchanged when one
    ///      listing is removed, so concurrent acquisitions drift 0% and both resolve normally.
    function test_AcquisitionSlippage_HealthyPool_BothFulfill() public {
        uint256[] memory ids = new uint256[](5);
        for (uint256 i = 0; i < 5; i++) {
            (ids[i],) = _deposit(alice, 5 ether);
        }

        (,, uint256 total1) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r1 = pool.acquire{value: total1}(0, 0);
        (,, uint256 total2) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r2 = pool.acquire{value: total2}(0, 0);

        wrapper.fulfill(address(pool), r1, 0); // slot 1
        assertEq(uint256(_drawStatus(r1)), uint256(FWA.AcquisitionStatus.Fulfilled), "acquisition 1 resolves");

        wrapper.fulfill(address(pool), r2, _weight(5 ether)); // next live slot
        assertEq(uint256(_drawStatus(r2)), uint256(FWA.AcquisitionStatus.Fulfilled), "acquisition 2 resolves, no false refund");

        (,,, uint256 won1,) = pool.acquisitions(r1);
        (,,, uint256 won2,) = pool.acquisitions(r2);
        assertTrue(won1 != 0 && won2 != 0 && won1 != won2, "two distinct listings allocated");
    }

    /// @dev Removing the 10 ETH listing from {10,1,2} drifts the acquisition fee down ~28.9%. Helper runs
    ///      that scenario at the given tolerance and returns the second acquisition's resolved status.
    function _boundaryRun(uint256 slippageBps) internal returns (FWA.AcquisitionStatus) {
        (uint256 pA,) = _deposit(alice, 10 ether); // slot, lowest weight
        _deposit(bob, 1 ether);
        _deposit(carol, 2 ether);

        pool.setUint(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, slippageBps);

        (,, uint256 total1) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r1 = pool.acquire{value: total1}(0, 0);
        (,, uint256 total2) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 r2 = pool.acquire{value: total2}(0, 0);

        wrapper.fulfill(address(pool), r1, 0); // removes the 10 ETH listing
        (,,, uint256 won1,) = pool.acquisitions(r1);
        assertEq(won1, pA, "boundary setup: 10 ETH listing removed first");

        wrapper.fulfill(address(pool), r2, _weight(1 ether));
        return _drawStatus(r2);
    }

    function test_AcquisitionSlippage_Boundary_BelowToleranceRefunds() public {
        assertEq(
            uint256(_boundaryRun(2800)), uint256(FWA.AcquisitionStatus.Refunded), "2800bps < ~28.9% drift: refund"
        );
    }

    function test_AcquisitionSlippage_Boundary_AboveTolerancePays() public {
        assertEq(
            uint256(_boundaryRun(3000)), uint256(FWA.AcquisitionStatus.Fulfilled), "3000bps > ~28.9% drift: pays"
        );
    }

    function test_SetAcquisitionSlippageBps() public {
        vm.expectEmit(true, false, false, true, address(pool));
        emit FWA.ConfigSet(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, 250);
        pool.setUint(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, 250);
        assertEq(pool.selectionSlippageBps(), 250, "tolerance updated");

        // Capped at BPS.
        uint256 tooHigh = pool.BPS() + 1;
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, tooHigh);

        // Only the owner.
        vm.prank(alice);
        vm.expectRevert();
        pool.setUint(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, 100);
    }

    /*//////////////////////////////////////////////////////////////
                        13. WITHDRAWAL LOCK WINDOW
    //////////////////////////////////////////////////////////////*/

    function test_Withdraw_AllowedBeforeAnyAcquisition() public {
        (uint256 pA,) = _deposit(alice, 5 ether);
        // No acquisition has happened (lastSelectionBlock == 0), so withdrawals are open.
        vm.prank(alice);
        pool.withdrawListing(pA);
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Withdrawn));
    }

    function test_Withdraw_BlockedWithinWindow_AllowedAfter() public {
        (uint256 pA,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether); // keep the pool non-empty after the acquisition

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0); // sets lastSelectionBlock = current block

        // Within the window: blocked.
        vm.prank(alice);
        vm.expectRevert(FWA.WithdrawLocked.selector);
        pool.withdrawListing(pA);

        // The last block of the gate window (lastSelectionBlock + maxCallbackDelayBlocks): still blocked.
        vm.roll(block.number + pool.maxCallbackDelayBlocks());
        vm.prank(alice);
        vm.expectRevert(FWA.WithdrawLocked.selector);
        pool.withdrawListing(pA);

        // One block past the horizon: the gate reopens (any still-pending request is now refund-only).
        vm.roll(block.number + 1);
        vm.prank(alice);
        pool.withdrawListing(pA);
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Withdrawn));
    }

    /*//////////////////////////////////////////////////////////////
                        14. ESCROW + CANCEL/REFUND
    //////////////////////////////////////////////////////////////*/

    function test_RequestAcquisition_EscrowsFee_NotDistributed() public {
        (uint256 pA,) = _deposit(alice, 5 ether);
        uint256 fee = pool.acquisitionFee();
        (,, uint256 total) = pool.quoteAcquisitionPrice();

        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);

        // The fee is held in the acquisition, not distributed: no credit accrues and the contract
        // holds backing + escrowed fee.
        (,, uint256 priceEscrowed,,) = pool.acquisitions(requestId);
        assertEq(priceEscrowed, fee, "fee escrowed in acquisition");
        assertEq(pool.pendingFees(pA), 0, "no distribution at request");
        assertEq(pool.feeCredit(alice), 0, "no credit at request");
        assertEq(address(pool).balance, 5 ether + fee, "backing + escrowed fee held");
    }

    function test_CancelAcquisition_RefundsFeeAfterTimeout() public {
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 0.1 ether); // nonzero VRF fee to separate it from the acquisition fee
        (uint256 pA,) = _deposit(alice, 5 ether);

        uint256 fee = pool.acquisitionFee();
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        uint256 requestBlock = block.number;

        // Too early to cancel.
        vm.expectRevert(FWA.SelectionNotStale.selector);
        pool.cancelAcquisition(requestId);

        vm.roll(requestBlock + pool.selectionTimeoutBlocks());

        uint256 purchaserBefore = purchaser.balance;
        pool.cancelAcquisition(requestId); // permissionless; refund goes to the purchaser

        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Cancelled), "acquisition cancelled");
        assertEq(purchaser.balance, purchaserBefore + fee, "acquisition fee refunded (VRF fee not)");
        // Listing untouched; pool intact.
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Active), "listing still active");
        assertEq(pool.totalWeight(), _weight(5 ether), "pool unchanged");

        // A late callback after cancel must revert — no double settle.
        vm.expectRevert(FWA.UnknownRequest.selector);
        wrapper.fulfill(address(pool), requestId, 0);
    }

    function test_CancelAcquisition_RevertsForNonPending() public {
        _deposit(alice, 5 ether);
        uint256 requestId = _acquisitionTo(0); // fulfilled acquisition
        vm.roll(block.number + pool.selectionTimeoutBlocks());
        vm.expectRevert(FWA.AcquisitionNotPending.selector);
        pool.cancelAcquisition(requestId);
    }

    function test_Fulfill_EmptyPool_RefundsPurchaser() public {
        (uint256 pA,) = _deposit(alice, 5 ether);

        uint256 fee = pool.acquisitionFee();
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);

        // Past the withdrawal window, the depositor exits, emptying the pool before the callback.
        _clearWithdrawLock();
        vm.prank(alice);
        pool.withdrawListing(pA);
        assertEq(pool.totalWeight(), 0, "pool emptied");

        uint256 purchaserBefore = purchaser.balance;
        wrapper.fulfill(address(pool), requestId, 12345); // empty-pool path

        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Refunded), "refunded, no listing");
        assertEq(purchaser.balance, purchaserBefore + fee, "escrowed fee refunded to purchaser");
    }

    /*//////////////////////////////////////////////////////////////
                        15. WINDOW CONFIG
    //////////////////////////////////////////////////////////////*/

    function test_SetWindows_OnlyOwner() public {
        vm.startPrank(alice);
        vm.expectRevert(); // solady Ownable: Unauthorized
        pool.setUint(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, 10);
        vm.expectRevert();
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, 8);
        vm.expectRevert();
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, 30);
        vm.expectRevert();
        pool.setUint(FWAConfigKeys.MAX_ACTIVATIONS_PER_CALLBACK, 8);
        vm.stopPrank();
    }

    function test_WindowInvariants_CrossValidated() public {
        uint256 c = REQUEST_CONFIRMATIONS; // 3
        uint256 d = pool.activationDelayBlocks(); // 10

        // R (maxCallbackDelayBlocks) must stay in [C, C+D): below C, or at/above C+D, reverts.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, c - 1);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, c + d); // == C+D, not strictly below
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, c + d - 1); // just inside -> allowed
        assertEq(pool.maxCallbackDelayBlocks(), c + d - 1);
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, 8); // restore

        // selectionTimeoutBlocks must stay strictly above R.
        uint256 r = pool.maxCallbackDelayBlocks(); // 8
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, r); // == R, not strictly above
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, r + 1); // allowed
        assertEq(pool.selectionTimeoutBlocks(), r + 1);

        // requestConfirmations is floored at the Chainlink minimum of 3.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.REQUEST_CONFIRMATIONS, 2);

        // activationDelayBlocks must actually delay (>= 1).
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, 0);

        // maxActivationsPerCallback must be >= 1.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_ACTIVATIONS_PER_CALLBACK, 0);
    }

    function test_SetWindows_CappedAtOneDay() public {
        uint256 max = MAX_WINDOW_BLOCKS;

        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, max + 1);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, max + 1);

        // Exactly at the cap is allowed for the delay and the timeout.
        pool.setUint(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, max);
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, max);
        assertEq(pool.activationDelayBlocks(), max);
        assertEq(pool.selectionTimeoutBlocks(), max);
    }

    /*//////////////////////////////////////////////////////////////
                        16. OWNER PROTOCOL FEES
    //////////////////////////////////////////////////////////////*/

    function test_OwnerAcquisitionFee_TakenFromFee_DepositorsGetRest() public {
        _deposit(alice, 5 ether);
        (uint256 pB,) = _deposit(bob, 1 ether);

        uint256 fee = pool.acquisitionFee();
        uint256 purchaserBefore = purchaser.balance;
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), requestId, 0); // A wins

        // Owner gets 1% of the fee; the rest is split among depositors. The purchaser paid the
        // same `total` as before (the cut comes out of the depositor surcharge, not on top).
        uint256 expectedOwnerCut = fee * pool.ownerAcquisitionFeeBps() / pool.BPS();
        assertEq(pool.accruedOwnerFees(), expectedOwnerCut, "owner accrues acquisition cut");
        assertEq(purchaser.balance, purchaserBefore - total, "purchaser price unchanged");

        // alice (won A, settled to credit) + bob (still pending on B) together hold the other 99%.
        uint256 depositorShare = pool.feeCredit(alice) + pool.pendingFees(pB);
        assertApproxEqAbs(depositorShare + expectedOwnerCut, fee, 1e6, "owner + depositors == fee");
    }

    function test_OwnerAcquisitionFee_ZeroDisables() public {
        pool.setUint(FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS, 0);
        _deposit(alice, 5 ether);

        _acquisitionTo(0);
        assertEq(pool.accruedOwnerFees(), 0, "no owner cut when disabled");
    }

    function test_PayoutFees_PermissionlessSendsToPayoutAddress() public {
        _deposit(alice, 5 ether);
        uint256 fee = pool.acquisitionFee();
        _acquisitionTo(0);

        uint256 expected = fee * pool.ownerAcquisitionFeeBps() / pool.BPS();
        assertEq(pool.accruedOwnerFees(), expected, "fees accrued");

        address payee = pool.payoutAddress(); // defaults to the deployer/owner
        uint256 payeeBefore = payee.balance;
        uint256 contractBefore = address(pool).balance;

        vm.prank(bob); // anyone can trigger the payout
        uint256 paid = pool.payoutFees();

        assertEq(paid, expected, "paid accrued amount");
        assertEq(pool.accruedOwnerFees(), 0, "fees zeroed");
        assertEq(payee.balance, payeeBefore + expected, "payout address paid");
        assertEq(address(pool).balance, contractBefore - expected, "left the contract");
    }

    function test_PayoutFees_RevertsWhenZero() public {
        vm.expectRevert(FWA.NoOwnerFees.selector);
        pool.payoutFees();
    }

    function test_SetPayoutAddress_RoutesFeesAndGuards() public {
        vm.prank(alice);
        vm.expectRevert(); // solady Ownable: Unauthorized
        pool.setAddr(FWAConfigKeys.PAYOUT_ADDRESS, carol);

        vm.expectRevert(FWA.InvalidConfig.selector); // zero address rejected
        pool.setAddr(FWAConfigKeys.PAYOUT_ADDRESS, address(0));

        pool.setAddr(FWAConfigKeys.PAYOUT_ADDRESS, carol);
        assertEq(pool.payoutAddress(), carol);

        // Fees now flow to the new payout address.
        _deposit(alice, 5 ether);
        uint256 fee = pool.acquisitionFee();
        _acquisitionTo(0);
        uint256 expected = fee * pool.ownerAcquisitionFeeBps() / pool.BPS();

        uint256 carolBefore = carol.balance;
        vm.prank(bob);
        pool.payoutFees();
        assertEq(carol.balance, carolBefore + expected, "fees routed to new payout address");
    }

    function test_SetOwnerFeeBps_OnlyOwnerAndBounds() public {
        uint256 bps = pool.BPS();
        uint256 settlementDiscount = pool.settlementDiscountBps();
        uint256 minSettlementDiscount = MIN_SETTLEMENT_DISCOUNT_BPS;

        vm.prank(alice);
        vm.expectRevert();
        pool.setUint(FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS, 50);

        // Acquisition cut capped at BPS.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS, bps + 1);

        // SettlementDiscount cut can't exceed the current settlementDiscount.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS, settlementDiscount + 1);

        // ...and the settlementDiscount can't be lowered below the owner's settlementDiscount cut.
        pool.setUint(FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS, minSettlementDiscount);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, minSettlementDiscount - 1);
    }

    /*//////////////////////////////////////////////////////////////
                        17. EMERGENCY WITHDRAW-ONLY
    //////////////////////////////////////////////////////////////*/

    function test_WithdrawOnly_BlocksAcquisitionsAndDeposits() public {
        _deposit(alice, 5 ether);
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        vm.expectRevert(FWA.WithdrawOnlyActive.selector);
        pool.acquire{value: total}(0, 0);

        uint256 tokenId = nextTokenId++;
        nft.mint(bob, tokenId);
        vm.startPrank(bob);
        nft.approve(address(pool), tokenId);
        vm.expectRevert(FWA.WithdrawOnlyActive.selector);
        pool.listNFT{value: 1 ether}(address(nft), tokenId);
        vm.stopPrank();
    }

    function test_WithdrawOnly_ExitGateSelfClearsWithinHorizon() public {
        (uint256 pA,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0); // pending == 1, gate armed at lastSelectionBlock

        // Emergency mode halts NEW acquisitions, but an active-listing exit within the horizon is still
        // gated — an instant exit here could steer the still-honorable live word.
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        vm.prank(alice);
        vm.expectRevert(FWA.WithdrawLocked.selector);
        pool.withdrawListing(pA);

        // Because no new acquisition can refresh lastSelectionBlock, the gate self-clears within
        // maxCallbackDelayBlocks and the depositor can exit — the emergency SLA is ≤ R blocks.
        _clearWithdrawLock();
        vm.prank(alice);
        pool.withdrawListing(pA);
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Withdrawn));
    }

    function test_WithdrawOnly_StagedListingCancelsAfterWindow() public {
        _deposit(alice, 5 ether);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0); // one live word -> deposits stage
        uint256 acqBlock = block.number;

        (uint256 staged, uint256 tokenId) = _deposit(bob, 1 ether);
        assertEq(uint256(_status(staged)), uint256(FWA.ListingStatus.Staged));

        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);

        // The cancel is exit-gated while a live word could still sweep the maturing staged listing into
        // its draw — otherwise cancelling post-word would steer the selection.
        vm.prank(bob);
        vm.expectRevert(FWA.WithdrawLocked.selector);
        pool.cancelStagedListing(staged);

        // withdrawOnly halts new acquisitions, so the gate self-clears once past the honored window; the
        // staged deposit's escape hatch still works, just delayed by that window.
        vm.roll(acqBlock + pool.maxCallbackDelayBlocks() + 1);
        uint256 bobBefore = bob.balance;
        vm.prank(bob);
        pool.cancelStagedListing(staged);
        assertEq(uint256(_status(staged)), uint256(FWA.ListingStatus.Withdrawn));
        assertEq(nft.ownerOf(tokenId), bob, "NFT returned");
        assertEq(bob.balance, bobBefore + 1 ether, "backing returned");
    }

    function test_WithdrawOnly_StillAllowsClaimsAndCancel() public {
        (uint256 pWin,) = _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);

        // A pending acquisition that we'll cancel, plus a allocated listing to claim.
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 stuck = pool.acquire{value: total}(0, 0);
        uint256 stuckBlock = block.number;

        (,, uint256 total2) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 allocated = pool.acquire{value: total2}(0, 0);
        wrapper.fulfill(address(pool), allocated, 0); // purchaser wins pWin

        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);

        // Purchaser can still claim under emergency mode.
        vm.prank(purchaser);
        pool.keepNFT(pWin);
        assertEq(uint256(_status(pWin)), uint256(FWA.ListingStatus.Settled));

        // And a stale acquisition can still be cancelled + refunded under emergency mode.
        vm.roll(stuckBlock + pool.selectionTimeoutBlocks());
        uint256 purchaserBefore = purchaser.balance;
        pool.cancelAcquisition(stuck);
        assertEq(uint256(_drawStatus(stuck)), uint256(FWA.AcquisitionStatus.Cancelled));
        assertGt(purchaser.balance, purchaserBefore, "refund paid under emergency mode");
    }

    function test_WithdrawOnly_Toggle_RestoresAcquisitions() public {
        _deposit(alice, 5 ether);
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, false);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0); // works again
        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Pending));
    }

    function test_SetWithdrawOnly_OnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
    }

    /*//////////////////////////////////////////////////////////////
                        18. LOADING PHASE (acquisitionsEnabled)
    //////////////////////////////////////////////////////////////*/

    function test_AcquisitionsDisabled_ByDefaultOnDeploy() public {
        FWA fresh = new FWA(address(wrapper), 1, bytes32(0));
        // Deploys in the loading phase: acquiring on a fresh pool reverts before any other check.
        vm.expectRevert(FWA.AcquisitionsNotEnabled.selector);
        fresh.acquire(0, 0);
    }

    function test_Loading_AllowsDepositAndWithdraw_BlocksAcquisitions() public {
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, false); // back to loading

        // Deposits are allowed while loading.
        (uint256 pA,) = _deposit(alice, 5 ether);
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Active));

        // Acquisitions are blocked while loading.
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        vm.expectRevert(FWA.AcquisitionsNotEnabled.selector);
        pool.acquire{value: total}(0, 0);

        // Withdrawals are allowed while loading (no acquisition has happened, so no lock).
        vm.prank(alice);
        pool.withdrawListing(pA);
        assertEq(uint256(_status(pA)), uint256(FWA.ListingStatus.Withdrawn));
    }

    function test_Loading_GoLive_ThenAcquisitionsWork() public {
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, false);
        _deposit(alice, 5 ether);

        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true); // open the game
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 requestId = pool.acquire{value: total}(0, 0);
        assertEq(uint256(_drawStatus(requestId)), uint256(FWA.AcquisitionStatus.Pending));
    }

    function test_SetAcquisitionsEnabled_OnlyOwner() public {
        vm.prank(alice);
        vm.expectRevert();
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, false);
    }

    /*//////////////////////////////////////////////////////////////
                              GRAND LISTING
    //////////////////////////////////////////////////////////////*/

    /// @dev Depositor share of an acquisition fee (after the owner cut), mirroring the contract.
    function _distributable(uint256 fee) internal view returns (uint256) {
        return fee * (pool.BPS() - pool.ownerAcquisitionFeeBps()) / pool.BPS();
    }

    function test_TopListing_AutoClaimedOnFirstDeposit() public {
        assertEq(pool.topListingId(), 0, "no top before any deposit");
        (uint256 p1,) = _deposit(alice, 5 ether);
        assertEq(pool.topListingId(), p1, "first deposit auto-takes the vacant top");
        // A later deposit clearing the bar (10e >= 5e * 1.1) auto-seizes the top on deposit.
        (uint256 p2,) = _deposit(bob, 10 ether);
        assertEq(pool.topListingId(), p2, "a larger later deposit auto-seizes the top");
    }

    function test_TopListing_AutoSeizedByLargerDeposit() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        _deposit(alice, 5 ether); // auto-top
        _deposit(bob, 1 ether);

        _acquisitionTo(_weight(5 ether)); // acquisition bob; top survives and accrues the topListingShare
        uint256 pot = pool.topListingPot();
        assertGt(pot, 0, "top accrued a pot");

        // Carol's deposit clears the top (5e) by the 10% threshold and auto-seizes it on deposit,
        // settling alice's accrued pot to her credit and resetting the pot for the new holder.
        uint256 aliceCreditBefore = pool.feeCredit(alice);
        (uint256 carolListing,) = _deposit(carol, 6 ether);

        assertEq(pool.topListingId(), carolListing, "carol's deposit seized the top");
        assertEq(pool.topListingPot(), 0, "pot reset for the new holder");
        assertEq(pool.feeCredit(alice) - aliceCreditBefore, pot, "outgoing holder banked exactly the pot");
    }

    function test_TopListing_BelowThresholdDepositDoesNotSeize() public {
        (uint256 top,) = _deposit(alice, 5 ether); // top; bar = 5e * 1.1 = 5.5e
        _deposit(bob, 5.5 ether - 1); // just under the bar -> no auto-seize
        assertEq(pool.topListingId(), top, "below-threshold deposit leaves the top");
    }

    /// @dev Regression: the default `callbackGasLimit` must clear the real cost of the VRF
    ///      fulfillment callback, or the coordinator runs the callback out of gas and the acquisition is
    ///      never recorded on-chain (a silently-lost acquisition). Acquisitioning the top exercises the heaviest
    ///      path (selection walk + fee distribution + grand-listing settle via `_vacateTop`).
    function test_CallbackGasLimit_Default_CoversFulfillCost() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000); // make sure the top-settle branch runs in fulfill
        _deposit(alice, 5 ether); // auto-top, slot 1
        _deposit(bob, 1 ether); // slot 2

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 reqId = pool.acquire{value: total}(0, 0);

        uint256[] memory words = new uint256[](1);
        words[0] = 0; // acquisition slot 1 (the top) -> hits the _vacateTop settle path

        vm.prank(address(wrapper));
        uint256 g = gasleft();
        pool.rawFulfillRandomWords(reqId, words);
        uint256 used = g - gasleft();
        emit log_named_uint("fulfill callback gas", used);

        assertLt(used, pool.callbackGasLimit(), "default callbackGasLimit must cover fulfill cost");
        assertGe(
            pool.callbackGasLimit(), used + 100_000, "default callbackGasLimit must keep headroom over fulfill gas"
        );
    }

    function test_TopListing_TitheAccruesOnAcquisition() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000); // 10%
        (uint256 top,) = _deposit(alice, 5 ether); // auto-top, slot 1
        _deposit(bob, 1 ether); // slot 2

        uint256 fee = pool.acquisitionFee();
        uint256 distributable = _distributable(fee);
        uint256 topListingShare = distributable * pool.topListingShareBps() / pool.BPS();

        _acquisitionTo(_weight(5 ether)); // target past alice's range -> acquisitions bob; top survives

        assertEq(pool.topListingId(), top, "top survives a non-top acquisition");
        assertEq(pool.topListingPot(), topListingShare, "pot grew by exactly the topListingShare");
        assertApproxEqRel(pool.pendingFees(top), (distributable - topListingShare) / 2, 1e12, "equal split on the remainder");
    }

    function test_TopListing_NoTop_TitheFoldsBack() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        _deposit(alice, 5 ether); // slot 1, auto-top
        _deposit(bob, 1 ether); // slot 2
        (uint256 carolListing,) = _deposit(carol, 1 ether); // slot 3

        _acquisitionTo(0); // acquisitions slot 1 (the top) -> vacates it
        assertEq(pool.topListingId(), 0, "top vacated when allocated");

        // No top now: an acquisition takes no topListingShare and folds the full distributable into the equal split.
        uint256 carolPendBefore = pool.pendingFees(carolListing);
        uint256 dist = _distributable(pool.acquisitionFee());
        _acquisitionTo(0); // acquisitions bob (lowest remaining slot); carol survives

        assertEq(pool.topListingPot(), 0, "no top -> no topListingShare accrued");
        assertApproxEqRel(
            pool.pendingFees(carolListing) - carolPendBefore, dist / 2, 1e12, "full half-share, topListingShare folded back"
        );
    }

    function test_TopListing_AcquisitionnTop_SettlesPotAndTithe() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        _deposit(alice, 5 ether); // slot 1, auto-top
        _deposit(bob, 1 ether); // slot 2

        uint256 dist = _distributable(pool.acquisitionFee());
        uint256 topListingShare = dist * pool.topListingShareBps() / pool.BPS();

        _acquisitionTo(0); // acquisitions slot 1 = the top (alice)

        assertEq(pool.topListingId(), 0, "top vacated on acquisition");
        assertEq(pool.topListingPot(), 0, "pot reset");
        // Alice banks her equal share of (dist - topListingShare) over the 2 listings, plus the full pot
        // (this acquisition's topListingShare), settled together as the top leaves.
        assertApproxEqRel(pool.feeCredit(alice), (dist - topListingShare) / 2 + topListingShare, 1e12, "final share + pot settled");
    }

    function test_TopListing_WithdrawnTop_SettlesPot() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        (uint256 top, uint256 crownToken) = _deposit(alice, 5 ether); // auto-top
        _deposit(bob, 1 ether);

        uint256 topListingShare = _distributable(pool.acquisitionFee()) * pool.topListingShareBps() / pool.BPS();
        _acquisitionTo(_weight(5 ether)); // acquisition bob; top survives and accrues the topListingShare
        assertEq(pool.topListingPot(), topListingShare);

        _clearWithdrawLock();
        uint256 aliceCreditBefore = pool.feeCredit(alice);
        uint256 alicePending = pool.pendingFees(top); // normal equal share, still pending

        vm.prank(alice);
        pool.withdrawListing(top);

        assertEq(pool.topListingId(), 0, "top vacated on withdraw");
        assertEq(pool.topListingPot(), 0, "pot reset");
        assertApproxEqRel(
            pool.feeCredit(alice) - aliceCreditBefore, alicePending + topListingShare, 1e12, "pending share + pot settled"
        );
        assertEq(nft.ownerOf(crownToken), alice, "NFT returned");
    }

    function test_TopListing_Takeover_SettlesOutgoingHolder() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        (uint256 top,) = _deposit(alice, 1 ether); // auto-top, slot 1
        (uint256 chal,) = _deposit(bob, 1 ether); // 1 < 1.1 bar -> no seize, slot 2
        _deposit(carol, 0.5 ether); // sacrifice to acquisition, slot 3

        _acquisitionTo(_weight(1 ether) + _weight(1 ether)); // acquisition slot 3 (carol); top survives, accrues
        uint256 pot = pool.topListingPot();
        assertGt(pot, 0, "top accrued a pot");
        assertEq(pool.topListingId(), top, "alice still crowned after a non-top acquisition");

        // Lower the threshold so bob's existing 1e clears alice's 1e bar; bob seizes via the claim,
        // which must settle the outgoing holder's pot.
        pool.setUint(FWAConfigKeys.TOP_THRESHOLD_BPS, 0);
        uint256 aliceCreditBefore = pool.feeCredit(alice);
        vm.prank(bob);
        pool.claimTopSpot(chal);

        assertEq(pool.topListingId(), chal, "bob seized the top");
        assertEq(pool.topListingPot(), 0, "pot reset for the new holder");
        assertEq(pool.feeCredit(alice) - aliceCreditBefore, pot, "outgoing holder banked exactly the pot");
    }

    function test_TopListing_AutoSeizedByUpdateBacking() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        (uint256 top,) = _deposit(alice, 5 ether); // auto-top
        _deposit(bob, 1 ether);
        (uint256 carolListing,) = _deposit(carol, 1 ether); // below bar, no seize

        _acquisitionTo(_weight(5 ether)); // acquisition bob; alice's top accrues the topListingShare
        uint256 pot = pool.topListingPot();
        assertGt(pot, 0, "top accrued a pot");
        assertEq(pool.topListingId(), top, "alice still crowned");

        // Carol raises her existing listing above the bar; the re-price auto-seizes the top on the
        // spot, settling alice's pot just like a threshold-clearing deposit would.
        _clearWithdrawLock();
        uint256 aliceCreditBefore = pool.feeCredit(alice);
        vm.prank(carol);
        pool.updateBacking{value: 5 ether}(carolListing, 6 ether); // 6e clears 5e by the 10%

        assertEq(pool.topListingId(), carolListing, "re-price seized the top");
        assertEq(pool.topListingPot(), 0, "pot reset for the new holder");
        assertEq(pool.feeCredit(alice) - aliceCreditBefore, pot, "outgoing holder banked exactly the pot");
    }

    function test_TopListing_RaiseOwnValueKeepsTop() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        (uint256 top,) = _deposit(alice, 5 ether); // auto-top
        _deposit(bob, 1 ether);
        _acquisitionTo(_weight(5 ether)); // acquisition bob; alice's top accrues a pot
        uint256 pot = pool.topListingPot();
        assertGt(pot, 0, "top accrued a pot");

        // Raising your OWN top adds backing but keeps the top and its in-progress pot (no
        // self-seize that would wipe the pot).
        _clearWithdrawLock();
        vm.prank(alice);
        pool.updateBacking{value: 5 ether}(top, 10 ether);
        assertEq(pool.topListingId(), top, "raising own top keeps it");
        assertEq(pool.topListingPot(), pot, "pot preserved on a self-raise");
    }

    function test_TopListing_LowerOwnValueForfeitsTop() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        (uint256 top,) = _deposit(alice, 10 ether); // auto-top
        _deposit(bob, 1 ether);
        _acquisitionTo(_weight(10 ether)); // acquisition bob; alice's top accrues a pot
        uint256 pot = pool.topListingPot();
        assertGt(pot, 0, "top accrued a pot");
        uint256 aliceCreditBefore = pool.feeCredit(alice);

        // Lowering your own backing forfeits the top: it vacates and the pot settles to the holder.
        _clearWithdrawLock();
        vm.prank(alice);
        pool.updateBacking(top, 2 ether); // lower (refunds 8e)
        assertEq(pool.topListingId(), 0, "lowering own backing forfeits the top");
        assertEq(pool.topListingPot(), 0, "pot settled on forfeit");
        assertGe(pool.feeCredit(alice) - aliceCreditBefore, pot, "holder banked at least the forfeited pot");
    }

    function test_ClaimTopSpot_RevertsBelowThreshold() public {
        (uint256 top,) = _deposit(alice, 5 ether); // top; bar = 5e * 1.1 = 5.5e
        (uint256 chal,) = _deposit(bob, 5.5 ether - 1);
        vm.prank(bob);
        vm.expectRevert(FWA.TopNotBeaten.selector);
        pool.claimTopSpot(chal);
        assertEq(pool.topListingId(), top, "top unchanged below threshold");
    }

    function test_TopListing_DepositExactlyAtBarSeizes() public {
        (uint256 top,) = _deposit(alice, 5 ether); // top; bar = 5.5e exactly
        (uint256 chal,) = _deposit(bob, 5.5 ether); // exactly at the bar -> auto-seizes (>=)
        assertEq(pool.topListingId(), chal, "a deposit exactly at the bar seizes the top");
        assertNotEq(top, chal);
    }

    function test_TopListing_DepositTiesAtZeroThreshold() public {
        pool.setUint(FWAConfigKeys.TOP_THRESHOLD_BPS, 0);
        (uint256 top,) = _deposit(alice, 5 ether); // top; bar = 5e at threshold 0
        (uint256 chal,) = _deposit(bob, 5 ether); // equal value ties and seizes (>=)
        assertEq(pool.topListingId(), chal, "an equal deposit ties and seizes when threshold is 0");
        assertNotEq(top, chal);
    }

    function test_ClaimTopSpot_RevertsNonDepositor() public {
        _deposit(alice, 5 ether);
        (uint256 chal,) = _deposit(bob, 10 ether);
        vm.prank(carol); // not the depositor of `chal`
        vm.expectRevert(FWA.NotDepositor.selector);
        pool.claimTopSpot(chal);
    }

    function test_ClaimTopSpot_RevertsNotActive() public {
        _deposit(alice, 5 ether); // top, slot 1
        (uint256 chal,) = _deposit(bob, 10 ether); // slot 2
        _acquisitionTo(_weight(5 ether)); // acquisition bob's listing -> no longer active
        vm.prank(bob);
        vm.expectRevert(FWA.ListingNotActive.selector);
        pool.claimTopSpot(chal);
    }

    function test_ClaimTopSpot_SelfClaimIsNoOp() public {
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 1_000);
        (uint256 top,) = _deposit(alice, 5 ether); // auto-top
        _deposit(bob, 1 ether);
        _acquisitionTo(_weight(5 ether)); // acquisition bob; top accrues a pot

        uint256 pot = pool.topListingPot();
        assertGt(pot, 0, "pot accrued");
        uint256 aliceCreditBefore = pool.feeCredit(alice);

        vm.prank(alice);
        pool.claimTopSpot(top); // self-claim must NOT settle/zero the in-progress pot

        assertEq(pool.topListingId(), top, "still crowned");
        assertEq(pool.topListingPot(), pot, "pot preserved (not zeroed)");
        assertEq(pool.feeCredit(alice), aliceCreditBefore, "no premature settlement");
    }

    function test_ClaimTopSpot_EmptyTop_FirstClaimerTakes() public {
        _deposit(alice, 5 ether); // top, slot 1
        (uint256 bobListing,) = _deposit(bob, 1 ether); // slot 2
        _acquisitionTo(0); // acquisition the top (slot 1) -> vacant
        assertEq(pool.topListingId(), 0, "top vacant");

        // A vacant top has no value bar: the first active recipient takes it, even though smaller.
        vm.prank(bob);
        pool.claimTopSpot(bobListing);
        assertEq(pool.topListingId(), bobListing, "first active recipient takes a vacant top");
    }

    function test_SetTopListingShareBps_OnlyOwner_Bounds() public {
        uint256 overBps = pool.BPS() + 1; // read before arming expectRevert

        vm.prank(alice);
        vm.expectRevert();
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 500);

        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, overBps);

        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 2_000);
        assertEq(pool.topListingShareBps(), 2_000);
    }

    function test_SetTopThresholdBps_OnlyOwner_Bounds() public {
        uint256 overBps = pool.BPS() + 1; // read before arming expectRevert

        vm.prank(alice);
        vm.expectRevert();
        pool.setUint(FWAConfigKeys.TOP_THRESHOLD_BPS, 500);

        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.TOP_THRESHOLD_BPS, overBps);

        pool.setUint(FWAConfigKeys.TOP_THRESHOLD_BPS, 0);
        assertEq(pool.topThresholdBps(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                       RETAINED SETTLEMENT DISCOUNT ROUTING
    //////////////////////////////////////////////////////////////*/

    function test_RetainedToProtocol_DefaultTrue_AccruesToOwner() public {
        assertTrue(pool.retainedToProtocol(), "defaults to protocol");

        // Capture the active depositor's pending fee just before the claim (it was set by the acquisition).
        (uint256 aliceListing,) = _deposit(alice, 5 ether);
        (uint256 bobListing,) = _deposit(bob, 1 ether);
        _acquisitionTo(_weight(5 ether));
        uint256 retained = 1 ether - (1 ether * pool.settlementDiscountBps() / pool.BPS());
        uint256 ownerBefore = pool.accruedOwnerFees();
        uint256 alicePendingBefore = pool.pendingFees(aliceListing);

        vm.prank(purchaser);
        pool.acceptDepositorBid(bobListing);

        // The settlement penalty is the protocol's whole take on a settlement (no separate owner cut);
        // the active depositor pool receives nothing from the claim.
        assertEq(pool.accruedOwnerFees(), ownerBefore + retained, "retained -> owner");
        assertEq(pool.pendingFees(aliceListing), alicePendingBefore, "depositor pool unchanged");
    }

    function test_RetainedToProtocol_Toggled_SharesWithDepositors() public {
        pool.setBool(FWAConfigKeys.RETAINED_TO_PROTOCOL, false);
        assertFalse(pool.retainedToProtocol());

        (uint256 aliceListing,) = _deposit(alice, 5 ether);
        (uint256 bobListing,) = _deposit(bob, 1 ether);
        _acquisitionTo(_weight(5 ether));
        uint256 retained = 1 ether - (1 ether * pool.settlementDiscountBps() / pool.BPS());
        uint256 ownerBefore = pool.accruedOwnerFees();
        uint256 alicePendingBefore = pool.pendingFees(aliceListing);

        vm.prank(purchaser);
        pool.acceptDepositorBid(bobListing);

        // Toggled off: the settlement has no owner cut at all, and the retained settlementDiscount is shared with
        // the active pool (alice, the sole remaining active listing, gets all of it).
        assertEq(pool.accruedOwnerFees(), ownerBefore, "no owner cut on a settlement when toggled off");
        assertApproxEqAbs(pool.pendingFees(aliceListing), alicePendingBefore + retained, 2, "retained -> depositor");
    }

    function test_SetRetainedToProtocol_OnlyOwner_AndEmits() public {
        vm.prank(alice);
        vm.expectRevert();
        pool.setBool(FWAConfigKeys.RETAINED_TO_PROTOCOL, false);

        vm.expectEmit(true, false, false, true, address(pool));
        emit FWA.ConfigSet(FWAConfigKeys.RETAINED_TO_PROTOCOL, 0);
        pool.setBool(FWAConfigKeys.RETAINED_TO_PROTOCOL, false);
        assertFalse(pool.retainedToProtocol());

        pool.setBool(FWAConfigKeys.RETAINED_TO_PROTOCOL, true);
        assertTrue(pool.retainedToProtocol());
    }

    /*//////////////////////////////////////////////////////////////
                              BATCH ACQUISITIONS
    //////////////////////////////////////////////////////////////*/

    function test_requestAcquisitions_createsNDistinctPendingAcquisitions() public {
        for (uint256 i = 0; i < 5; i++) _deposit(alice, 1 ether);
        (uint256 fee,,) = pool.quoteAcquisitionPrice();
        uint256 cost = _quoteBatch(3);

        vm.prank(purchaser);
        uint256[] memory ids = pool.acquireBatch{value: cost}(3, 0, 0);

        assertEq(ids.length, 3, "three request ids");
        for (uint256 i = 0; i < 3; i++) {
            (address r,, uint256 feeEsc,, FWA.AcquisitionStatus status) = pool.acquisitions(ids[i]);
            assertEq(r, purchaser, "purchaser recorded");
            assertEq(feeEsc, fee, "each escrows the acquisition fee");
            assertEq(uint8(status), uint8(FWA.AcquisitionStatus.Pending), "pending");
            if (i > 0) assertTrue(ids[i] != ids[i - 1], "distinct request ids");
        }
    }

    function test_requestAcquisitions_chargesExactlyAndRefundsOverpay() public {
        for (uint256 i = 0; i < 5; i++) _deposit(alice, 1 ether);
        uint256 cost = _quoteBatch(4);

        uint256 balBefore = purchaser.balance;
        vm.prank(purchaser);
        pool.acquireBatch{value: cost + 1 ether}(4, 0, 0); // overpay by 1 ETH
        assertEq(purchaser.balance, balBefore - cost, "charged exactly N*(fee+vrfFee); overpay refunded");
    }

    function test_requestAcquisitions_oneWeiShortReverts() public {
        for (uint256 i = 0; i < 3; i++) _deposit(alice, 1 ether);
        uint256 cost = _quoteBatch(3);
        vm.prank(purchaser);
        vm.expectRevert(FWA.InsufficientPayment.selector);
        pool.acquireBatch{value: cost - 1}(3, 0, 0);
    }

    function test_requestAcquisitions_revertsOnInvalidCount_andOwnerCanRaiseCap() public {
        _deposit(alice, 1 ether);

        vm.prank(purchaser);
        vm.expectRevert(FWA.InvalidAcquisitionCount.selector);
        pool.acquireBatch{value: 0}(0, 0, 0); // zero

        uint256 over = MAX_ACQUISITIONS_PER_TX + 1;
        uint256 overCost = _quoteBatch(over);

        vm.prank(purchaser);
        vm.expectRevert(FWA.InvalidAcquisitionCount.selector);
        pool.acquireBatch{value: overCost}(over, 0, 0); // above cap

        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_ACQUISITIONS_PER_TX, 0); // cap must be >= 1

        pool.setUint(FWAConfigKeys.MAX_ACQUISITIONS_PER_TX, over); // owner raises the cap
        vm.prank(purchaser);
        uint256[] memory ids = pool.acquireBatch{value: overCost}(over, 0, 0);
        assertEq(ids.length, over, "batch at the new cap allowed");
    }

    function test_requestAcquisitions_eachFulfillsIndependently_drainedPoolRefunds() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether); // pool holds 2 listings

        vm.prank(purchaser);
        uint256[] memory ids = pool.acquireBatch{value: _quoteBatch(3)}(3, 0, 0); // 3 acquisitions vs 2 listings

        wrapper.fulfill(address(pool), ids[0], 1); // acquisitions a listing
        wrapper.fulfill(address(pool), ids[1], 2); // acquisitions the other -> pool now empty
        wrapper.fulfill(address(pool), ids[2], 3); // empty pool -> this acquisition refunds, others unaffected

        assertEq(pool.activeListingCount(), 0, "both listings allocated");
        assertEq(uint8(_drawStatus(ids[0])), uint8(FWA.AcquisitionStatus.Fulfilled), "acquisition 0 settled");
        assertEq(uint8(_drawStatus(ids[1])), uint8(FWA.AcquisitionStatus.Fulfilled), "acquisition 1 settled");
        assertEq(uint8(_drawStatus(ids[2])), uint8(FWA.AcquisitionStatus.Refunded), "drained acquisition refunds independently");
    }

    /*//////////////////////////////////////////////////////////////
                18. STAGING QUEUE / ANTI-STEERING
    //////////////////////////////////////////////////////////////*/

    /// @dev Open a pending acquisition (never fulfilled here) so subsequent deposits stage. Returns the
    ///      requestId and the block it was requested at.
    function _openPending() internal returns (uint256 req, uint256 requestedAt) {
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        req = pool.acquire{value: total}(0, 0);
        requestedAt = block.number;
    }

    function test_Staging_MaturesExactlyAtDelay() public {
        _deposit(alice, 1 ether); // active base (pending == 0 -> instant)
        (, uint256 b) = _openPending();

        (uint256 staged,) = _deposit(bob, 1 ether);
        assertEq(uint8(_status(staged)), uint8(FWA.ListingStatus.Staged));

        // One block before maturity: activateListings is a no-op.
        vm.roll(b + pool.activationDelayBlocks() - 1);
        pool.activateListings(10);
        assertEq(uint8(_status(staged)), uint8(FWA.ListingStatus.Staged), "not matured at D-1");

        // Exactly at maturity: activates.
        vm.roll(b + pool.activationDelayBlocks());
        pool.activateListings(10);
        assertEq(uint8(_status(staged)), uint8(FWA.ListingStatus.Active), "matured at D");
        assertEq(pool.activeListingCount(), 2, "base + activated staged");
    }

    function test_LateCallback_HonoredExactlyAtHorizon() public {
        _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);
        (uint256 req, uint256 r) = _openPending();

        vm.roll(r + pool.maxCallbackDelayBlocks()); // exactly r + R
        wrapper.fulfill(address(pool), req, 0);
        assertEq(uint8(_drawStatus(req)), uint8(FWA.AcquisitionStatus.Fulfilled), "honored at exactly r+R");
    }

    function test_LateCallback_RefundedOneBlockPastHorizon() public {
        _deposit(alice, 5 ether);
        _deposit(bob, 1 ether);
        (uint256 req, uint256 r) = _openPending();

        uint256 balBefore = purchaser.balance;
        vm.roll(r + pool.maxCallbackDelayBlocks() + 1); // one past the horizon
        wrapper.fulfill(address(pool), req, 0);
        assertEq(uint8(_drawStatus(req)), uint8(FWA.AcquisitionStatus.Refunded), "late callback refunds");
        // VRF price defaults to 0 in the mock, so the escrowed fee == what the purchaser paid.
        assertEq(purchaser.balance, balBefore + pool.acquisitionFee(), "escrowed fee refunded on late callback");
    }

    /// @dev The core anti-steering property: a deposit made after the VRF word is public (r+3) is staged,
    ///      cannot be activated by a front-run `activateListings`, and is never selectable by any honored
    ///      callback — so selection is exactly the pre-word pool.
    function test_Attack_WordInformedDepositCannotSteer() public {
        (uint256 rich,) = _deposit(alice, 100 ether); // slot 1
        (uint256 cheap,) = _deposit(bob, 1 ether); // slot 2
        (uint256 req, uint256 r) = _openPending();

        // Attacker reads the word at r + requestConfirmations and front-runs the callback with a crafted
        // large deposit meant to reshape totalWeight. It STAGES instead of joining the pool.
        vm.roll(r + REQUEST_CONFIRMATIONS);
        (uint256 attack,) = _deposit(carol, 50 ether);
        assertEq(uint8(_status(attack)), uint8(FWA.ListingStatus.Staged), "word-informed deposit is staged");

        // Front-running the permissionless activator cannot activate an immature staged listing.
        pool.activateListings(10);
        assertEq(uint8(_status(attack)), uint8(FWA.ListingStatus.Staged), "still staged: immature (D=10 > R=8)");

        // The callback lands honored (within R). Selection sees only the two pre-word listings.
        vm.roll(r + pool.maxCallbackDelayBlocks());
        wrapper.fulfill(address(pool), req, 0);
        (,,, uint256 wonId,) = pool.acquisitions(req);
        assertTrue(wonId == rich || wonId == cheap, "selection only over the pre-word pool");
        assertEq(uint8(_status(attack)), uint8(FWA.ListingStatus.Staged), "attack listing never became selectable");
    }

    function test_ForceDrain_ActivatesMaturedBacklogBeforeSelection() public {
        _deposit(alice, 1 ether); // active base
        (uint256 req0, uint256 b) = _openPending(); // enables staging

        // Stage two blind listings, then let them mature (past req0's honor horizon — req0 will late-refund).
        (uint256 s1,) = _deposit(bob, 1 ether);
        (uint256 s2,) = _deposit(bob, 1 ether);
        vm.roll(b + pool.activationDelayBlocks());

        // A fresh acquisition's callback force-drains the matured backlog before selecting.
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 req1 = pool.acquire{value: total}(0, 0); // acquire-time drain may activate some
        wrapper.fulfill(address(pool), req1, 0); // callback drains the rest, then selects
        assertEq(uint8(_status(s1)), uint8(FWA.ListingStatus.Active), "backlog s1 activated");
        assertEq(uint8(_status(s2)), uint8(FWA.ListingStatus.Active), "backlog s2 activated");
        assertEq(uint8(_drawStatus(req1)), uint8(FWA.AcquisitionStatus.Fulfilled), "selected against swept pool");

        // req0 was overtaken by maturity: it refunds late rather than steering.
        wrapper.fulfill(address(pool), req0, 0);
        assertEq(uint8(_drawStatus(req0)), uint8(FWA.AcquisitionStatus.Refunded), "stale req0 late-refunds");
    }

    /// @dev The staging queue can NEVER exceed the per-callback drain bound, even when the owner sets a
    ///      large `maxStagedListings`. That is what makes an honored callback always fully sweep and
    ///      select (never the `AcquisitionRefundedBacklog` fork), which closes the word-informed
    ///      select-vs-refund steering re-roll — unconditionally, not just under the default config.
    function test_StagingCap_NeverExceedsDrainBound() public {
        // A large explicit cap has no effect: the effective cap is bounded by maxActivationsPerCallback (3).
        pool.setUint(FWAConfigKeys.MAX_STAGED_LISTINGS, 100);

        _deposit(alice, 1 ether); // active base
        (, uint256 b) = _openPending(); // enables staging
        _deposit(bob, 1 ether); // 1
        _deposit(bob, 1 ether); // 2
        _deposit(bob, 1 ether); // 3 (== the per-callback drain bound)

        // The 4th would let a matured backlog exceed one callback's drain -> rejected despite the cap of 100.
        uint256 t = nextTokenId++;
        nft.mint(bob, t);
        vm.startPrank(bob);
        nft.approve(address(pool), t);
        vm.expectRevert(FWA.StagingQueueFull.selector);
        pool.listNFT{value: 1 ether}(address(nft), t);
        vm.stopPrank();
        b; // silence unused
    }

    function test_CancelStaged_UnlinksMidQueue() public {
        _deposit(alice, 1 ether); // active base
        (, uint256 b) = _openPending();

        (uint256 s1,) = _deposit(bob, 1 ether);
        (uint256 s2, uint256 t2) = _deposit(bob, 2 ether);
        (uint256 s3,) = _deposit(bob, 3 ether);

        // Past the honored window (still before maturity, R < D) the exit gate clears and the cancel is
        // allowed; the entries remain staged.
        vm.roll(b + pool.maxCallbackDelayBlocks() + 1);
        uint256 bobBefore = bob.balance;
        vm.prank(bob);
        pool.cancelStagedListing(s2); // cancel the middle entry
        assertEq(uint8(_status(s2)), uint8(FWA.ListingStatus.Withdrawn));
        assertEq(nft.ownerOf(t2), bob, "cancelled NFT returned");
        assertEq(bob.balance, bobBefore + 2 ether, "cancelled backing returned");

        // The remaining two still activate in FIFO order; the unlinked middle leaves no tombstone.
        vm.roll(b + pool.activationDelayBlocks());
        pool.activateListings(10);
        assertEq(uint8(_status(s1)), uint8(FWA.ListingStatus.Active));
        assertEq(uint8(_status(s3)), uint8(FWA.ListingStatus.Active));
        assertEq(pool.activeListingCount(), 3, "base + s1 + s3 (s2 cancelled)");
    }

    function test_CancelStaged_RevertsForActiveAndNonDepositor() public {
        (uint256 pA,) = _deposit(alice, 1 ether); // active (pending 0)
        vm.prank(alice);
        vm.expectRevert(FWA.ListingNotStaged.selector);
        pool.cancelStagedListing(pA);

        (, uint256 b) = _openPending();
        (uint256 staged,) = _deposit(bob, 1 ether);
        // Past the honored window the exit gate clears, so the depositor check is reached.
        vm.roll(b + pool.maxCallbackDelayBlocks() + 1);
        vm.prank(carol); // not the depositor
        vm.expectRevert(FWA.NotDepositor.selector);
        pool.cancelStagedListing(staged);
    }

    /// @dev Regression for the cancelStagedListing steering lever (independent finding by USBVadik, #4):
    ///      a staged listing that matures inside a live request's honored window is force-drained INTO that
    ///      request's draw by the callback (`_drainStaging` before selection), so keeping vs cancelling it
    ///      right before the coordinator's fulfillment would flip `randomWords[0] % totalWeight` — i.e.
    ///      which listing wins — a word-informed choice (one staged entry suffices; the PR-#1 queue cap
    ///      does not prevent it). The cancel now respects the same exit gate as withdraw/re-price, so the
    ///      post-word toggle is removed; the honest cancel simply waits out the honored window.
    function test_Attack_CancelStagedSteeringGated() public {
        _deposit(alice, 1 ether); // active base
        (, uint256 b) = _openPending(); // live word -> deposits stage; lastSelectionBlock = b
        (uint256 staged,) = _deposit(bob, 1 ether); // staged while pending

        // Inside the honored window the cancel is gated (the steering lever).
        vm.roll(b + pool.maxCallbackDelayBlocks());
        vm.prank(bob);
        vm.expectRevert(FWA.WithdrawLocked.selector);
        pool.cancelStagedListing(staged);

        // Once every pending request is past its honorable horizon, the cancel is allowed again.
        vm.roll(b + pool.maxCallbackDelayBlocks() + 1);
        vm.prank(bob);
        pool.cancelStagedListing(staged);
        assertEq(uint8(_status(staged)), uint8(FWA.ListingStatus.Withdrawn), "cancel allowed once the window clears");
    }

    /*//////////////////////////////////////////////////////////////
                  STAGING QUEUE CAP (maxStagedListings valve)
    //////////////////////////////////////////////////////////////*/

    function test_MaxStagedListings_RevertsWhenFull() public {
        pool.setUint(FWAConfigKeys.MAX_STAGED_LISTINGS, 2);
        _deposit(alice, 1 ether); // active base
        _openPending(); // enables staging

        _deposit(bob, 1 ether); // staged 1/2
        _deposit(bob, 1 ether); // staged 2/2 (full)

        // The third would-be stage is rejected.
        uint256 tokenId = nextTokenId++;
        nft.mint(bob, tokenId);
        vm.startPrank(bob);
        nft.approve(address(pool), tokenId);
        vm.expectRevert(FWA.StagingQueueFull.selector);
        pool.listNFT{value: 1 ether}(address(nft), tokenId);
        vm.stopPrank();
    }

    function test_MaxStagedListings_ZeroMeansDrainBound() public {
        // `0` is NOT "unlimited" — it means "just the per-callback drain bound" (the safe default).
        // Setting it explicitly behaves like the default: staging caps at maxActivationsPerCallback (3).
        pool.setUint(FWAConfigKeys.MAX_STAGED_LISTINGS, 0);
        _deposit(alice, 1 ether);
        _openPending();
        for (uint256 i; i < 3; i++) {
            (uint256 s,) = _deposit(bob, 1 ether);
            assertEq(uint8(_status(s)), uint8(FWA.ListingStatus.Staged), "staged up to the drain bound");
        }
        uint256 t = nextTokenId++;
        nft.mint(bob, t);
        vm.startPrank(bob);
        nft.approve(address(pool), t);
        vm.expectRevert(FWA.StagingQueueFull.selector);
        pool.listNFT{value: 1 ether}(address(nft), t); // 4th exceeds the drain bound
        vm.stopPrank();
    }

    function test_MaxStagedListings_DefaultsToDrainBound() public {
        // Out of the box the effective cap equals maxActivationsPerCallback (3): three deposits stage, the
        // fourth is rejected — so the callback can always fully sweep the matured prefix (never a backlog-refund).
        _deposit(alice, 1 ether);
        _openPending();
        for (uint256 i; i < 3; i++) {
            (uint256 s,) = _deposit(bob, 1 ether);
            assertEq(uint8(_status(s)), uint8(FWA.ListingStatus.Staged), "staged up to the default cap");
        }
        uint256 t = nextTokenId++;
        nft.mint(bob, t);
        vm.startPrank(bob);
        nft.approve(address(pool), t);
        vm.expectRevert(FWA.StagingQueueFull.selector);
        pool.listNFT{value: 1 ether}(address(nft), t); // 4th exceeds the default cap
        vm.stopPrank();
    }

    function test_MaxStagedListings_CounterFreesOnCancelAndDrain() public {
        pool.setUint(FWAConfigKeys.MAX_STAGED_LISTINGS, 2);
        _deposit(alice, 1 ether); // active base
        (, uint256 b) = _openPending();

        (uint256 s1,) = _deposit(bob, 1 ether); // 1/2
        (uint256 s2,) = _deposit(bob, 1 ether); // 2/2 (full)
        s1;

        // Full: next stage reverts.
        uint256 t3 = nextTokenId++;
        nft.mint(bob, t3);
        vm.startPrank(bob);
        nft.approve(address(pool), t3);
        vm.expectRevert(FWA.StagingQueueFull.selector);
        pool.listNFT{value: 1 ether}(address(nft), t3);
        vm.stopPrank();

        // Cancelling a staged entry frees a slot -> a new stage now succeeds. (Past the honored window so
        // the exit gate on the cancel is clear; entries are still staged, R < D.)
        vm.roll(b + pool.maxCallbackDelayBlocks() + 1);
        vm.prank(bob);
        pool.cancelStagedListing(s2);
        (uint256 s3,) = _deposit(bob, 1 ether); // back to 2/2
        assertEq(uint8(_status(s3)), uint8(FWA.ListingStatus.Staged));

        // Draining (activation) also frees slots: mature + activate, then staging is open again.
        vm.roll(b + pool.activationDelayBlocks());
        pool.activateListings(10); // drains the matured queue -> stagedCount back to 0
        (uint256 s4,) = _deposit(bob, 1 ether);
        assertEq(uint8(_status(s4)), uint8(FWA.ListingStatus.Staged), "slot freed by drain");
    }

    function test_RelistNFT_RevertsWhenStagingFull_FallsBackToKeep() public {
        // Allocate a listing to the purchaser (single listing => purchaser wins it).
        (uint256 la, uint256 ta) = _deposit(alice, 1 ether);
        uint256 won = _acquisitionTo(0);
        assertEq(won, la, "purchaser won the sole listing");

        // Re-seed an active listing (pending is 0 now, so it activates) and fill the staging queue.
        _deposit(bob, 1 ether);
        pool.setUint(FWAConfigKeys.MAX_STAGED_LISTINGS, 1);
        _openPending();
        _deposit(carol, 1 ether); // staged 1/1 (full)

        // relistNFT routes through the staging branch and hits the cap.
        vm.prank(purchaser);
        vm.expectRevert(FWA.StagingQueueFull.selector);
        pool.relistNFT{value: 1 ether}(la);

        // The purchaser is never stuck: keepNFT still resolves the allocation.
        vm.prank(purchaser);
        pool.keepNFT(la);
        assertEq(nft.ownerOf(ta), purchaser, "keepNFT fallback delivers the NFT");
    }

    function test_ConfigDispatcher_MaxStagedListings() public {
        // Any value is accepted and emitted; a value above the drain bound is simply capped at use (it
        // only ever tightens the effective cap), so the setter itself imposes no additional bound.
        _expectConfigSet(FWAConfigKeys.MAX_STAGED_LISTINGS, 7);
        pool.setUint(FWAConfigKeys.MAX_STAGED_LISTINGS, 7);
    }

    /// @dev Regression: the anti-steering invariant "staging cap == callback drain bound" can never be
    ///      desynchronized by owner tuning, because maxActivationsPerCallback is immutable (no setUint
    ///      branch) and callbackGasLimit is floored. Without this, an owner could LOWER the drain bound
    ///      below a live backlog, or RAISE it past what callbackGasLimit covers, re-opening the
    ///      AcquisitionRefundedBacklog fork and the word-informed select-vs-refund steering re-roll.
    function test_MaxActivations_ImmutableAndGasFloored() public {
        // The knob has no setter: any value reverts InvalidConfig (falls through the dispatcher).
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_ACTIVATIONS_PER_CALLBACK, 1); // would strand a live backlog (lower)
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_ACTIVATIONS_PER_CALLBACK, 10); // would outrun callbackGasLimit (raise)

        // callbackGasLimit cannot be lowered below the floor (which would let the drain trip the gas
        // reserve and reach the backlog fork); raising it above the floor is allowed.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.CALLBACK_GAS_LIMIT, 900_000);
        pool.setUint(FWAConfigKeys.CALLBACK_GAS_LIMIT, 2_000_000);
        assertEq(pool.callbackGasLimit(), 2_000_000);
    }

    /// @dev With the fixed drain bound (3) an honored callback that must force-drain a FULL matured
    ///      backlog still fully sweeps and SELECTS — no attacker-controlled backlog-refund fork.
    function test_BacklogFork_NeverTakenAtDefaultBound() public {
        _deposit(alice, 1 ether); // active base
        (, uint256 b) = _openPending(); // enables staging
        _deposit(bob, 1 ether); // staged 1
        _deposit(bob, 1 ether); // staged 2
        _deposit(bob, 1 ether); // staged 3 (== drain bound; 4th would revert StagingQueueFull)

        vm.roll(b + pool.activationDelayBlocks());
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 req1 = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), req1, 0);
        assertEq(uint8(_drawStatus(req1)), uint8(FWA.AcquisitionStatus.Fulfilled), "full backlog -> selects, no refund");
    }

    /// @dev The VRF coordinator can only be swapped when no requests are in flight. Otherwise the old
    ///      coordinator's callbacks are orphaned AND — because Chainlink re-derives requestId from a
    ///      per-consumer nonce that resets on each coordinator — a reused subId/keyHash makes the new
    ///      coordinator's first requestIds collide with still-Pending old ones, overwriting them
    ///      (stranding the old purchaser's escrow and permanently inflating pendingAcquisitionCount).
    function test_CoordinatorSwap_BlockedWhilePending() public {
        _deposit(alice, 1 ether);
        (uint256 req, uint256 r) = _openPending(); // pendingAcquisitionCount == 1
        address coord2 = address(new MockVRFCoordinator());

        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setAddr(FWAConfigKeys.VRF_COORDINATOR, coord2);

        // Clear the in-flight request, then the swap is allowed.
        vm.roll(r + pool.selectionTimeoutBlocks());
        pool.cancelAcquisition(req);
        assertEq(pool.pendingAcquisitionCount(), 0);
        pool.setAddr(FWAConfigKeys.VRF_COORDINATOR, coord2);
    }

    /// @dev Regression for the word-informed "select-vs-refund" re-roll (the steering class that lost the
    ///      Punk, resurfacing through the backlog-refund fork). The attack: keep a matured staging backlog
    ///      larger than the per-callback drain bound so an honored callback refuses to select (backlog
    ///      refund, acquisition fee returned), then, after reading the public VRF word, front-run the
    ///      callback with `activateListings` only on FAVORABLE draws — a near-free re-roll biasing selection
    ///      onto a chosen victim. The fix removes the lever entirely: the default cap ==
    ///      maxActivationsPerCallback, so a backlog can never exceed one drain, and every honored callback
    ///      fully sweeps and SELECTS. Here an attacker tries to build the over-cap backlog and cannot; the
    ///      honored callback selects with zero pre-drain help, i.e. there is no refund fork to veto.
    function test_Attack_BacklogVetoRerollClosedByDefault() public {
        _deposit(alice, 1 ether); // active base (the victim listing stand-in)
        (, uint256 b) = _openPending(); // enables staging

        // Attacker fills the staging queue to the default cap (3) with pre-word filler listings...
        _deposit(carol, 1 ether);
        _deposit(carol, 1 ether);
        _deposit(carol, 1 ether);
        // ...and cannot push it past the cap to create the over-drain backlog the veto needs.
        uint256 t = nextTokenId++;
        nft.mint(carol, t);
        vm.startPrank(carol);
        nft.approve(address(pool), t);
        vm.expectRevert(FWA.StagingQueueFull.selector);
        pool.listNFT{value: 1 ether}(address(nft), t);
        vm.stopPrank();

        // Mature the (capped) backlog. Do NOT let acquire pre-drain it: open the target acquisition while
        // the fillers are still immature, so the honored callback itself must sweep all <=3 before
        // selecting — and it does, with no backlog-refund escape hatch.
        vm.roll(b + pool.activationDelayBlocks() - pool.maxCallbackDelayBlocks()); // fillers still immature
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 req = pool.acquire{value: total}(0, 0); // pre-drain clears none (immature)
        vm.roll(b + pool.activationDelayBlocks()); // == req's honor horizon; fillers mature now
        wrapper.fulfill(address(pool), req, 0);
        assertEq(
            uint8(_drawStatus(req)),
            uint8(FWA.AcquisitionStatus.Fulfilled),
            "honored callback always selects: no attacker-controlled backlog-refund to re-roll on"
        );
    }

    function test_PendingCount_ConservedAcrossPaths() public {
        _deposit(alice, 1 ether);
        _deposit(bob, 1 ether);
        assertEq(pool.pendingAcquisitionCount(), 0);

        // Fulfill path.
        (uint256 req, ) = _openPending();
        assertEq(pool.pendingAcquisitionCount(), 1, "++ on request");
        wrapper.fulfill(address(pool), req, 0);
        assertEq(pool.pendingAcquisitionCount(), 0, "-- on fulfill");

        // Cancel path.
        vm.roll(block.number + pool.maxCallbackDelayBlocks() + 1); // reopen the exit gate first
        _deposit(alice, 1 ether); // repopulate the pool (previous listing allocated)
        (uint256 req2, uint256 r2) = _openPending();
        assertEq(pool.pendingAcquisitionCount(), 1);
        vm.roll(r2 + pool.selectionTimeoutBlocks());
        pool.cancelAcquisition(req2);
        assertEq(pool.pendingAcquisitionCount(), 0, "-- on cancel");
    }

    function test_ActivateListings_PrefixOnly_FIFOAcrossBlocks() public {
        _deposit(alice, 1 ether); // active base
        (, uint256 b0) = _openPending();

        (uint256 s1,) = _deposit(bob, 1 ether); // staged at b0
        vm.roll(b0 + 5);
        (uint256 s2,) = _deposit(bob, 1 ether); // staged at b0+5

        // Advance so s1 is matured but s2 is not (b0+10 <= now < b0+15).
        vm.roll(b0 + pool.activationDelayBlocks());
        pool.activateListings(10);
        assertEq(uint8(_status(s1)), uint8(FWA.ListingStatus.Active), "older head matured -> activated");
        assertEq(uint8(_status(s2)), uint8(FWA.ListingStatus.Staged), "newer entry still maturing");

        // Once s2 matures it activates too.
        vm.roll(b0 + 5 + pool.activationDelayBlocks());
        pool.activateListings(10);
        assertEq(uint8(_status(s2)), uint8(FWA.ListingStatus.Active), "newer entry matured -> activated");
    }

    /*//////////////////////////////////////////////////////////////
                19. VRF SUBSCRIPTION SERVICE FEE
    //////////////////////////////////////////////////////////////*/

    function test_VrfServiceFee_ChargedToReserve_NonRefundable() public {
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 0.1 ether); // fixed VRF service fee (gas price is 0 in tests)
        _deposit(alice, 5 ether);

        uint256 fee = pool.acquisitionFee();
        uint256 vrf = pool.vrfServiceFee();
        assertEq(vrf, 0.1 ether, "flat service fee");

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        assertEq(total, fee + vrf, "quote = pool fee + service fee");

        // Auto-top-up is on by default (threshold 0.05e) and 0.1e >= 0.05e, so the reserve forwards to
        // the sub within acquire. Disable it here to observe the reserve directly.
        pool.setUint(FWAConfigKeys.VRF_AUTO_TOPUP_THRESHOLD, 0);

        uint256 poolBalBefore = address(pool).balance;
        vm.prank(purchaser);
        uint256 req = pool.acquire{value: total}(0, 0);
        assertEq(pool.vrfReserve(), vrf, "service fee escrowed in reserve");
        assertEq(address(pool).balance, poolBalBefore + total, "pool holds backing-fee + reserve");

        // The service fee is not returned even when the callback refunds (empty pool here: withdraw the
        // only listing first so selection refunds).
        // (Reserve is unaffected by callback outcome — it already left the acquisition escrow.)
        wrapper.fulfill(address(pool), req, 0);
        assertEq(pool.vrfReserve(), vrf, "service fee stays in reserve regardless of callback outcome");
    }

    function test_TopUpSubscription_ForwardsReserveToSub() public {
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 0.1 ether);
        pool.setUint(FWAConfigKeys.VRF_AUTO_TOPUP_THRESHOLD, 0); // manual top-up only
        _deposit(alice, 5 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0);
        assertEq(pool.vrfReserve(), 0.1 ether, "reserve accrued");

        uint256 subBefore = wrapper.subNative(SUB_ID);
        uint256 forwarded = pool.topUpSubscription();
        assertEq(forwarded, 0.1 ether, "reserve forwarded");
        assertEq(pool.vrfReserve(), 0, "reserve drained");
        assertEq(wrapper.subNative(SUB_ID), subBefore + 0.1 ether, "sub native funded");
        assertEq(uint256(pool.subscriptionNativeBalance()), subBefore + 0.1 ether, "balance view matches");
    }

    function test_AutoTopUp_FundsSubInsideAcquire() public {
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 0.1 ether); // >= default threshold 0.05e -> auto-forwards
        _deposit(alice, 5 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0);
        assertEq(pool.vrfReserve(), 0, "auto-forwarded, reserve empty");
        assertEq(wrapper.subNative(SUB_ID), 0.1 ether, "sub auto-funded inside acquire");
    }

    function test_TopUpSubscription_RevertsWhenEmpty() public {
        vm.expectRevert(FWA.NoVrfReserve.selector);
        pool.topUpSubscription();
    }

    function test_Acquire_FailsClosedWhenSubUnderfunded() public {
        // Model the coordinator rejecting a request when the sub can't cover it.
        wrapper.setMinBalanceForRequest(1 ether);
        _deposit(alice, 5 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(purchaser, total);
        vm.prank(purchaser);
        vm.expectRevert(); // coordinator: insufficient balance
        pool.acquire{value: total}(0, 0);

        // Fund the sub past the floor -> requests succeed again.
        wrapper.fundSubscriptionWithNative{value: 1 ether}(SUB_ID);
        vm.prank(purchaser);
        pool.acquire{value: total}(0, 0);
    }

    function test_RawFulfill_OnlyCoordinator() public {
        _deposit(alice, 5 ether);
        (uint256 req,) = _openPending();
        uint256[] memory words = new uint256[](1);
        words[0] = 0;
        vm.prank(alice); // not the coordinator
        vm.expectRevert(FWA.OnlyCoordinator.selector);
        pool.rawFulfillRandomWords(req, words);
    }

    function test_VrfServiceFee_ScalesWithGasPrice() public {
        pool.setUint(FWAConfigKeys.VRF_SERVICE_GAS_ESTIMATE, 700_000);
        pool.setUint(FWAConfigKeys.VRF_SERVICE_MARGIN_BPS, 3_000); // +30%
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 0);

        vm.txGasPrice(2 gwei);
        // 700_000 * 2 gwei * 1.3 = 1_820_000 gwei = 0.00182 ether
        assertEq(pool.vrfServiceFee(), 700_000 * 2 gwei * 13_000 / 10_000, "gas-scaled service fee");
    }

    /*//////////////////////////////////////////////////////////////
                     CONFIG DISPATCHER VALIDATION
    //////////////////////////////////////////////////////////////*/

    function _expectConfigSet(uint256 key, uint256 value) internal {
        vm.expectEmit(true, false, false, true, address(pool));
        emit FWA.ConfigSet(key, value);
    }

    /// @dev Every setUint key accepts a valid value and emits ConfigSet. Getters that survived the
    ///      bytecode-size demotion are also read back; for demoted knobs the event is the oracle.
    function test_ConfigDispatcher_UintKeys_SetAndEmit() public {
        _expectConfigSet(FWAConfigKeys.CALLBACK_GAS_LIMIT, 1_500_000); // must stay >= MIN_CALLBACK_GAS_LIMIT
        pool.setUint(FWAConfigKeys.CALLBACK_GAS_LIMIT, 1_500_000);
        assertEq(pool.callbackGasLimit(), 1_500_000);

        _expectConfigSet(FWAConfigKeys.VRF_SUB_ID, 42);
        pool.setUint(FWAConfigKeys.VRF_SUB_ID, 42);

        _expectConfigSet(FWAConfigKeys.VRF_SERVICE_GAS_ESTIMATE, 500_000);
        pool.setUint(FWAConfigKeys.VRF_SERVICE_GAS_ESTIMATE, 500_000);

        _expectConfigSet(FWAConfigKeys.VRF_SERVICE_MARGIN_BPS, 12_000); // deliberately uncapped
        pool.setUint(FWAConfigKeys.VRF_SERVICE_MARGIN_BPS, 12_000);

        _expectConfigSet(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 1 gwei);
        pool.setUint(FWAConfigKeys.VRF_SERVICE_FLAT_WEI, 1 gwei);

        _expectConfigSet(FWAConfigKeys.VRF_AUTO_TOPUP_THRESHOLD, 0);
        pool.setUint(FWAConfigKeys.VRF_AUTO_TOPUP_THRESHOLD, 0);

        // Window tuple defaults: C=3, D=10, R=8, T=30.
        _expectConfigSet(FWAConfigKeys.REQUEST_CONFIRMATIONS, 4);
        pool.setUint(FWAConfigKeys.REQUEST_CONFIRMATIONS, 4);

        _expectConfigSet(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, 12);
        pool.setUint(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, 12);
        assertEq(pool.activationDelayBlocks(), 12);

        _expectConfigSet(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, 9);
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, 9);
        assertEq(pool.maxCallbackDelayBlocks(), 9);

        // MAX_ACTIVATIONS_PER_CALLBACK is intentionally NOT settable (immutable anti-steering knob) — see
        // test_MaxActivations_ImmutableAndGasFloored.

        _expectConfigSet(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, 50);
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, 50);
        assertEq(pool.selectionTimeoutBlocks(), 50);

        _expectConfigSet(FWAConfigKeys.MAX_ACQUISITIONS_PER_TX, 10);
        pool.setUint(FWAConfigKeys.MAX_ACQUISITIONS_PER_TX, 10);

        _expectConfigSet(FWAConfigKeys.SURCHARGE_BPS, 12_000); // deliberately uncapped
        pool.setUint(FWAConfigKeys.SURCHARGE_BPS, 12_000);

        _expectConfigSet(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, 250);
        pool.setUint(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, 250);
        assertEq(pool.selectionSlippageBps(), 250);

        _expectConfigSet(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 2_000);
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 2_000);
        assertEq(pool.topListingShareBps(), 2_000);

        _expectConfigSet(FWAConfigKeys.TOP_THRESHOLD_BPS, 0);
        pool.setUint(FWAConfigKeys.TOP_THRESHOLD_BPS, 0);
        assertEq(pool.topThresholdBps(), 0);

        _expectConfigSet(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, 6_000);
        pool.setUint(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, 6_000);
        assertEq(pool.settlementDiscountBps(), 6_000);

        _expectConfigSet(FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS, 300);
        pool.setUint(FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS, 300);
        assertEq(pool.ownerAcquisitionFeeBps(), 300);

        _expectConfigSet(FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS, 200);
        pool.setUint(FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS, 200);
        assertEq(pool.ownerSettlementFeeBps(), 200);

        _expectConfigSet(FWAConfigKeys.SETTLEMENT_WINDOW, 12 hours);
        pool.setUint(FWAConfigKeys.SETTLEMENT_WINDOW, 12 hours);
        assertEq(pool.settlementWindow(), 12 hours);

        _expectConfigSet(FWAConfigKeys.FINALIZE_WINDOW, 3 days);
        pool.setUint(FWAConfigKeys.FINALIZE_WINDOW, 3 days);
        assertEq(pool.finalizeWindow(), 3 days);

        _expectConfigSet(FWAConfigKeys.MIN_BACKING, 0.5 ether);
        pool.setUint(FWAConfigKeys.MIN_BACKING, 0.5 ether);

        _expectConfigSet(FWAConfigKeys.PROTOCOL_FEE_TO_TOKEN_BPS, 5_000);
        pool.setUint(FWAConfigKeys.PROTOCOL_FEE_TO_TOKEN_BPS, 5_000);

        _expectConfigSet(FWAConfigKeys.VRF_KEY_HASH, uint256(keccak256("lane")));
        pool.setUint(FWAConfigKeys.VRF_KEY_HASH, uint256(keccak256("lane")));
    }

    /// @dev Every revert condition the pre-consolidation setters enforced still reverts InvalidConfig.
    function test_ConfigDispatcher_UintKeys_ValidationPreserved() public {
        // Narrow-type range checks.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.CALLBACK_GAS_LIMIT, uint256(type(uint32).max) + 1);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.REQUEST_CONFIRMATIONS, uint256(type(uint16).max) + 1);

        // Zero floors.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.VRF_SERVICE_GAS_ESTIMATE, 0);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_ACTIVATIONS_PER_CALLBACK, 0);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_ACQUISITIONS_PER_TX, 0);

        // Window-tuple cross-invariants (defaults C=3, D=10, R=8, T=30).
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.REQUEST_CONFIRMATIONS, 2); // < MIN_REQUEST_CONFIRMATIONS
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.REQUEST_CONFIRMATIONS, 9); // C > R
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, 0); // staging must delay
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.ACTIVATION_DELAY_BLOCKS, 5); // R >= C + D
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, 2); // R < C
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, 13); // R >= C + D
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.MAX_CALLBACK_DELAY_BLOCKS, 31); // T <= R
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, 8); // T <= R
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SELECTION_TIMEOUT_BLOCKS, MAX_WINDOW_BLOCKS + 1);

        // BPS caps.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SELECTION_SLIPPAGE_BPS, 10_001);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 10_001);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.TOP_THRESHOLD_BPS, 10_001);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.OWNER_ACQUISITION_FEE_BPS, 10_001);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.PROTOCOL_FEE_TO_TOKEN_BPS, 10_001);

        // Settlement interdependencies (defaults discount=8_500, ownerSettlementFee=100).
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, MIN_SETTLEMENT_DISCOUNT_BPS - 1);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, 10_001);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS, 8_501); // > discount
        pool.setUint(FWAConfigKeys.OWNER_SETTLEMENT_FEE_BPS, 6_000);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SETTLEMENT_DISCOUNT_BPS, 5_500); // < ownerSettlementFee

        // Window interdependencies (defaults settlement=24h, finalize=7d).
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.SETTLEMENT_WINDOW, 8 days); // > finalizeWindow
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.FINALIZE_WINDOW, 12 hours); // < settlementWindow
    }

    function test_ConfigDispatcher_BoolAndAddrKeys() public {
        _expectConfigSet(FWAConfigKeys.RETAINED_TO_PROTOCOL, 0);
        pool.setBool(FWAConfigKeys.RETAINED_TO_PROTOCOL, false);
        assertFalse(pool.retainedToProtocol());

        _expectConfigSet(FWAConfigKeys.WITHDRAW_ONLY, 1);
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        pool.setBool(FWAConfigKeys.WITHDRAW_ONLY, false);

        _expectConfigSet(FWAConfigKeys.WHITELIST_ENABLED, 1);
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);

        _expectConfigSet(FWAConfigKeys.ACCEPT_BID_AS_TOKENS_ENABLED, 0);
        pool.setBool(FWAConfigKeys.ACCEPT_BID_AS_TOKENS_ENABLED, false);

        _expectConfigSet(FWAConfigKeys.ACQUISITIONS_ENABLED, 0);
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, false);

        _expectConfigSet(FWAConfigKeys.VRF_COORDINATOR, uint256(uint160(address(wrapper))));
        pool.setAddr(FWAConfigKeys.VRF_COORDINATOR, address(wrapper));
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setAddr(FWAConfigKeys.VRF_COORDINATOR, address(0));

        _expectConfigSet(FWAConfigKeys.PAYOUT_ADDRESS, uint256(uint160(carol)));
        pool.setAddr(FWAConfigKeys.PAYOUT_ADDRESS, carol);
        assertEq(pool.payoutAddress(), carol);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setAddr(FWAConfigKeys.PAYOUT_ADDRESS, address(0));
    }

    /// @dev The first ACQUISITIONS_ENABLED=true starts the 15-day emission clock exactly once
    ///      (the side effect the dedicated setter used to carry).
    function test_ConfigDispatcher_AcquisitionsEnabled_StartsEmissionOnce() public {
        FWA fresh = new FWA(address(wrapper), 1, bytes32(0));
        assertEq(fresh.emissionStart(), 0, "clock unset on deploy");

        vm.expectEmit(false, false, false, true, address(fresh));
        emit FWA.EmissionStarted(block.timestamp);
        fresh.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true);
        uint256 started = fresh.emissionStart();
        assertEq(started, block.timestamp, "clock started on first open");

        vm.warp(block.timestamp + 1 days);
        fresh.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, false);
        fresh.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true);
        assertEq(fresh.emissionStart(), started, "re-opening never restarts the clock");
    }

    function test_ConfigDispatcher_UnknownKeysAndNonOwnerRevert() public {
        // Unknown keys revert in all three dispatchers.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(99, 1);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setBool(99, true);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setAddr(99, carol);

        // Keys are dispatcher-scoped: a bool key is unknown to setUint and vice versa.
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setUint(FWAConfigKeys.WHITELIST_ENABLED, 1);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setBool(FWAConfigKeys.SURCHARGE_BPS, true);
        vm.expectRevert(FWA.InvalidConfig.selector);
        pool.setAddr(FWAConfigKeys.VRF_SUB_ID, carol);

        // onlyOwner gates all three.
        vm.startPrank(alice);
        vm.expectRevert(); // solady Ownable: Unauthorized
        pool.setUint(FWAConfigKeys.SURCHARGE_BPS, 1);
        vm.expectRevert();
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, true);
        vm.expectRevert();
        pool.setAddr(FWAConfigKeys.PAYOUT_ADDRESS, alice);
        vm.stopPrank();
    }
}
