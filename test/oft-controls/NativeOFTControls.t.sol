// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {
    ICreditRedirect
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {OFTUpgradeable} from "src/OFT/OFTUpgradeable.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";

/// @notice Unit tests for the native ETHFI OFT on Optimism: the version 2 initializer and the
/// OFTControls hooks in _debit and _credit.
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
        vm.stopPrank();
        _grantControlRoles(app);
        _openLane(app, REMOTE_EID);
        _openLane(app, OTHER_EID);
        _receive(app, REMOTE_EID, remotePeer, alice, 100 ether);
    }

    function test_initializeV2_grantsOwnerAdminAndGuardianOnce() public {
        assertTrue(oft.hasRole(oft.DEFAULT_ADMIN_ROLE(), owner));
        assertFalse(oft.hasRole(oft.DEFAULT_ADMIN_ROLE(), stranger));
        assertEq(oft.getRoleAdmin(oft.PAUSER_ROLE()), oft.GUARDIAN_ROLE());
        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        oft.initializeV2();
    }

    function test_bridgeAndTransfersWork() public {
        vm.prank(alice);
        oft.transfer(bob, 1 ether);
        _send(app, alice, REMOTE_EID, 10 ether);
        assertEq(oft.balanceOf(alice), 89 ether);
        assertEq(oft.totalSupply(), 90 ether);
    }

    function test_blacklist_blocksSendAndRedirectsCredit() public {
        _setEscrow(app, escrowAddr);
        vm.prank(owner);
        oft.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.startPrank(blacklister);
        oft.setBlacklisted(_allowlistParams(alice, true));
        oft.setBlacklisted(_allowlistParams(bob, true));
        vm.stopPrank();
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            1 ether,
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Blacklist
            )
        );
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 7 ether);
        vm.expectEmit(app);
        emit ICreditRedirect.CreditRedirected(bob, escrowAddr, 7 ether);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(oft.balanceOf(escrowAddr), 7 ether);
        assertEq(oft.balanceOf(bob), 0);
    }

    function test_lanePause_everyLaneStopsTheBridge() public {
        vm.startPrank(pauser);
        oft.setLanePaused(REMOTE_EID, true);
        oft.setLanePaused(OTHER_EID, true);
        vm.stopPrank();
        _expectSendRevert(
            app,
            alice,
            OTHER_EID,
            1 ether,
            abi.encodeWithSelector(LanePause.LanePaused.selector, OTHER_EID)
        );
        _expectReceiveRevert(
            app,
            REMOTE_EID,
            remotePeer,
            bob,
            1 ether,
            abi.encodeWithSelector(LanePause.LanePaused.selector, REMOTE_EID)
        );
    }

    function test_rateLimits_applyInBothDirections() public {
        _setLimit(app, REMOTE_EID, 5 ether, 5 ether, 1 hours);
        _send(app, alice, REMOTE_EID, 5 ether);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, _rateLimitExceeded(0, 1 ether));
        _expectReceiveRevert(
            app, REMOTE_EID, remotePeer, bob, 6 ether, _rateLimitExceeded(5 ether, 6 ether)
        );
    }

    function test_channelOps_wired() public {
        uint64 next = endpoint.inboundNonce(app, REMOTE_EID, remotePeer) + 1;
        vm.prank(operator);
        oft.skip(REMOTE_EID, remotePeer, next);
        assertEq(endpoint.lazyInboundNonce(app, REMOTE_EID, remotePeer), next);
    }

    function test_guardianRevokesPauser() public {
        bytes32 pauserRole = oft.PAUSER_ROLE();
        vm.prank(guardian);
        oft.revokeRole(pauserRole, pauser);
        vm.expectRevert(_unauthorized(pauser, pauserRole));
        vm.prank(pauser);
        oft.setLanePaused(REMOTE_EID, true);
    }
}
