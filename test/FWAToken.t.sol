// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {IAllowanceTransfer} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IAllowanceTransfer.sol";

import {FWAToken, POOL_TICK_SPACING} from "../src/FWAToken.sol";
import {FWATokenHook} from "../src/FWATokenHook.sol";
import {TokenPosmHelper} from "./support/TokenPosmHelper.sol";

contract FWATokenTest is Deployers, TokenPosmHelper {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 constant SUPPLY = 1_000_000_000 ether;
    uint256 constant LP_SUPPLY = 500_000_000 ether; // held by FWAToken and seeded single-sided in launch()

    FWAToken token;
    FWATokenHook hook;
    // NB: `key` (PoolKey) is inherited from Deployers; we assign it in setUp.

    address feeWallet = makeAddr("feeWallet");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        deployFreshManagerAndRouters();
        _deployPosm(IPoolManager(address(manager)));

        // Mine + CREATE2-deploy the hook at an address whose low bits encode its permission flags.
        uint160 flags = uint160(
            Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_SWAP_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );
        bytes memory ctorArgs = abi.encode(manager, address(this));
        (address hookAddr, bytes32 salt) = HookMiner.find(CREATE2_DEPLOYER, flags, type(FWATokenHook).creationCode, ctorArgs);
        vm.prank(CREATE2_DEPLOYER);
        hook = new FWATokenHook{salt: salt}(IPoolManager(address(manager)), address(this));
        require(address(hook) == hookAddr, "hook addr mismatch");

        // Deploy FWAToken: this test contract is deployer (= owner). LP_SUPPLY is held by the token and
        // seeded single-sided in launch(); the remainder mints to us for seeding test users.
        token = new FWAToken(
            "Fake World Assets",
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

        token.approve(address(swapRouter), type(uint256).max);
        vm.deal(address(this), 1_000 ether);

        // The live v4 PoolManager is a singleton holding ETH for ALL ETH pools; `take(nativeETH)`
        // pulls from that shared physical balance. This isolated test manager would otherwise hold
        // 0 ETH, so fund it to mirror production — this is what backs the hook's afterSwap buy-fee
        // take (the buyer's own ETH only settles after afterSwap).
        vm.deal(address(manager), 100 ether);

        // Initialize + seed the single-sided FWAToken launch liquidity (range minUsableTick..0, all FWAToken
        // at/below the 1:1 start). Pair 2 wei as the mint's amount0Max buffer (TTT-style).
        token.launch{value: 2}(SQRT_PRICE_1_1, TickMath.minUsableTick(POOL_TICK_SPACING), int24(0));
    }

    function _buy(address who, uint256 ethIn) internal {
        vm.deal(who, ethIn);
        vm.prank(who);
        swapRouter.swap{value: ethIn}(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(ethIn), sqrtPriceLimitX96: MIN_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function _sell(address who, uint256 fwaIn) internal {
        vm.prank(who);
        swapRouter.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: -int256(fwaIn), sqrtPriceLimitX96: MAX_PRICE_LIMIT}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    /* -------------------------------------------------------------- buys */

    function test_externalBuy_revertsWhileGated() public {
        // Default: externalBuysEnabled = false and pool unset => external (router) buys blocked.
        vm.expectRevert(); // hook reverts ExternalBuysDisabled, bubbled through the manager
        _buy(alice, 1 ether);
    }

    function test_externalBuy_worksOnceEnabled_andCharges1pctFee() public {
        hook.setExternalBuysEnabled(true);
        uint256 feeBefore = feeWallet.balance;

        _buy(alice, 1 ether);

        assertGt(token.balanceOf(alice), 0, "buyer received no FWA");
        // 1% of the ETH-equivalent fee lands at the fee wallet (taken in token, swapped to ETH).
        assertGt(feeWallet.balance, feeBefore, "fee wallet got nothing");
        assertApproxEqRel(feeWallet.balance - feeBefore, 0.01 ether, 0.2e18);
    }

    function test_fwaBypass_canBuyWhileGated() public {
        // The hook authorizes a gated buy when the swap's SENDER is a registered pool whose isBuying()
        // is true (FWA calls PoolManager.swap directly, so its swaps arrive with sender == FWA). Here
        // the router is the sender, so register it and stub its isBuying(). (The real end-to-end
        // FWA-flags-its-own-swap path is covered in FWATokenFlow.t.sol / FWAMigration.t.sol.)
        hook.setPool(address(swapRouter), true);
        vm.mockCall(address(swapRouter), abi.encodeWithSignature("isBuying()"), abi.encode(true));
        _buy(alice, 1 ether);
        assertGt(token.balanceOf(alice), 0, "gated buy not authorized via isBuying");
    }

    function test_fwaBypass_registeredButNotBuying_reverts() public {
        // Registered sender whose isBuying() is false: the handshake fails, buy stays gated.
        hook.setPool(address(swapRouter), true);
        vm.mockCall(address(swapRouter), abi.encodeWithSignature("isBuying()"), abi.encode(false));
        vm.expectRevert();
        _buy(alice, 1 ether);
    }

    function test_fwaBypass_buyingButUnregistered_reverts() public {
        // isBuying() true but the sender was never registered: still gated.
        vm.mockCall(address(swapRouter), abi.encodeWithSignature("isBuying()"), abi.encode(true));
        vm.expectRevert();
        _buy(alice, 1 ether);
    }

    function test_fwaBypass_deregistrationClosesGate() public {
        // setPool(x, false) revokes a previously registered pool.
        hook.setPool(address(swapRouter), true);
        vm.mockCall(address(swapRouter), abi.encodeWithSignature("isBuying()"), abi.encode(true));
        _buy(alice, 1 ether);
        hook.setPool(address(swapRouter), false);
        vm.expectRevert();
        _buy(alice, 1 ether);
    }

    /* ------------------------------------------------------------- sells */

    function test_sell_alwaysAllowed_andCharges1pctFee() public {
        // The single-sided launch seeds only FWAToken, so a buy must put ETH into the pool before a
        // seller has anything to receive.
        hook.setExternalBuysEnabled(true);
        _buy(bob, 5 ether);

        // Sells are open from the start — no gate. Seed alice via the owner (a free mover).
        token.transfer(alice, 1 ether);
        vm.prank(alice);
        token.approve(address(swapRouter), type(uint256).max);

        uint256 feeBefore = feeWallet.balance;
        uint256 ethBefore = alice.balance;
        _sell(alice, 1 ether);

        assertGt(alice.balance, ethBefore, "seller got no ETH");
        assertGt(feeWallet.balance, feeBefore, "no sell fee collected");
        assertEq(token.balanceOf(alice), 0, "FWA not fully sold");
    }

    /* --------------------------------------------------- transfer lock */

    function test_transfer_nonDistributorReverts() public {
        token.transfer(alice, 1 ether); // owner seeds alice (a free mover)

        vm.prank(alice);
        vm.expectRevert(FWAToken.InvalidTransfer.selector);
        token.transfer(bob, 1 ether);
    }

    function test_transfer_ownerAndDistributorPass() public {
        // owner (this) holds supply and can always move it
        token.transfer(alice, 100 ether);
        assertEq(token.balanceOf(alice), 100 ether);

        // alice is locked until whitelisted
        vm.prank(alice);
        vm.expectRevert(FWAToken.InvalidTransfer.selector);
        token.transfer(bob, 1 ether);

        token.setDistributor(alice, true);
        vm.prank(alice);
        token.transfer(bob, 1 ether);
        assertEq(token.balanceOf(bob), 1 ether);
    }

    /* ------------------------------------------------------- buyback */

    function test_buyback_spendsEthBurnsToken_andPaysCaller() public {
        // No pool router wired => buyback burns the whole bought amount (true supply reduction).
        vm.deal(address(token), 2 ether);
        uint256 supplyBefore = token.totalSupply();
        uint256 callerEthBefore = bob.balance;

        vm.roll(block.number + 1);
        vm.prank(bob);
        uint256 out = token.buyback();

        assertGt(out, 0, "no FWAToken bought");
        assertEq(token.totalSupply(), supplyBefore - out, "bought FWAToken not burned");
        assertGt(bob.balance, callerEthBefore, "caller bounty not paid");
        assertLt(address(token).balance, 2 ether, "ETH not spent");
    }

    function test_buyback_revertsWithoutEth() public {
        vm.roll(block.number + 1);
        vm.expectRevert(FWAToken.NoEth.selector);
        token.buyback();
    }
}
