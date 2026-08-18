// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {IEntropyV2} from "../src/vendor/pyth-entropy/IEntropyV2.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";

/// @notice Rehearses the full acquire -> entropy callback -> settle flow against the LIVE Pyth
///         Entropy deployment on an OP Stack mainnet fork (Base / Optimism). Pyth ships the same
///         contract family across chains, so passing here against real Entropy bytecode, the real
///         default provider, and the real live fee quote is the closest available rehearsal for an
///         Ink deployment until Pyth lists Ink in its Entropy chainlist.
/// @dev The provider's off-chain reveal cannot run inside a fork, so the callback transaction is
///      simulated by pranking the live Entropy contract address into `_entropyCallback` — exactly
///      the caller the vendored `IEntropyConsumer` base authenticates. Skipped unless the matching
///      fork RPC env var is set:
///        FORK_BASE_RPC_URL=https://mainnet.base.org forge test --match-contract ForkEntropyAcquire
abstract contract ForkEntropyAcquireTest is Test {
    FWA internal pool;
    IEntropyV2 internal entropy;
    address internal provider;
    MockERC721 internal nft;

    address internal alice = makeAddr("alice");
    address internal purchaser = makeAddr("purchaser");

    bool internal forked;

    function _rpcEnvVar() internal pure virtual returns (string memory);

    function _entropyAddress() internal pure virtual returns (address);

    function setUp() public {
        string memory rpc = vm.envOr(_rpcEnvVar(), string(""));
        if (bytes(rpc).length == 0) return; // no fork RPC configured -> tests self-skip
        vm.createSelectFork(rpc);
        forked = true;

        entropy = IEntropyV2(_entropyAddress());
        provider = entropy.getDefaultProvider();

        pool = new FWA(address(entropy), provider);
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true);
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false);
        nft = new MockERC721();

        vm.deal(alice, 100 ether);
        vm.deal(purchaser, 100 ether);
    }

    function test_Fork_AcquireAgainstLiveEntropy_ThenSettle() public {
        if (!forked) {
            emit log(string.concat(_rpcEnvVar(), " not set; skipping fork rehearsal"));
            return;
        }

        // The live provider quote for our callback gas limit is a real, nonzero fee.
        uint256 fee = pool.entropyFee();
        assertEq(fee, uint256(entropy.getFeeV2(provider, pool.callbackGasLimit())), "quote passthrough");
        assertGt(fee, 0, "live provider fee is nonzero");

        // Deposit a listing, then acquire paying the real live total against real Entropy bytecode.
        nft.mint(alice, 1);
        vm.startPrank(alice);
        nft.approve(address(pool), 1);
        uint256 listingId = pool.listNFT{value: 1 ether}(address(nft), 1);
        vm.stopPrank();

        (,, uint256 total) = pool.quoteAcquisitionPrice();
        uint256 entropyBalBefore = address(entropy).balance;
        vm.prank(purchaser);
        uint256 reqId = pool.acquire{value: total}(0, 0);
        assertEq(address(entropy).balance, entropyBalBefore + fee, "fee forwarded to live Entropy");
        assertEq(pool.acquisitionProvider(reqId), provider, "request pinned to the default provider");

        // Simulate the provider's reveal: the live Entropy contract calls back into the consumer.
        vm.prank(address(entropy));
        uint256 g = gasleft();
        pool._entropyCallback(uint64(reqId), provider, keccak256("fork rehearsal word"));
        uint256 used = g - gasleft();
        emit log_named_uint("fork fulfill callback gas", used);
        assertLt(used, pool.callbackGasLimit(), "callbackGasLimit covers the real fulfill cost");

        (,,, uint256 wonId, FWA.AcquisitionStatus status) = pool.acquisitions(reqId);
        assertEq(uint8(status), uint8(FWA.AcquisitionStatus.Fulfilled), "acquisition fulfilled");
        assertEq(wonId, listingId, "single-listing pool allocates the listing");

        // The purchaser settles: keeps the NFT, backing returns to the depositor (less owner cut).
        vm.prank(purchaser);
        pool.keepNFT(listingId);
        assertEq(nft.ownerOf(1), purchaser, "NFT delivered to purchaser");
    }

    function test_Fork_TimeoutRefund_WhenProviderNeverReveals() public {
        if (!forked) {
            emit log(string.concat(_rpcEnvVar(), " not set; skipping fork rehearsal"));
            return;
        }

        nft.mint(alice, 1);
        vm.startPrank(alice);
        nft.approve(address(pool), 1);
        pool.listNFT{value: 1 ether}(address(nft), 1);
        vm.stopPrank();

        (uint256 fee,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 reqId = pool.acquire{value: total}(0, 0);

        // No reveal lands: past the timeout anyone may cancel; the escrowed pool fee refunds, the
        // entropy fee stays sunk with Pyth.
        vm.roll(block.number + pool.selectionTimeoutBlocks());
        uint256 balBefore = purchaser.balance;
        pool.cancelAcquisition(reqId);
        assertEq(purchaser.balance, balBefore + fee, "escrowed acquisition fee refunded on timeout");

        // A straggler reveal after the cancel cannot resurrect the request.
        vm.prank(address(entropy));
        vm.expectRevert(FWA.UnknownRequest.selector);
        pool._entropyCallback(uint64(reqId), provider, bytes32(uint256(1)));
    }
}

/// @dev Base mainnet: Entropy 0x6E7D74FA7d5c90FEF9F0512987605a6d546181Bb (docs.pyth.network/entropy/contract-addresses).
contract ForkEntropyAcquireBase is ForkEntropyAcquireTest {
    function _rpcEnvVar() internal pure override returns (string memory) {
        return "FORK_BASE_RPC_URL";
    }

    function _entropyAddress() internal pure override returns (address) {
        return 0x6E7D74FA7d5c90FEF9F0512987605a6d546181Bb;
    }
}

/// @dev Optimism mainnet: Entropy 0xdF21D137Aadc95588205586636710ca2890538d5.
contract ForkEntropyAcquireOptimism is ForkEntropyAcquireTest {
    function _rpcEnvVar() internal pure override returns (string memory) {
        return "FORK_OPTIMISM_RPC_URL";
    }

    function _entropyAddress() internal pure override returns (address) {
        return 0xdF21D137Aadc95588205586636710ca2890538d5;
    }
}
