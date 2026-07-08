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

/// @dev Proves FWA.sol alone can be redeployed after a bug WITHOUT touching FWAToken, the hook, or
///      the v4 pool: the old FWA drains in withdraw-only mode, `rescueTokens` moves the emission
///      remainder onto the replacement, and the replacement runs the full acquisition + emission loop
///      on the SAME pool. Mirrors the docs/MIGRATION.md runbook.
contract FWAMigrationTest is Deployers, TokenPosmHelper {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 constant SUPPLY = 1_000_000_000 ether;
    uint256 constant LP_SUPPLY = 500_000_000 ether;
    uint256 constant DEPOSITOR_BUCKET = 150_000_000 ether;
    uint256 constant PURCHASER_BUCKET = 150_000_000 ether;

    FWA oldFWA;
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

    function setUp() public {
        // --- v4 pool + FWAToken + hook (the immutable legs that must survive the migration) ---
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
        vm.deal(address(manager), 100 ether); // singleton ETH balance backing hook fee-takes (see FWATokenFlow)
        token.launch{value: 2}(SQRT_PRICE_1_1, TickMath.minUsableTick(POOL_TICK_SPACING), int24(0));

        // --- the ORIGINAL FWA, wired exactly like DeployFWABase ---
        wrapper = new MockVRFCoordinator();
        oldFWA = new FWA(address(wrapper), 1, bytes32(0));
        oldFWA.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);
        oldFWA.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 0);

        oldFWA.setToken(address(token), address(manager), address(hook));
        token.setDistributor(address(oldFWA), true);
        hook.setPool(address(oldFWA), true);
        token.setPool(address(oldFWA));
        token.transfer(address(oldFWA), DEPOSITOR_BUCKET + PURCHASER_BUCKET);
        oldFWA.setEmission(DEPOSITOR_BUCKET, PURCHASER_BUCKET);
        oldFWA.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true);

        nft = new MockERC721();
    }

    /* ------------------------------------------------------------- helpers */

    function _deposit(FWA fwa, address who, uint256 value) internal returns (uint256 listingId) {
        uint256 tokenId = nextTokenId++;
        nft.mint(who, tokenId);
        vm.deal(who, who.balance + value);
        vm.startPrank(who);
        nft.approve(address(fwa), tokenId);
        listingId = fwa.listNFT{value: value}(address(nft), tokenId);
        vm.stopPrank();
    }

    function _acquisition(FWA fwa, address who, uint256 randomWord) internal returns (uint256 reqId) {
        (,, uint256 total) = fwa.quoteAcquisitionPrice();
        vm.deal(who, who.balance + total);
        vm.prank(who);
        reqId = fwa.acquire{value: total}(0, 0);
        wrapper.fulfill(address(fwa), reqId, randomWord);
    }

    /// @dev Deploy a replacement FWA and run the runbook's repoint sequence (docs/MIGRATION.md step 3).
    function _deployAndWireNewFWA() internal returns (FWA newFWA) {
        newFWA = new FWA(address(wrapper), 1, bytes32(0));
        wrapper.addConsumer(1, address(newFWA)); // VRF sub is externally owned: just register the new consumer
        newFWA.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);
        newFWA.setUint(FWAConfigKeys.TOP_LISTING_SHARE_BPS, 0);
        newFWA.setToken(address(token), address(manager), address(hook));
        token.setDistributor(address(newFWA), true);
        hook.setPool(address(newFWA), true); // old stays registered so stragglers can still claim
        token.setPool(address(newFWA)); // future buybacks route to the replacement
    }

    /* ------------------------------------------------- rescueTokens gating */

    function test_RescueTokens_RevertsForNonOwner() public {
        oldFWA.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        vm.prank(alice);
        vm.expectRevert(); // solady Ownable: Unauthorized
        oldFWA.rescueTokens(alice);
    }

    function test_RescueTokens_RevertsWhenNotWithdrawOnly() public {
        vm.expectRevert(FWA.InvalidConfig.selector);
        oldFWA.rescueTokens(address(this));
    }

    function test_RescueTokens_RevertsForZeroTo() public {
        oldFWA.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        vm.expectRevert(FWA.InvalidConfig.selector);
        oldFWA.rescueTokens(address(0));
    }

    function test_RescueTokens_RevertsWhenTokenUnset() public {
        FWA fresh = new FWA(address(wrapper), 1, bytes32(0));
        fresh.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        vm.expectRevert(FWA.TokenNotConfigured.selector);
        fresh.rescueTokens(address(this));
    }

    function test_RescueTokens_SweepsFullBalanceAndEmits() public {
        oldFWA.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        address treasury = makeAddr("treasury");
        uint256 held = token.balanceOf(address(oldFWA));
        assertEq(held, DEPOSITOR_BUCKET + PURCHASER_BUCKET);

        vm.expectEmit(true, false, false, true, address(oldFWA));
        emit FWA.TokensRescued(treasury, held);
        uint256 amount = oldFWA.rescueTokens(treasury);

        assertEq(amount, held);
        assertEq(token.balanceOf(address(oldFWA)), 0, "old FWA not emptied");
        assertEq(token.balanceOf(treasury), held, "treasury did not receive the sweep");

        // Idempotent: a second sweep moves nothing.
        assertEq(oldFWA.rescueTokens(treasury), 0);
    }

    function test_RescueTokens_EndsEmissionSchedule_ResumeStaysSolvent() public {
        // NB: absolute time tracked in `t` — via-IR CSEs block.timestamp across warps.
        uint256 t = block.timestamp;
        address treasury = makeAddr("treasury");

        // Rescue, then take the dangerous path the fix exists for: resume normal operations.
        oldFWA.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        oldFWA.rescueTokens(treasury);
        oldFWA.setBool(FWAConfigKeys.WITHDRAW_ONLY, false);

        // A post-resume depositor accrues ZERO emission — the schedule died with the bucket.
        uint256 newId = _deposit(oldFWA, bob, 1 ether);
        t += 2 days;
        vm.warp(t);
        assertEq(oldFWA.pendingDepositorTokens(newId), 0, "post-rescue emission must be zero");

        // A post-resume purchaser's epoch pot is empty (the fixed daily pot is dead): the claim
        // reverts NoTokenReward (a clean "nothing owed"), NOT an insolvent transfer failure.
        _deposit(oldFWA, alice, 1 ether);
        _acquisition(oldFWA, purchaserA, 1);
        uint256 epochA = (block.timestamp - oldFWA.emissionStart()) / 1 days;
        t += 1 days;
        vm.warp(t); // close it
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = epochA;
        vm.prank(purchaserA);
        vm.expectRevert(FWA.NoTokenReward.selector);
        oldFWA.claimEpochTokens(epochs);

        // Buyback-routed rewards remain live AND backed: the tokens arrive with the credit. Keep
        // purchaserB's acquisition and the buyback in the SAME epoch so the routed pot matches the
        // epoch purchaserB has an acquisition in.
        _acquisition(oldFWA, purchaserB, 2);
        uint256 epochB = (block.timestamp - oldFWA.emissionStart()) / 1 days;
        vm.deal(address(token), 1 ether); // buyback reserve (normally fed by payoutFees)
        vm.roll(block.number + 1);
        token.buyback(); // routes the purchaser slice into epochB's pot on oldFWA
        assertGt(token.balanceOf(address(oldFWA)), 0, "buyback tokens must land on FWA");
        t += 1 days;
        vm.warp(t); // close epochB
        epochs[0] = epochB;
        vm.prank(purchaserB);
        uint256 got = oldFWA.claimEpochTokens(epochs);
        assertGt(got, 0, "buyback-funded pot must be claimable");
        assertEq(token.balanceOf(purchaserB), got, "claim not backed by routed tokens");
    }

    /* --------------------------------------------------- end-to-end runbook */

    function test_Migration_EndToEnd() public {
        // NB: time is tracked in `t` rather than re-reading block.timestamp between warps — via-IR
        // optimization can CSE TIMESTAMP reads within the test frame, turning a second
        // `vm.warp(block.timestamp + ...)` into a no-op.
        uint256 t = block.timestamp;

        // ---------- Phase 0: normal live activity on the original FWA ----------
        uint256 l1 = _deposit(oldFWA, alice, 1 ether);
        uint256 l2 = _deposit(oldFWA, alice, 1 ether);
        uint256 l3 = _deposit(oldFWA, alice, 1 ether);
        t += 1 days;
        vm.warp(t); // day 0 closes; depositor emission accrues on l1..l3

        // A fulfilled acquisition (day 1): purchaserA earns the cold-start token-buy allowance.
        uint256 reqA = _acquisition(oldFWA, purchaserA, 1);
        (,,, uint256 wonId,) = oldFWA.acquisitions(reqA);
        assertGt(oldFWA.tokenBuyAllowance(purchaserA), 0, "no surcharge earmarked");
        vm.prank(purchaserA);
        oldFWA.acceptDepositorBid(wonId); // settles the won listing -> alice feeCredit + tokenCredit

        // The two listings that survived the allocation (any of l1..l3 may have been selected).
        uint256 survivorA = wonId == l1 ? l2 : l1;
        uint256 survivorB = wonId == l3 ? l2 : l3;

        // A pending acquisition + a deposit behind it (staged), both in flight when the bug hits.
        (,, uint256 total) = oldFWA.quoteAcquisitionPrice();
        vm.deal(purchaserB, purchaserB.balance + total);
        vm.prank(purchaserB);
        uint256 reqB = oldFWA.acquire{value: total}(0, 0); // never fulfilled
        uint256 staged = _deposit(oldFWA, bob, 1 ether);

        // ---------- Phase 1: bug discovered -> halt inflows (runbook step 1) ----------
        oldFWA.setBool(FWAConfigKeys.WITHDRAW_ONLY, true);
        vm.deal(alice, alice.balance + 1 ether);
        vm.prank(alice);
        vm.expectRevert(FWA.WithdrawOnlyActive.selector);
        oldFWA.listNFT{value: 1 ether}(address(nft), 999);

        // The stuck pending acquisition refunds permissionlessly after the timeout.
        uint256 purchaserBBefore = purchaserB.balance;
        vm.roll(block.number + oldFWA.selectionTimeoutBlocks());
        oldFWA.cancelAcquisition(reqB);
        assertGt(purchaserB.balance, purchaserBBefore, "pending acquisition not refunded");

        // ---------- Phase 2: users drain the old FWA (runbook step 2) ----------
        vm.prank(bob);
        oldFWA.cancelStagedListing(staged); // instant, even in withdraw-only
        assertEq(nft.ownerOf(4), bob, "staged NFT not returned");

        uint256 aliceEthBefore = alice.balance;
        vm.startPrank(alice);
        oldFWA.withdrawListing(survivorA); // exit gate is open: no pending acquisitions remain
        oldFWA.withdrawEarnings(); // acquisition-fee ETH settled on exit/settlement
        oldFWA.withdrawTokens(); // settled depositor emission
        vm.stopPrank();
        assertGt(alice.balance, aliceEthBefore, "alice recovered no ETH");
        assertGt(token.balanceOf(alice), 0, "alice recovered no FWAToken");

        // purchaserA claims the closed day-1 purchaser pot.
        t += 1 days;
        vm.warp(t);
        uint256[] memory epochs = new uint256[](1);
        epochs[0] = 1;
        vm.prank(purchaserA);
        oldFWA.claimEpochTokens(epochs);

        // ---------- Phase 3: deploy + rewire the replacement (runbook step 3) ----------
        FWA newFWA = _deployAndWireNewFWA();

        // Old FWA still works through the hook AFTER the rewire: purchaserA's allowance-buy trades
        // on the same gated pool because BOTH contracts are registered in `isPool`.
        vm.prank(purchaserA);
        oldFWA.claimAccruedTokens(0);
        assertGt(token.balanceOf(purchaserA), 0, "straggler claim through old FWA failed");

        // ---------- Phase 4: rescue the emission remainder onto the replacement (runbook step 4) ----------
        uint256 rescued = oldFWA.rescueTokens(address(newFWA));
        assertGt(rescued, 0);
        assertEq(token.balanceOf(address(oldFWA)), 0, "old FWA should hold no FWAToken");
        assertEq(token.balanceOf(address(newFWA)), rescued, "replacement not funded");

        newFWA.setEmission(rescued / 2, rescued / 2);
        newFWA.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true);

        // ---------- Phase 5: the replacement runs the full loop on the SAME pool ----------
        _deposit(newFWA, alice, 1 ether);
        _deposit(newFWA, alice, 1 ether);
        uint256 reqNew = _acquisition(newFWA, purchaserB, 7);
        (,,, uint256 wonNew,) = newFWA.acquisitions(reqNew);
        assertGt(wonNew, 0, "replacement acquisition did not allocate");
        assertGt(newFWA.tokenBuyAllowance(purchaserB), 0);

        vm.prank(purchaserB);
        newFWA.claimAccruedTokens(0); // ETH -> FWAToken through the ORIGINAL pool + hook
        assertGt(token.balanceOf(purchaserB), 0, "replacement pool buy failed");

        // ---------- Stranding facts (runbook step 5) ----------
        // NFT + ETH exits on the old FWA keep working forever (never owner-sweepable)...
        vm.prank(alice);
        oldFWA.withdrawListing(survivorB);
        // ...but a straggler's token claim reverts once the balance is swept, until the owner re-funds.
        vm.prank(alice);
        vm.expectRevert();
        oldFWA.withdrawTokens();

        // Once stragglers are done, the old FWA can be deregistered from the hook's buy gate.
        hook.setPool(address(oldFWA), false);
        assertTrue(hook.isPool(address(newFWA)));
        assertFalse(hook.isPool(address(oldFWA)));
    }
}
