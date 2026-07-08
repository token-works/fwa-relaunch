// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {FWA} from "../src/FWA.sol";
import {FWAConfigKeys} from "../src/FWAConfigKeys.sol";
import {FWAWhitelist} from "../src/FWAWhitelist.sol";
import {MockERC721} from "../lib/solady/test/utils/mocks/MockERC721.sol";
import {MockVRFCoordinator} from "./FWA.t.sol";

/// @dev FWAWhitelist as FWA's WHITELIST_MANAGER: owner curation passthrough, the TTT
///      burn-to-whitelist path, and the sticky block-list. FWA runs tokenless here — the whitelist
///      surface doesn't touch FWAToken.
contract FWAWhitelistTest is Test {
    FWA pool;
    MockVRFCoordinator wrapper;
    FWAWhitelist wl;
    MockERC721 ttt; // stands in for Ten Thousand Tokens
    MockERC721 nft; // an arbitrary collection seeking whitelisting

    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 constant TTT_AMOUNT = 25;

    address burner = makeAddr("burner");
    address rando = makeAddr("rando");

    function setUp() public {
        wrapper = new MockVRFCoordinator();
        pool = new FWA(address(wrapper), 1, bytes32(0));

        ttt = new MockERC721();
        nft = new MockERC721();

        wl = new FWAWhitelist(address(pool), address(ttt), TTT_AMOUNT, address(this));
        pool.setAddr(FWAConfigKeys.WHITELIST_MANAGER, address(wl));
        // whitelistEnabled defaults to true on FWA; deposits are gated from genesis.
    }

    /// @dev Mint `count` fresh TTT NFTs to `who` and return their ids, pre-approved for `wl`.
    function _mintTTT(address who, uint256 count) internal returns (uint256[] memory ids) {
        ids = new uint256[](count);
        for (uint256 i = 0; i < count; i++) {
            uint256 id = 1000 + i;
            ttt.mint(who, id);
            ids[i] = id;
        }
        vm.prank(who);
        ttt.setApprovalForAll(address(wl), true);
    }

    function _cols(address a) internal pure returns (address[] memory cols) {
        cols = new address[](1);
        cols[0] = a;
    }

    /* --------------------------------------------------- constructor / admin */

    function test_Constructor_RejectsZeroFWA() public {
        vm.expectRevert(FWAWhitelist.ZeroAddress.selector);
        new FWAWhitelist(address(0), address(ttt), TTT_AMOUNT, address(this));
    }

    function test_OwnerPassthrough_AddsAndRemoves() public {
        wl.setCollections(_cols(address(nft)), true);
        assertTrue(pool.collectionWhitelisted(address(nft)), "owner add failed");

        wl.setCollections(_cols(address(nft)), false);
        assertFalse(pool.collectionWhitelisted(address(nft)), "owner remove failed");
    }

    function test_OwnerPassthrough_OnlyOwner() public {
        vm.prank(rando);
        vm.expectRevert(); // solady Ownable: Unauthorized
        wl.setCollections(_cols(address(nft)), true);
    }

    function test_SetTTTAmount_OnlyOwnerAndApplied() public {
        wl.setTTTAmount(3);
        assertEq(wl.TTT_AMOUNT(), 3);

        vm.prank(rando);
        vm.expectRevert();
        wl.setTTTAmount(1);
    }

    function test_SetFWA_OnlyOwnerAndNonZero() public {
        FWA fresh = new FWA(address(wrapper), 1, bytes32(0));
        wl.setFWA(address(fresh));
        assertEq(wl.fwa(), address(fresh));

        vm.expectRevert(FWAWhitelist.ZeroAddress.selector);
        wl.setFWA(address(0));

        vm.prank(rando);
        vm.expectRevert();
        wl.setFWA(address(fresh));
    }

    /* ------------------------------------------------------------- burn path */

    function test_Burn_WhitelistsCollection_AndSendsToDead() public {
        uint256[] memory ids = _mintTTT(burner, TTT_AMOUNT);

        vm.prank(burner);
        vm.expectEmit(true, true, false, true, address(wl));
        emit FWAWhitelist.BurnedForWhitelist(burner, address(nft), ids);
        wl.burnToWhitelist(address(nft), ids);

        assertTrue(pool.collectionWhitelisted(address(nft)), "collection not whitelisted");
        for (uint256 i = 0; i < ids.length; i++) {
            assertEq(ttt.ownerOf(ids[i]), DEAD, "TTT not burned to dead");
        }
    }

    function test_Burn_WrongCountReverts() public {
        uint256[] memory ids = _mintTTT(burner, TTT_AMOUNT - 1);
        vm.prank(burner);
        vm.expectRevert(FWAWhitelist.WrongBurnCount.selector);
        wl.burnToWhitelist(address(nft), ids);
    }

    function test_Burn_DuplicateIdsRevert() public {
        uint256[] memory ids = _mintTTT(burner, TTT_AMOUNT);
        ids[TTT_AMOUNT - 1] = ids[0]; // 24 uniques + 1 dupe: second transfer of ids[0] must fail
        vm.prank(burner);
        vm.expectRevert();
        wl.burnToWhitelist(address(nft), ids);
    }

    function test_Burn_UnownedTokenReverts() public {
        uint256[] memory ids = _mintTTT(burner, TTT_AMOUNT);
        ttt.mint(rando, 5000);
        ids[0] = 5000; // not the burner's
        vm.prank(burner);
        vm.expectRevert();
        wl.burnToWhitelist(address(nft), ids);
    }

    function test_Burn_ZeroCollectionReverts() public {
        uint256[] memory ids = _mintTTT(burner, TTT_AMOUNT);
        vm.prank(burner);
        vm.expectRevert(FWAWhitelist.ZeroAddress.selector);
        wl.burnToWhitelist(address(0), ids);
    }

    function test_Burn_DisabledWhenAmountZero() public {
        wl.setTTTAmount(0);
        uint256[] memory ids = new uint256[](0);
        vm.prank(burner);
        vm.expectRevert(FWAWhitelist.BurnPathDisabled.selector);
        wl.burnToWhitelist(address(nft), ids);
    }

    function test_Burn_DisabledWhenNoTTT() public {
        FWAWhitelist noTtt = new FWAWhitelist(address(pool), address(0), TTT_AMOUNT, address(this));
        uint256[] memory ids = new uint256[](TTT_AMOUNT);
        vm.prank(burner);
        vm.expectRevert(FWAWhitelist.BurnPathDisabled.selector);
        noTtt.burnToWhitelist(address(nft), ids);
    }

    /* ------------------------------------------------------------ block list */

    function test_Block_RemovesAndBarsReburn() public {
        // Burn-added...
        uint256[] memory ids = _mintTTT(burner, TTT_AMOUNT);
        vm.prank(burner);
        wl.burnToWhitelist(address(nft), ids);
        assertTrue(pool.collectionWhitelisted(address(nft)));

        // ...owner blocks: de-whitelisted on FWA AND the burn path is closed for it.
        wl.setBlocked(address(nft), true);
        assertFalse(pool.collectionWhitelisted(address(nft)), "block did not de-whitelist");

        // Fresh ids in a distinct range (the helper's 1000+i are already burned); approval-for-all
        // from the first helper call still stands.
        uint256[] memory ids2 = new uint256[](TTT_AMOUNT);
        for (uint256 i = 0; i < TTT_AMOUNT; i++) {
            uint256 id = 2000 + i;
            ttt.mint(burner, id);
            ids2[i] = id;
        }
        vm.prank(burner);
        vm.expectRevert(FWAWhitelist.CollectionBlocked.selector);
        wl.burnToWhitelist(address(nft), ids2);

        // Unblock: burnable again (but NOT auto re-whitelisted).
        wl.setBlocked(address(nft), false);
        assertFalse(pool.collectionWhitelisted(address(nft)), "unblock must not re-whitelist");
        vm.prank(burner);
        wl.burnToWhitelist(address(nft), ids2);
        assertTrue(pool.collectionWhitelisted(address(nft)));
    }

    function test_Block_OnlyOwner() public {
        vm.prank(rando);
        vm.expectRevert();
        wl.setBlocked(address(nft), true);
    }

    /* ------------------------------------------------- end-to-end deposit gate */

    function test_DepositGate_RespectsBurnWhitelisting() public {
        // Gated before.
        nft.mint(rando, 1);
        vm.deal(rando, 1 ether);
        vm.startPrank(rando);
        nft.approve(address(pool), 1);
        vm.expectRevert(FWA.CollectionNotWhitelisted.selector);
        pool.listNFT{value: 1 ether}(address(nft), 1);
        vm.stopPrank();

        // Burn-whitelist, then the same deposit goes through.
        uint256[] memory ids = _mintTTT(burner, TTT_AMOUNT);
        vm.prank(burner);
        wl.burnToWhitelist(address(nft), ids);

        vm.startPrank(rando);
        pool.listNFT{value: 1 ether}(address(nft), 1);
        vm.stopPrank();
    }
}
