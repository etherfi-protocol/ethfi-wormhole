// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    NttManager,
    toWormholeFormat
} from "@wormhole-foundation/native_token_transfer/NttManager/NttManager.sol";
import {
    PausableUpgradeable
} from "@wormhole-foundation/native_token_transfer/libraries/PausableUpgradeable.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {LiveFork} from "test/LiveFork.sol";

/// @notice The LayerZero OFT replaced the Wormhole NTT bridge. These tests read live state and check
///         that the old bridge cannot move, hold or mint ETHFI on any chain.
contract NttRetiredTest is LiveFork {
    address internal user = makeAddr("user");

    function test_mainnet() public {
        _forkMainnet();
        _assertPausedAndEmpty(MAINNET_NTT_MANAGER, MAINNET_ETHFI, ARB_WORMHOLE_ID);
    }

    function test_arbitrum() public {
        _forkArbitrum();
        _assertPausedAndEmpty(ARB_NTT_MANAGER, ARB_ETHFI, MAINNET_WORMHOLE_ID);
        _assertCannotMint(ARB_NTT_MANAGER, ARB_ETHFI);
    }

    function test_base() public {
        _forkBase();
        _assertPausedAndEmpty(BASE_NTT_MANAGER, BASE_ETHFI, MAINNET_WORMHOLE_ID);
        _assertCannotMint(BASE_NTT_MANAGER, BASE_ETHFI);
    }

    function test_scroll() public {
        _forkScroll();
        _assertPausedAndEmpty(SCROLL_NTT_MANAGER, SCROLL_ETHFI, MAINNET_WORMHOLE_ID);
        _assertCannotMint(SCROLL_NTT_MANAGER, SCROLL_ETHFI);
    }

    function _assertPausedAndEmpty(
        address manager,
        address token,
        uint16 dstChain
    ) private {
        assertTrue(NttManager(manager).isPaused(), "NTT manager is not paused");
        // Below one token, so that a stray transfer to the manager does not fail the test.
        assertLt(IERC20(token).balanceOf(manager), 1 ether, "NTT manager still holds ETHFI");

        vm.prank(user);
        vm.expectRevert(PausableUpgradeable.RequireContractIsNotPaused.selector);
        NttManager(manager)
            .transfer(
                1 ether,
                dstChain,
                toWormholeFormat(user),
                toWormholeFormat(user),
                false,
                new bytes(1)
            );
    }

    function _assertCannotMint(
        address manager,
        address token
    ) private {
        vm.prank(manager);
        vm.expectRevert(abi.encodeWithSelector(EthfiL2Token.CallerNotMinter.selector, manager));
        EthfiL2Token(token).mint(user, 1 ether);
    }
}
