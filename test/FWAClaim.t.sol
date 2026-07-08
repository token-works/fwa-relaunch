// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IAllowanceTransfer} from "@uniswap/v4-periphery/lib/permit2/src/interfaces/IAllowanceTransfer.sol";
import {Ownable} from "solady/src/auth/Ownable.sol";
import {SafeTransferLib} from "solady/src/utils/SafeTransferLib.sol";
import {FWAToken} from "../src/FWAToken.sol";
import {FWAClaim} from "../src/FWAClaim.sol";

contract FWAClaimTest is Test {
    uint256 constant SUPPLY = 1_000_000_000 ether;

    FWAToken token;
    FWAClaim claimContract;

    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address eve = makeAddr("eve");

    uint256 constant ALICE_AMOUNT = 100 ether;
    uint256 constant BOB_AMOUNT = 250 ether;
    uint256 constant CAROL_AMOUNT = 3 ether;

    bytes32 root;
    bytes32[] aliceProof;
    bytes32[] bobProof;
    bytes32[] carolProof;

    function setUp() public {
        token = new FWAToken(
            "FWA", "FWA", SUPPLY, 0,
            makeAddr("hook"),
            IPoolManager(makeAddr("poolManager")),
            IPositionManager(makeAddr("positionManager")),
            IAllowanceTransfer(makeAddr("permit2"))
        );
        claimContract = new FWAClaim(address(token), address(this));
        token.setDistributor(address(claimContract), true);
        // Owner legs are lock-exempt, so funding from the deployer works.
        token.transfer(address(claimContract), 1_000 ether);

        _buildTree();
        claimContract.setMerkleRoot(root);
        claimContract.setClaimsEnabled(true);
    }

    /// Build the 3-leaf tree with OZ StandardMerkleTree semantics: double-hashed
    /// abi.encode(address,uint256) leaves, sorted-pair internal hashing.
    function _buildTree() internal {
        bytes32 la = _leaf(alice, ALICE_AMOUNT);
        bytes32 lb = _leaf(bob, BOB_AMOUNT);
        bytes32 lc = _leaf(carol, CAROL_AMOUNT);

        bytes32 pab = _hashPair(la, lb);
        root = _hashPair(pab, lc);

        aliceProof.push(lb);
        aliceProof.push(lc);
        bobProof.push(la);
        bobProof.push(lc);
        carolProof.push(pab);
    }

    function _leaf(address account, uint256 amount) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(account, amount))));
    }

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    /*//////////////////////////////////////////////////////////////
                                 CLAIM
    //////////////////////////////////////////////////////////////*/

    function test_claim() public {
        vm.prank(alice);
        claimContract.claim(ALICE_AMOUNT, aliceProof);
        assertEq(token.balanceOf(alice), ALICE_AMOUNT);
        assertTrue(claimContract.claimed(alice));

        vm.prank(carol);
        claimContract.claim(CAROL_AMOUNT, carolProof);
        assertEq(token.balanceOf(carol), CAROL_AMOUNT);
    }

    function test_claim_revertsOnDoubleClaim() public {
        vm.prank(alice);
        claimContract.claim(ALICE_AMOUNT, aliceProof);
        vm.prank(alice);
        vm.expectRevert(FWAClaim.AlreadyClaimed.selector);
        claimContract.claim(ALICE_AMOUNT, aliceProof);
    }

    function test_claim_revertsWhenDisabled() public {
        claimContract.setClaimsEnabled(false);
        vm.prank(alice);
        vm.expectRevert(FWAClaim.ClaimsDisabled.selector);
        claimContract.claim(ALICE_AMOUNT, aliceProof);
    }

    function test_claim_revertsOnWrongAmount() public {
        vm.prank(alice);
        vm.expectRevert(FWAClaim.InvalidProof.selector);
        claimContract.claim(ALICE_AMOUNT + 1, aliceProof);
    }

    function test_claim_revertsOnWrongCaller() public {
        // eve presents alice's valid (amount, proof) but the leaf binds msg.sender
        vm.prank(eve);
        vm.expectRevert(FWAClaim.InvalidProof.selector);
        claimContract.claim(ALICE_AMOUNT, aliceProof);
    }

    function test_claim_revertsOnWrongProof() public {
        vm.prank(alice);
        vm.expectRevert(FWAClaim.InvalidProof.selector);
        claimContract.claim(ALICE_AMOUNT, bobProof);
    }

    function test_claim_revertsWithoutDistributorStatus() public {
        // If FWAClaim loses distributor status, the token transfer lock blocks payouts
        // (FWAToken's InvalidTransfer surfaces as SafeTransferLib.TransferFailed).
        token.setDistributor(address(claimContract), false);
        vm.prank(alice);
        vm.expectRevert(SafeTransferLib.TransferFailed.selector);
        claimContract.claim(ALICE_AMOUNT, aliceProof);
    }

    /*//////////////////////////////////////////////////////////////
                                 ADMIN
    //////////////////////////////////////////////////////////////*/

    function test_setMerkleRoot() public {
        bytes32 newRoot = keccak256("new");
        claimContract.setMerkleRoot(newRoot);
        assertEq(claimContract.merkleRoot(), newRoot);
        // Old proofs no longer verify.
        vm.prank(alice);
        vm.expectRevert(FWAClaim.InvalidProof.selector);
        claimContract.claim(ALICE_AMOUNT, aliceProof);
    }

    function test_admin_revertsForNonOwner() public {
        vm.startPrank(eve);
        vm.expectRevert(Ownable.Unauthorized.selector);
        claimContract.setMerkleRoot(bytes32(0));
        vm.expectRevert(Ownable.Unauthorized.selector);
        claimContract.setClaimsEnabled(false);
        vm.expectRevert(Ownable.Unauthorized.selector);
        claimContract.rescue(eve, 1);
        vm.stopPrank();
    }

    function test_rescue() public {
        uint256 before = token.balanceOf(address(this));
        claimContract.rescue(address(this), 400 ether);
        assertEq(token.balanceOf(address(this)) - before, 400 ether);
        assertEq(token.balanceOf(address(claimContract)), 600 ether);
    }

    function test_constructor_revertsOnZeroAddress() public {
        vm.expectRevert(FWAClaim.InvalidAddress.selector);
        new FWAClaim(address(0), address(this));
        vm.expectRevert(FWAClaim.InvalidAddress.selector);
        new FWAClaim(address(token), address(0));
    }
}
