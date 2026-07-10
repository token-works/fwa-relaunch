// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IAllowanceTransfer} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IAllowanceTransfer.sol";

import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {FWAToken, POOL_TICK_SPACING} from "../src/FWAToken.sol";
import {FWATokenHook} from "../src/FWATokenHook.sol";
import {TokenPosmHelper} from "./support/TokenPosmHelper.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";
import {MockVRFCoordinator} from "./FWA.t.sol";

/// @dev Integration tests for the three FWAToken mechanisms wired into FWA against a real v4 pool.
contract FWATokenFlowTest is Deployers, TokenPosmHelper {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 constant SUPPLY = 1_000_000_000 ether;
    uint256 constant LP_SUPPLY = 500_000_000 ether; // held by FWAToken and seeded single-sided in launch()
    uint256 constant DEPOSITOR_BUCKET = 150_000_000 ether;
    uint256 constant PURCHASER_BUCKET = 150_000_000 ether;

    FWA pool;
    MockVRFCoordinator wrapper;
    MockERC721 nft;
    FWAToken token;
    FWATokenHook hook;

    address feeWallet = makeAddr("feeWallet");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address purchaserA = makeAddr("purchaserA");
    address purchaserB = makeAddr("purchaserB");

    uint256 nextTokenId = 1;

    /// @dev Mirrors the removed FWA.quoteAcquisitionPriceBatch (dropped for bytecode size):
    /// count * (acquisitionFee + vrfServiceFee).
    function _quoteBatch(uint256 count) internal view returns (uint256) {
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        return count * total;
    }

    function setUp() public {
        // --- v4 pool + FWAToken token + hook ---
        deployFreshManagerAndRouters();
        _deployPosm(IPoolManager(address(manager)));
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        bytes memory ctorArgs = abi.encode(manager, address(this));
        (address hookAddr, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, flags, type(FWATokenHook).creationCode, ctorArgs);
        vm.prank(CREATE2_DEPLOYER);
        hook = new FWATokenHook{salt: salt}(IPoolManager(address(manager)), address(this));
        require(address(hook) == hookAddr, "hook addr");

        // LP_SUPPLY is held by the token and seeded single-sided in launch(); the rest mints to us.
        token = new FWAToken(
            "FWA",
            "FWA",
            SUPPLY,
            LP_SUPPLY,
            address(hook),
            IPoolManager(address(manager)),
            posm,
            IAllowanceTransfer(PERMIT2_ADDR)
        );
        hook.setToken(address(token));
        hook.setFeeAddress(feeWallet);

        key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token)),
            fee: 0,
            tickSpacing: POOL_TICK_SPACING,
            hooks: IHooks(address(hook))
        });
        vm.deal(address(this), 1_000 ether);
        // The live v4 PoolManager is a singleton holding ETH for ALL ETH pools; `take(nativeETH)`
        // pulls from that shared balance. This isolated test manager would hold 0 ETH, so fund it to
        // mirror production — this backs the hook's afterSwap fee-take on FWA's purchaser-buys (the
        // buyer's ETH only settles after afterSwap).
        vm.deal(address(manager), 100 ether);
        // Initialize + seed the single-sided FWAToken launch liquidity (range minUsableTick..0). FWA's
        // purchaser-buys/buyback pull FWAToken out of this range with ETH.
        token.launch{value: 2}(SQRT_PRICE_1_1, TickMath.minUsableTick(POOL_TICK_SPACING), int24(0));

        // --- FWA + VRF, wired to FWAToken ---
        wrapper = new MockVRFCoordinator();
        pool = new FWA(address(wrapper), 1, bytes32(0));
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);
        pool.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 0); // isolate the FWAToken mechanics from the top topListingShare

        pool.setToken(address(token), address(manager), address(hook));
        token.setDistributor(address(pool), true);
        hook.setPool(address(pool), true); // FWA may buy while external buys are gated (the default)
        token.setPool(address(pool)); // buyback routes depositor + purchaser slices here
        token.transfer(address(pool), DEPOSITOR_BUCKET + PURCHASER_BUCKET); // fund the emission bucket
        pool.setEmission(DEPOSITOR_BUCKET, PURCHASER_BUCKET); // must precede emission start
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true); // starts the 15-day emission clock

        nft = new MockERC721();
    }

    /* ------------------------------------------------------------- helpers */

    function _deposit(address who, uint256 value) internal returns (uint256 listingId) {
        uint256 tokenId = nextTokenId++;
        nft.mint(who, tokenId);
        vm.deal(who, who.balance + value);
        vm.startPrank(who);
        nft.approve(address(pool), tokenId);
        listingId = pool.listNFT{value: value}(address(nft), tokenId);
        vm.stopPrank();
    }

    function _acquisition(address who, uint256 randomWord) internal returns (uint256 reqId) {
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(who, who.balance + total);
        vm.prank(who);
        reqId = pool.acquire{value: total}(0, 0);
        wrapper.fulfill(address(pool), reqId, randomWord);
    }

    /// @dev Measures the true VRF fulfillment-callback gas with FWAToken fully wired (the deploy config),
    ///      so `callbackGasLimit` can be set above it. The bare-FWA FWAGas benchmark omits the
    ///      FWAToken emission accrual that the live callback runs, so it under-reports. Acquisitions the top to
    ///      hit the heaviest path (FWAToken accrual + fee distribution + grand-listing settle).
    function test_FulfillCallbackGas_WithTokenWired() public {
        _deposit(alice, 1 ether); // auto-top
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(purchaserA, purchaserA.balance + total);
        vm.prank(purchaserA);
        uint256 reqId = pool.acquire{value: total}(0, 0);

        uint256[] memory words = new uint256[](1);
        words[0] = 0; // acquisitions a listing (incl. the top) -> heaviest fulfill path

        vm.prank(address(wrapper));
        uint256 g = gasleft();
        pool.rawFulfillRandomWords(reqId, words);
        uint256 used = g - gasleft();
        emit log_named_uint("fulfill callback gas (FWAToken wired)", used);

        assertLt(used, pool.callbackGasLimit(), "callbackGasLimit must cover the FWAToken-wired fulfill cost");
    }

    /// @dev Worst-case honored callback: it force-drains a full `maxActivationsPerCallback` of matured
    ///      staged listings (each a segment-tree insert + FWAToken accrual) BEFORE selection. Asserts the
    ///      raised `callbackGasLimit` still covers drain + selection + settlement with headroom.
    function test_FulfillCallbackGas_WithMaxStagingDrain() public {
        _deposit(alice, 1 ether); // active base so selection has a target
        uint256 cap = 3; // == FWA.maxActivationsPerCallback == default maxStagedListings (getters dropped for bytecode size)

        // Open a pending acquisition so the following deposits stage.
        (,, uint256 total0) = pool.quoteAcquisitionPrice();
        vm.deal(purchaserA, purchaserA.balance + total0);
        vm.prank(purchaserA);
        pool.acquire{value: total0}(0, 0);

        // Stage a FULL queue (cap) of pre-word listings. Under the fix the staging cap bounds the queue at
        // `cap`, so this is the DEEPEST backlog possible — and the point is that the callback can still
        // fully sweep it. They mature `activationDelayBlocks` after this block.
        for (uint256 i = 0; i < cap; i++) {
            _deposit(bob, 1 ether + i); // distinct backings
        }

        // Advance to one block BEFORE the backlog matures, then open the TARGET acquisition: the staged
        // entries are still immature, so acquire's pre-drain clears none and the FULL cap is left for the
        // callback. (`activationDelayBlocks` > `maxCallbackDelayBlocks` — the window invariant — so an
        // acquisition opened here still honors a callback that lands one block later, at maturity.) Roll
        // relative to block.number (never a stored snapshot, which the via-IR build re-reads as current).
        vm.roll(block.number + pool.activationDelayBlocks() - 1);
        (,, uint256 total1) = pool.quoteAcquisitionPrice();
        uint256 sent = total1 + 5 ether; // buffer; excess refunded
        vm.deal(purchaserA, purchaserA.balance + sent);
        vm.prank(purchaserA);
        uint256 reqId = pool.acquire{value: sent}(0, 0); // pre-drain clears 0 (backlog still immature)

        // One block later the backlog matures and the callback lands honored (well within
        // maxCallbackDelayBlocks of the request): it force-drains the full `cap` before selecting — the
        // worst honored callback the raised callbackGasLimit must cover.
        vm.roll(block.number + 1);

        uint256[] memory words = new uint256[](1);
        words[0] = 0;

        vm.prank(address(wrapper));
        uint256 g = gasleft();
        pool.rawFulfillRandomWords(reqId, words);
        uint256 used = g - gasleft();
        emit log_named_uint("fulfill callback gas (max staging drain)", used);

        // Must fit with >= 30% headroom under the configured limit.
        assertLt(used, pool.callbackGasLimit() * 70 / 100, "callbackGasLimit must cover max-drain callback + 30% headroom");
        (,,,, FWA.AcquisitionStatus s) = pool.acquisitions(reqId);
        assertEq(uint8(s), uint8(FWA.AcquisitionStatus.Fulfilled), "callback selected after full drain");
    }

    /* ------------------------------------------- batch acquisitions x dynamic surcharge */

    function test_requestAcquisitions_onlyFirstAcquisitionGetsColdGapSurcharge() public {
        // Dynamic split (forcedTokenShareBps == -1) + a cold pool: acquisition 1 of a batch carves the
        // full cold-gap surcharge slice; acquisitions 2..N are "hot" (gap 0) and carve nothing, so batching
        // can't farm the cold-gap FWAToken bonus.
        for (uint256 i = 0; i < 4; i++) {
            _deposit(alice, 1 ether);
        }
        vm.warp(block.timestamp + 2 hours); // well past coldGap -> first acquisition is fully cold

        uint256 cost = _quoteBatch(3);
        vm.deal(purchaserA, cost);
        vm.prank(purchaserA);
        uint256[] memory ids = pool.acquireBatch{value: cost}(3, 0, 0);

        assertGt(pool.acquisitionTokenSlice(ids[0]), 0, "first acquisition carves the cold-gap surcharge");
        assertEq(pool.acquisitionTokenSlice(ids[1]), 0, "second acquisition is hot");
        assertEq(pool.acquisitionTokenSlice(ids[2]), 0, "third acquisition is hot");
    }

    /* ------------------------------------------- Mechanism 1: dynamic surcharge */

    function test_M1_coldAcquisition_routesFullSurchargeToPurchaser_thenBuysToken() public {
        // 3 equal-value listings => EV = 1 ether, acquisitionFee = 1.1 ether, surcharge = 0.1 ether.
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);

        // First ever acquisition: gap is treated as fully cold => 100% of the surcharge to the purchaser.
        _acquisition(purchaserA, 12345);
        assertEq(pool.tokenBuyAllowance(purchaserA), 0.1 ether, "cold surcharge not fully earmarked");

        // Pull the incentive: ETH is swapped to FWAToken and delivered to the purchaser.
        vm.prank(purchaserA);
        pool.claimAccruedTokens(0);
        assertEq(pool.tokenBuyAllowance(purchaserA), 0, "allowance not cleared");
        assertGt(token.balanceOf(purchaserA), 0, "purchaser got no FWA");
    }

    function test_M1_claimAccruedTokens_selfOnly() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        _acquisition(purchaserA, 1); // cold first acquisition -> purchaserA accrues an allowance
        assertGt(pool.tokenBuyAllowance(purchaserA), 0);

        // A third party can only claim THEIR OWN (empty) allowance — they can't touch purchaserA's, so
        // there's no way to force a bad-price swap of someone else's incentive.
        vm.prank(bob);
        vm.expectRevert(FWA.NoTokenReward.selector);
        pool.claimAccruedTokens(0);
        assertGt(pool.tokenBuyAllowance(purchaserA), 0, "third party must not touch purchaserA's allowance");

        // The purchaser claims their own.
        vm.prank(purchaserA);
        pool.claimAccruedTokens(0);
        assertGt(token.balanceOf(purchaserA), 0);
    }

    function test_M1_hotAcquisition_routesNothingToPurchaser() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);

        _acquisition(purchaserA, 1); // cold: sets lastAcquisitionTs to now
        // Second acquisition in the SAME block.timestamp => gap 0 <= hotGap => 0% to FWAToken.
        _acquisition(purchaserB, 2);
        assertEq(pool.tokenBuyAllowance(purchaserB), 0, "hot acquisition should route nothing to FWA");
    }

    function test_M1_forcedFullDepositors_routesNothingToToken() public {
        pool.setForcedTokenShareBps(0); // pin: all surcharge to depositors, regardless of activity
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);

        // A first acquisition would normally be fully cold (100% to FWAToken); the override forces 0%.
        _acquisition(purchaserA, 1);
        assertEq(pool.tokenBuyAllowance(purchaserA), 0, "forced 0% still earmarked FWA");
    }

    function test_M1_forcedFullToken_routesWholeSurcharge_evenWhenHot() public {
        pool.setForcedTokenShareBps(10_000); // pin: all surcharge buys FWAToken, regardless of activity
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);

        _acquisition(purchaserA, 1); // sets lastAcquisitionTs
        // Second acquisition in the SAME block would be fully "hot" (0%) under the dynamic curve; forced
        // override gives it the full surcharge anyway. EV = 1 ether, surcharge = 0.1 ether.
        _acquisition(purchaserB, 2);
        assertEq(pool.tokenBuyAllowance(purchaserB), 0.1 ether, "forced 100% did not route the full surcharge");
    }

    function test_M1_refundedAcquisition_accruesNothing() public {
        _deposit(alice, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(purchaserA, total);
        vm.prank(purchaserA);
        uint256 reqId = pool.acquire{value: total}(0, 0); // requested, never fulfilled

        // Cancel after the timeout: the purchaser is refunded and earns NO FWAToken allowance.
        vm.roll(block.number + pool.selectionTimeoutBlocks());
        pool.cancelAcquisition(reqId);
        assertEq(pool.tokenBuyAllowance(purchaserA), 0, "refunded acquisition must not earn FWA");
    }

    /* ---------------------------------- Protocol-fee -> FWAToken buy pressure */

    /// @dev Generate protocol fees: an acquisition (owner acquisition cut) + an ETH settlement (retained settlementDiscount).
    ///      Returns the surviving (non-allocated) listing, which is the sole active listing afterward.
    function _accrueOwnerFees() internal returns (uint256 leftover) {
        uint256 p1 = _deposit(alice, 1 ether);
        uint256 p2 = _deposit(alice, 1 ether);
        uint256 reqId = _acquisition(purchaserA, 0); // randomWord 0 -> acquisitions a listing; purchaserA becomes purchaser
        (,,, uint256 wonId,) = pool.acquisitions(reqId);
        vm.prank(purchaserA);
        pool.acceptDepositorBid(wonId); // retained settlementDiscount -> accruedOwnerFees
        leftover = wonId == p1 ? p2 : p1;
    }

    function test_protocolFees_payoutSplits_andBurnsViaBuyback() public {
        pool.setForcedTokenShareBps(0); // isolate: no surcharge diversion muddying accruedOwnerFees
        _accrueOwnerFees();
        uint256 accrued = pool.accruedOwnerFees();
        assertGt(accrued, 0, "no protocol fees accrued");

        pool.setUint(FWAConfigKeys.PROTOCOL_FEE_TO_TOKEN_BPS, 6_000); // 60% -> FWAToken reserve, 40% -> owner
        uint256 ownerPaid = pool.payoutFees();
        assertApproxEqAbs(ownerPaid, accrued * 4_000 / 10_000, 1, "owner remainder wrong");
        assertApproxEqAbs(address(token).balance, accrued * 6_000 / 10_000, 1, "token reserve not funded");

        // Pin routing to all-burn so the whole bought amount reduces supply.
        token.setRouteSplit(0, 0, 10_000);
        uint256 supplyBefore = token.totalSupply();
        vm.roll(block.number + 1);
        uint256 out = token.buyback();
        assertGt(out, 0, "buyback bought nothing");
        assertEq(token.totalSupply(), supplyBefore - out, "buyback did not burn");
    }

    function test_buyback_routesToDepositorsPurchasersBurn() public {
        pool.setForcedTokenShareBps(0);
        uint256 keepId = _accrueOwnerFees(); // the surviving listing is the sole active √value share
        assertGt(pool.accruedOwnerFees(), 0);

        pool.setUint(FWAConfigKeys.PROTOCOL_FEE_TO_TOKEN_BPS, 10_000); // all of it -> FWAToken reserve
        pool.payoutFees();

        uint256 supplyBefore = token.totalSupply();
        uint256 pendingBefore = pool.pendingDepositorTokens(keepId);
        uint256 acquisitionPotBefore = pool.purchaserEpochPot(0); // acquisitions from _accrueOwnerFees landed in epoch 0
        vm.roll(block.number + 1);
        uint256 out = token.buyback(); // default 40% depositors / 40% purchasers / 20% burn

        // Depositor slice -> √value accumulator (sole active listing gets it).
        assertGt(pool.pendingDepositorTokens(keepId) - pendingBefore, 0, "depositor not credited");
        // Purchaser slice -> current day's pot.
        assertApproxEqAbs(
            pool.purchaserEpochPot(0) - acquisitionPotBefore, out * 4_000 / 10_000, 1, "purchaser pot not funded"
        );
        // Only the burn slice (~20%) reduces supply; the other 80% sits on FWA for players.
        assertApproxEqAbs(supplyBefore - token.totalSupply(), out * 2_000 / 10_000, 1, "burn slice wrong");
    }

    function test_setRouteSplit_revertsOnBadSum() public {
        vm.expectRevert(FWAToken.InvalidSplit.selector);
        token.setRouteSplit(4_000, 4_000, 1_000); // sums to 9000

        token.setRouteSplit(5_000, 3_000, 2_000); // valid
        assertEq(token.routeDepositorBps(), 5_000);
        assertEq(token.routePurchaserBps(), 3_000);
        assertEq(token.routeBurnBps(), 2_000);
    }

    function test_buyback_emptyDepositorSide_burnsDepositorSlice() public {
        // No active listings => the depositor slice has nowhere to go and is burned instead.
        token.setRouteSplit(10_000, 0, 0); // route everything to depositors
        assertEq(pool.activeListingCount(), 0, "pool must be empty");
        vm.deal(address(token), 1 ether); // seed the buyback reserve directly

        uint256 supplyBefore = token.totalSupply();
        vm.roll(block.number + 1);
        uint256 out = token.buyback();
        assertGt(out, 0, "buyback bought nothing");
        assertEq(token.totalSupply(), supplyBefore - out, "empty depositor slice must burn");
    }

    function test_buyback_purchaserSlice_claimableAfterDayCloses() public {
        token.setRouteSplit(0, 10_000, 0); // route everything to purchasers
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        _acquisition(purchaserA, 1); // purchaserA is the sole purchaser in day 0

        vm.deal(address(token), 1 ether);
        vm.roll(block.number + 1);
        vm.expectEmit(true, false, false, false, address(pool)); // epoch topic; amount unknown pre-call
        emit FWA.PurchaserTokensRouted(0, 0);
        uint256 out = token.buyback(); // -> purchaserEpochPot[0] += out
        assertEq(pool.purchaserEpochPot(0), out, "routed purchaser pot wrong");

        // Close day 0; the sole purchaser claims the fixed daily pot + the routed slice.
        vm.warp(block.timestamp + 1 days);
        uint256[] memory e0 = new uint256[](1);
        e0[0] = 0;
        vm.prank(purchaserA);
        uint256 got = pool.claimEpochTokens(e0);
        assertApproxEqAbs(got, pool.purchaserDailyPot() + out, 2, "claim must include the routed slice");
    }

    function test_sweepEmptyEpoch_postEmission_reclaimsRoutedPot() public {
        token.setRouteSplit(0, 10_000, 0); // all to purchasers

        // Jump past the 15-day emission window to day 26 (which has no acquisitions).
        vm.warp(block.timestamp + 26 days);
        vm.deal(address(token), 1 ether);
        vm.roll(block.number + 1);
        uint256 out = token.buyback(); // -> purchaserEpochPot[26]
        assertEq(pool.purchaserEpochPot(26), out, "routed into wrong epoch");

        // Close day 26; it had zero acquisitions, so the owner reclaims the routed pot.
        vm.warp(block.timestamp + 1 days);
        address treasury = makeAddr("treasury");
        uint256 amount = pool.sweepEmptyEpoch(26, treasury);
        assertEq(amount, out, "swept amount must equal the routed pot");
        assertEq(token.balanceOf(treasury), out);
    }

    /* ------------------------------------------- claim settlement as FWAToken */

    function test_claimAsToken_winnerCashesOutToToken() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether); // keep the pool non-empty after the acquisition
        uint256 reqId = _acquisition(purchaserA, 0); // purchaserA wins a listing
        (,,, uint256 wonId,) = pool.acquisitions(reqId);

        uint256 ethBefore = purchaserA.balance;
        vm.prank(purchaserA);
        uint256 tokenOut = pool.acceptBidAsTokens(wonId, 0);

        assertGt(tokenOut, 0, "no FWAToken delivered");
        assertEq(token.balanceOf(purchaserA), tokenOut, "purchaser did not receive the FWA");
        assertEq(purchaserA.balance, ethBefore, "purchaser should get FWAToken, not ETH");
        (,,,,,,,,,, FWA.ListingStatus status) = pool.listings(wonId);
        assertEq(uint8(status), uint8(FWA.ListingStatus.Settled), "listing not resolved");
    }

    function test_claimAsToken_ownerCanDisable() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        uint256 reqId = _acquisition(purchaserA, 0);
        (,,, uint256 wonId,) = pool.acquisitions(reqId);

        pool.setBool(FWAConfigKeys.ACCEPT_BID_AS_TOKENS_ENABLED, false);
        vm.prank(purchaserA);
        vm.expectRevert(FWA.AcceptBidAsTokensDisabled.selector);
        pool.acceptBidAsTokens(wonId, 0);

        // Plain ETH settlement still works while the FWAToken option is off.
        vm.prank(purchaserA);
        pool.acceptDepositorBid(wonId);
    }

    function test_claimAsToken_onlyPurchaser() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        uint256 reqId = _acquisition(purchaserA, 0);
        (,,, uint256 wonId,) = pool.acquisitions(reqId);

        vm.prank(bob);
        vm.expectRevert(FWA.NotPurchaser.selector);
        pool.acceptBidAsTokens(wonId, 0);
    }

    function test_M2_depositorEmission_accruesOverTime() public {
        uint256 listingId = _deposit(alice, 1 ether);
        assertEq(pool.pendingDepositorTokens(listingId), 0);

        vm.warp(block.timestamp + 1 days);
        // Single listing gets 100% of the stream: ~1%/day of supply = the depositor daily rate.
        uint256 expected = (DEPOSITOR_BUCKET / (15 days)) * 1 days; // depositorRatePerSec getter dropped for bytecode size
        assertApproxEqRel(pool.pendingDepositorTokens(listingId), expected, 1e12);

        uint256[] memory ids = new uint256[](1);
        ids[0] = listingId;
        vm.prank(alice);
        uint256 claimed = pool.claimDepositorTokens(ids);
        assertApproxEqRel(claimed, expected, 1e12);
        assertEq(token.balanceOf(alice), claimed);
        assertEq(pool.pendingDepositorTokens(listingId), 0, "checkpoint not advanced");
    }

    function test_M2_splitBySqrtValue() public {
        uint256 a = _deposit(alice, 1 ether); // sqrt = 1e9
        uint256 b = _deposit(bob, 4 ether); // sqrt = 2e9  => b earns 2x a
        vm.warp(block.timestamp + 1 days);

        uint256 pa = pool.pendingDepositorTokens(a);
        uint256 pb = pool.pendingDepositorTokens(b);
        assertApproxEqRel(pb, pa * 2, 1e12, "B (sqrt 2x) should earn ~2x A");
    }

    function test_M2_emptyPoolPausesClock() public {
        uint256 listingId = _deposit(alice, 1 ether);
        vm.warp(block.timestamp + 1 days);

        // Withdraw (pool empties) — this settles the first day's emission to tokenCredit.
        vm.roll(block.number + pool.maxCallbackDelayBlocks() + 1);
        vm.prank(alice);
        pool.withdrawListing(listingId);
        uint256 settled = pool.tokenCredit(alice);
        assertGt(settled, 0);

        // While empty, time passes but nothing accrues.
        vm.warp(block.timestamp + 5 days);
        uint256 newId = _deposit(alice, 1 ether);
        assertEq(pool.pendingDepositorTokens(newId), 0, "no emission should accrue while pool was empty");
    }

    /* ---------------------------------------- Mechanism 3: purchaser epochs */

    function test_M3_purchaserPot_splitBySuccessfulAcquisitions() public {
        // Keep the pool stocked so each acquisition lands successfully.
        for (uint256 i = 0; i < 4; i++) {
            _deposit(alice, 1 ether);
        }
        // Day 0: purchaserA acquisitions twice, purchaserB once.
        _acquisition(purchaserA, 1);
        _acquisition(purchaserA, 2);
        _acquisition(purchaserB, 3);

        // Close day 0.
        vm.warp(block.timestamp + 1 days);

        uint256 pot = pool.purchaserDailyPot();
        uint256[] memory e0 = new uint256[](1);
        e0[0] = 0;

        vm.prank(purchaserA);
        uint256 aGot = pool.claimEpochTokens(e0);
        vm.prank(purchaserB);
        uint256 bGot = pool.claimEpochTokens(e0);

        assertApproxEqRel(aGot, pot * 2 / 3, 1e6, "A had 2/3 of acquisitions");
        assertApproxEqRel(bGot, pot * 1 / 3, 1e6, "B had 1/3 of acquisitions");
        // Pro-rata floors leave at most a few wei of dust in the bucket; never over-distributes.
        assertLe(aGot + bGot, pot, "must not over-distribute");
        assertApproxEqAbs(aGot + bGot, pot, 3, "whole pot distributed (mod dust)");
    }

    function test_M3_crossEpochAcquisition_tallesToFulfillmentEpoch() public {
        // An acquisition requested near a day boundary but fulfilled after it must count toward the
        // fulfillment (current) epoch — never the already-closed request epoch — so a late VRF
        // callback can't grow a settled day's divisor or revive a swept zero-acquisition day.
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.deal(purchaserA, total);
        vm.prank(purchaserA);
        uint256 reqId = pool.acquire{value: total}(0, 0); // requested in epoch 0
        assertEq(pool.acquisitionsInEpoch(0), 0, "not tallied until fulfilled");

        vm.warp(block.timestamp + 1 days); // epoch 0 closes, now in epoch 1
        wrapper.fulfill(address(pool), reqId, 1); // fulfilled in epoch 1

        assertEq(pool.acquisitionsInEpoch(0), 0, "closed epoch divisor must not grow");
        assertEq(pool.acquisitionsInEpoch(1), 1, "acquisition counts toward the fulfillment epoch");
        assertEq(pool.userAcquisitionsInEpoch(1, purchaserA), 1, "purchaser credited in fulfillment epoch");

        // Epoch 0 stayed empty, so the owner can sweep it; the purchaser can only claim epoch 1.
        vm.warp(block.timestamp + 1 days); // close epoch 1
        address treasury = makeAddr("treasury");
        pool.sweepEmptyEpoch(0, treasury); // legitimate: epoch 0 truly had zero acquisitions

        uint256[] memory e0 = new uint256[](1);
        e0[0] = 0;
        vm.prank(purchaserA);
        vm.expectRevert(FWA.AlreadyClaimed.selector); // swept epoch 0 is guarded against any claim
        pool.claimEpochTokens(e0);
    }

    function test_M3_sweepEmptyEpoch_reclaimsUnspunDay() public {
        // Day 0 has no acquisitions; warp to day 1 to close it, then the owner reclaims its pot.
        vm.warp(block.timestamp + 1 days);
        uint256 pot = pool.purchaserDailyPot();
        address treasury = makeAddr("treasury");

        uint256 amount = pool.sweepEmptyEpoch(0, treasury);
        assertEq(amount, pot);
        assertEq(token.balanceOf(treasury), pot);

        vm.expectRevert(FWA.AlreadyClaimed.selector); // no double-sweep
        pool.sweepEmptyEpoch(0, treasury);
    }

    function test_M3_sweepEmptyEpoch_rejectsOpenAndNonEmpty() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        _acquisition(purchaserA, 1); // day 0 now has an acquisition

        vm.expectRevert(FWA.EpochNotClosed.selector); // still open
        pool.sweepEmptyEpoch(0, address(this));

        vm.warp(block.timestamp + 1 days); // closes day 0, but it had an acquisition
        vm.expectRevert(FWA.EpochNotEmpty.selector);
        pool.sweepEmptyEpoch(0, address(this));
    }

    function test_M3_cannotClaimOpenEpoch() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        _acquisition(purchaserA, 1); // day 0, still open

        uint256[] memory e0 = new uint256[](1);
        e0[0] = 0;
        vm.prank(purchaserA);
        vm.expectRevert(FWA.EpochNotClosed.selector);
        pool.claimEpochTokens(e0);
    }

    function test_M3_cannotDoubleClaim() public {
        _deposit(alice, 1 ether);
        _deposit(alice, 1 ether);
        _acquisition(purchaserA, 1);
        vm.warp(block.timestamp + 1 days);

        uint256[] memory e0 = new uint256[](1);
        e0[0] = 0;
        vm.prank(purchaserA);
        pool.claimEpochTokens(e0);
        vm.prank(purchaserA);
        vm.expectRevert(FWA.AlreadyClaimed.selector);
        pool.claimEpochTokens(e0);
    }
}
