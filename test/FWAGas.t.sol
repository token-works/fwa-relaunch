// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";
import {MockVRFCoordinator} from "./FWA.t.sol";

/// @dev Gas benchmark. Seeds the listing tree to a given size, then meters each state-changing
///      function with `gasleft()` deltas. Run with:
///        forge test --match-path test/FWAGas.t.sol -vv
contract FWAGasTest is Test {
    FWA internal pool;
    MockVRFCoordinator internal wrapper;
    MockERC721 internal nft;

    address internal whale = makeAddr("whale");
    address internal purchaser = makeAddr("purchaser");
    uint256 internal tid = 1;
    uint256 internal constant V = 0.001 ether; // per-listing backing (= weight)

    function setUp() public {
        wrapper = new MockVRFCoordinator();
        pool = new FWA(address(wrapper), 1, bytes32(0));
        pool.setBool(FWAConfigKeys.ACQUISITIONS_ENABLED, true); // open the game (deploy starts in the loading phase)
        pool.setBool(FWAConfigKeys.WHITELIST_ENABLED, false); // gas measurements use a bare mock collection
        pool.setUint(FWAConfigKeys.MIN_BACKING, 0); // gas fixtures use sub-floor backings (V = 0.001 ether)
        nft = new MockERC721();
        vm.deal(whale, 1e30);
        vm.deal(purchaser, 1e30);
        vm.prank(whale);
        nft.setApprovalForAll(address(pool), true);
    }

    /// @dev Top the active pool up to exactly `n` listings, metering paused so the setup never
    ///      counts against the measured calls or the test gas budget.
    function _ensureActive(uint256 n) internal {
        vm.pauseGasMetering();
        vm.startPrank(whale);
        while (pool.activeListingCount() < n) {
            uint256 id = tid++;
            nft.mint(whale, id);
            pool.listNFT{value: V}(address(nft), id);
        }
        vm.stopPrank();
        vm.resumeGasMetering();
    }

    function _drawOne(uint256 word) internal returns (uint256 listingId) {
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        uint256 reqId = pool.acquire{value: total}(0, 0);
        uint256[] memory words = new uint256[](1);
        words[0] = word;
        vm.prank(address(wrapper));
        pool.rawFulfillRandomWords(reqId, words);
        (,,, listingId,) = pool.acquisitions(reqId);
    }

    function _log(string memory name, uint256 n, uint256 used) internal pure {
        // cost @ 1 gwei, $1600/ETH = used * 1.6 micro-USD
        console.log(string.concat(name, " | N="), n, "| gas=", used);
    }

    function test_Gas_1() public {
        _bench(1);
    }

    function test_Gas_10000() public {
        _bench(10_000);
    }

    function _bench(uint256 n) internal {
        console.log("================ listings in tree:", n, "================");
        uint256 g;

        // listNFT (with n already present, measure the (n+1)th)
        _ensureActive(n);
        uint256 depId = tid++;
        nft.mint(whale, depId);
        vm.prank(whale);
        g = gasleft();
        uint256 pid = pool.listNFT{value: V}(address(nft), depId);
        _log("listNFT     ", n, g - gasleft());

        // withdrawListing (remove the one we just added)
        vm.prank(whale);
        g = gasleft();
        pool.withdrawListing(pid);
        _log("withdrawListing    ", n, g - gasleft());

        // acquire + fulfill (the VRF callback) measured separately, with n listings present
        _ensureActive(n);
        (,, uint256 total) = pool.quoteAcquisitionPrice();
        vm.prank(purchaser);
        g = gasleft();
        uint256 reqId = pool.acquire{value: total}(0, 0);
        _log("acquire      ", n, g - gasleft());

        uint256[] memory words = new uint256[](1);
        words[0] = 0xABCDEF;
        vm.prank(address(wrapper));
        g = gasleft();
        pool.rawFulfillRandomWords(reqId, words);
        _log("fulfill(callback)", n, g - gasleft());
        (,,, uint256 drawn1,) = pool.acquisitions(reqId);

        // keepNFT
        vm.prank(purchaser);
        g = gasleft();
        pool.keepNFT(drawn1);
        _log("keepNFT         ", n, g - gasleft());

        // acceptDepositorBid (fresh allocated listing, pool topped back to n first)
        _ensureActive(n);
        uint256 drawn2 = _drawOne(0x1234);
        vm.prank(purchaser);
        g = gasleft();
        pool.acceptDepositorBid(drawn2);
        _log("acceptDepositorBid         ", n, g - gasleft());

        // finalizeUnsettled (fresh allocated listing, after the permissionless finalize window)
        _ensureActive(n);
        uint256 drawn3 = _drawOne(0x9876);
        vm.warp(block.timestamp + pool.finalizeWindow() + 1);
        g = gasleft();
        pool.finalizeUnsettled(drawn3);
        _log("finalizeUnsettled", n, g - gasleft());

        // withdrawEarnings (whale accrued fee credit from the allocated listings above)
        vm.prank(whale);
        g = gasleft();
        pool.withdrawEarnings();
        _log("withdrawEarnings ", n, g - gasleft());

        // owner config (representative O(1) setter)
        g = gasleft();
        pool.setUint(FWAConfigKeys.SURCHARGE_BPS, 1_500);
        _log("setUint(SURCHARGE_BPS)", n, g - gasleft());
    }
}
