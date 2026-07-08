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

import {FWAToken, POOL_TICK_SPACING} from "../src/FWAToken.sol";
import {FWATokenHook} from "../src/FWATokenHook.sol";
import {TokenPosmHelper} from "./support/TokenPosmHelper.sol";

/// @dev A foreign token that lies about `launching()` to try to squat the hook's launch latch.
contract MaliciousLaunchingToken {
    function launching() external pure returns (bool) {
        return true;
    }
}

/// @notice Regression tests for audit finding #2: a foreign token reporting `launching() == true`
///         could permanently consume the hook's global `deploymentBlock` latch (via permissionless
///         v4 pool init) and brick the real `FWAToken.launch()`. The fix binds init to the canonical FWAToken
///         token via the one-shot `setToken`, so the latch can't be squatted and the hook fails closed
///         before it is bound.
contract FWATokenHookSquatTest is Deployers, TokenPosmHelper {
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 constant SUPPLY = 1_000_000_000 ether;
    uint256 constant LP_SUPPLY = 500_000_000 ether; // held by FWAToken, seeded single-sided in launch()

    FWAToken token;
    FWATokenHook hook;

    function setUp() public {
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
        require(address(hook) == hookAddr, "hook addr mismatch");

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

        // NB: deliberately NOT calling setToken / launch in setUp — each test drives that sequence so it
        // can exercise the pre-binding (fails-closed) and post-binding (squat-blocked) states.
        vm.deal(address(this), 1_000 ether);
        vm.deal(address(manager), 100 ether); // mirror the singleton's shared ETH balance
    }

    /// @dev A fresh ETH/<evil-token> pool key routed through the real hook.
    function _maliciousKey() internal returns (PoolKey memory) {
        MaliciousLaunchingToken evil = new MaliciousLaunchingToken();
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(evil)),
            fee: 0,
            tickSpacing: POOL_TICK_SPACING,
            hooks: IHooks(address(hook))
        });
    }

    /// @dev Drive the real, well-formed launch.
    function _launch() internal {
        hook.setFeeAddress(makeAddr("feeWallet"));
        token.launch{value: 2}(SQRT_PRICE_1_1, TickMath.minUsableTick(POOL_TICK_SPACING), int24(0));
    }

    /// A foreign token reporting `launching() == true` cannot consume the latch, even once the hook is
    /// bound to the real FWAToken — and the canonical launch still succeeds afterwards.
    function test_squat_blocked_afterSetToken() public {
        hook.setToken(address(token));

        PoolKey memory evilKey = _maliciousKey();
        vm.expectRevert(); // hook reverts NotLaunching (currency1 != token), bubbled by the manager
        manager.initialize(evilKey, SQRT_PRICE_1_1);

        assertEq(hook.deploymentBlock(), 0, "squat consumed the launch latch");

        _launch();
        assertGt(hook.deploymentBlock(), 0, "canonical launch did not initialize the pool");
    }

    /// Before `setToken`, the hook fails closed: neither a foreign pool nor the canonical launch can
    /// initialize, so there is no exploitable pre-config window.
    function test_init_failsClosed_beforeSetToken() public {
        PoolKey memory evilKey = _maliciousKey();
        vm.expectRevert();
        manager.initialize(evilKey, SQRT_PRICE_1_1);

        // The real FWAToken can't launch either until the hook is bound.
        hook.setFeeAddress(makeAddr("feeWallet"));
        vm.expectRevert();
        token.launch{value: 2}(SQRT_PRICE_1_1, TickMath.minUsableTick(POOL_TICK_SPACING), int24(0));

        assertEq(hook.deploymentBlock(), 0, "latch moved while the hook was unbound");
    }

    /// `setToken` is one-shot: it cannot be re-pointed after it is set.
    function test_setToken_isOneShot() public {
        hook.setToken(address(token));
        vm.expectRevert(FWATokenHook.TokenAlreadySet.selector);
        hook.setToken(address(token));
    }

    /// `setToken` rejects the zero address.
    function test_setToken_rejectsZero() public {
        vm.expectRevert(FWATokenHook.ZeroAddress.selector);
        hook.setToken(address(0));
    }
}
