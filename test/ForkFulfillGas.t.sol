// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FWA} from "../src/FWA.sol";

/// @dev One-off diagnostic: fork Sepolia and execute the real, still-pending VRF callback (req2)
///      against live state to measure the TRUE on-chain fulfill gas — including cold-storage /
///      zero->nonzero SSTORE costs that the in-memory unit benchmarks warm away. Run:
///        forge test --match-path test/ForkFulfillGas.t.sol -vv --fork-url sepolia
contract ForkFulfillGas is Test {
    address constant POOL = 0xD2a35213Ee05ff30acA4315c4ecDA21Cd06B651C;
    address constant WRAPPER = 0x195f15F2d49d693cE265b4fB0fdDbE15b1850Cc1;
    // req2: acquisitions key + the VRF word the wrapper delivered (from the failed fulfillment trace).
    uint256 constant REQ_ID = 0x26c8783c50f68b948fabf43ef03bfb426fde540e96dcbde0b618601c4470a22f;
    uint256 constant WORD = 11953952599932474479984132740971942105430353897188692598117838218856170504213;

    function test_RealFulfillGas() public {
        // Skip unless explicitly forked (no-op in the normal suite).
        if (block.chainid != 11155111) {
            emit log("not forked to Sepolia; skipping");
            return;
        }
        uint256[] memory words = new uint256[](1);
        words[0] = WORD;

        vm.prank(WRAPPER);
        uint256 g = gasleft();
        FWA(POOL).rawFulfillRandomWords(REQ_ID, words);
        uint256 used = g - gasleft();
        emit log_named_uint("REAL on-chain fulfill callback gas", used);
    }
}
