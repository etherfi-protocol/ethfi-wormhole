// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {OFTUpgradeable} from "src/OFT/OFTUpgradeable.sol";
import {OFTAllowlist} from "src/OFT/controls/OFTAllowlist.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {LaneRateLimiter} from "src/OFT/controls/LaneRateLimiter.sol";
import {PausableUntil} from "src/OFT/controls/PausableUntil.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";

/// @notice Unit tests for the native ETHFI OFT on Optimism: version 2 initializer, token-level
///         allowlist, recoverFunds and the OFTControls hooks in _debit and _credit.
contract NativeOFTControlsTest is ControlsTestBase {
    OFTUpgradeable internal oft;
    address internal app;

    function setUp() public {
        _deployEndpoint();
        address impl = address(new OFTUpgradeable(address(endpoint)));
        app = _proxy(
            impl,
            abi.encodeCall(OFTUpgradeable.initialize, ("ether.fi governance token", "ETHFI", owner))
        );
        oft = OFTUpgradeable(app);
        vm.prank(stranger);
        oft.initializeV2(); // anyone may call it; it only grants the owner
        vm.startPrank(owner);
        oft.setPeer(REMOTE_EID, remotePeer);
        oft.setPeer(OTHER_EID, otherPeer);
        oft.grantRole(oft.BLACKLISTER_ROLE(), blacklister);
        oft.setPauseUntilDuration(8 hours);
        vm.stopPrank();
        _grantControlRoles(app);
        _receive(app, REMOTE_EID, remotePeer, alice, 100 ether);
    }

    function test_initializeV2_grantsOwnerAdminOnce() public {
        assertTrue(oft.hasRole(oft.DEFAULT_ADMIN_ROLE(), owner));
        assertFalse(oft.hasRole(oft.DEFAULT_ADMIN_ROLE(), stranger));
        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        oft.initializeV2();
    }

    function test_defaults_bridgeAndTransfersWork() public {
        vm.prank(alice);
        oft.transfer(bob, 1 ether);
        _send(app, alice, REMOTE_EID, 10 ether);
        assertEq(oft.balanceOf(alice), 89 ether);
        assertEq(oft.totalSupply(), 90 ether);
    }

    function test_blacklist_blocksTransfersBothWays() public {
        _armBlacklist();
        vm.prank(blacklister);
        oft.setBlacklisted(_allowlistParams(alice, true));
        bytes memory err = abi.encodeWithSelector(
            IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Blacklist
        );
        vm.expectRevert(err);
        vm.prank(alice);
        oft.transfer(bob, 1 ether);
        vm.prank(bob);
        vm.expectRevert(err);
        oft.transferFrom(bob, alice, 0);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
    }

    function test_blacklist_creditMintsToEscrow() public {
        _armBlacklist();
        vm.prank(blacklister);
        oft.setBlacklisted(_allowlistParams(bob, true));
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 7 ether);
        vm.expectEmit(app);
        emit OFTAllowlist.CreditRedirected(bob, escrowAddr, 7 ether);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(oft.balanceOf(escrowAddr), 7 ether);
        assertEq(oft.balanceOf(bob), 0);
    }

    function test_recoverFunds_movesBlacklistedBalance() public {
        _armBlacklist();
        vm.prank(blacklister);
        oft.setBlacklisted(_allowlistParams(alice, true));
        vm.prank(owner);
        oft.recoverFunds(alice, escrowAddr, 60 ether);
        assertEq(oft.balanceOf(alice), 40 ether);
        assertEq(oft.balanceOf(escrowAddr), 60 ether);
    }

    function test_recoverFunds_rules() public {
        vm.expectRevert(abi.encodeWithSelector(OFTUpgradeable.CannotRecoverFrom.selector, alice));
        vm.prank(owner);
        oft.recoverFunds(alice, escrowAddr, 1 ether); // mode is Open
        _armBlacklist();
        vm.expectRevert(abi.encodeWithSelector(OFTUpgradeable.CannotRecoverFrom.selector, alice));
        vm.prank(owner);
        oft.recoverFunds(alice, escrowAddr, 1 ether); // alice is not blacklisted
        vm.prank(blacklister);
        oft.setBlacklisted(_allowlistParams(alice, true));
        vm.expectRevert(abi.encodeWithSignature("ERC20InvalidReceiver(address)", address(0)));
        vm.prank(owner);
        oft.recoverFunds(alice, address(0), 1 ether);
        vm.expectRevert(_ownableUnauthorized(blacklister));
        vm.prank(blacklister);
        oft.recoverFunds(alice, escrowAddr, 1 ether);
    }

    function test_allLanesPause_stopsEverything() public {
        uint32 allLanes = oft.ALL_LANES();
        vm.prank(pauser);
        oft.setLanePaused(allLanes, true);
        _expectSendRevert(
            app,
            alice,
            OTHER_EID,
            1 ether,
            abi.encodeWithSelector(OFTControls.LanePaused.selector, OTHER_EID)
        );
        _expectReceiveRevert(
            app,
            REMOTE_EID,
            remotePeer,
            bob,
            1 ether,
            abi.encodeWithSelector(OFTControls.LanePaused.selector, REMOTE_EID)
        );
        vm.prank(unpauser);
        oft.setLanePaused(allLanes, false);
        _send(app, alice, OTHER_EID, 1 ether);
    }

    function test_timedPause_stopsBridgeNotTransfers() public {
        vm.prank(guardian);
        oft.pauseBridgeUntil();
        bytes memory err =
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, oft.pausedUntil());
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
        vm.prank(alice);
        oft.transfer(bob, 1 ether);
    }

    function test_rateLimits_applyInBothDirections() public {
        vm.startPrank(owner);
        oft.setRateLimit(REMOTE_EID, false, 5 ether, 1 hours);
        oft.setRateLimit(REMOTE_EID, true, 5 ether, 1 hours);
        vm.stopPrank();
        _send(app, alice, REMOTE_EID, 5 ether);
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            1 ether,
            abi.encodeWithSelector(LaneRateLimiter.OutboundRateLimitExceeded.selector)
        );
        _expectReceiveRevert(
            app,
            REMOTE_EID,
            remotePeer,
            bob,
            6 ether,
            abi.encodeWithSelector(LaneRateLimiter.InboundRateLimitExceeded.selector)
        );
    }

    function test_channelOpsAndPathwayBlock_wired() public {
        uint64 next = endpoint.inboundNonce(app, REMOTE_EID, remotePeer) + 1;
        vm.prank(operator);
        oft.skip(REMOTE_EID, remotePeer, next);
        assertEq(endpoint.lazyInboundNonce(app, REMOTE_EID, remotePeer), next);
        vm.prank(guardian);
        oft.blockPathway(OTHER_EID, false);
        assertEq(endpoint.getSendLibrary(app, OTHER_EID), endpoint.blockedLibrary());
    }

    function _armBlacklist() private {
        vm.startPrank(owner);
        oft.setEscrow(escrowAddr);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
    }
}
