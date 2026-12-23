// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {OFTAllowlist} from "src/OFT/controls/OFTAllowlist.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {LaneRateLimiter} from "src/OFT/controls/LaneRateLimiter.sol";
import {PausableUntil} from "src/OFT/controls/PausableUntil.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";

/// @notice Unit tests for an L2 chain: EthfiL2Token holds the allowlist, escrow and timed mint
///         pause; the mint-burn adapter holds the lane controls.
contract L2ControlsTest is ControlsTestBase {
    EthfiL2Token internal token;
    EtherfiMintBurnOFTAdapter internal adapter;
    address internal app;

    function setUp() public {
        _deployEndpoint();
        address impl = address(new EthfiL2Token());
        token = EthfiL2Token(
            _proxy(impl, abi.encodeCall(EthfiL2Token.initialize, ("ether.fi", "ETHFI", owner)))
        );
        token.initializeV2();
        adapter = new EtherfiMintBurnOFTAdapter(
            address(token), IMintableBurnable(address(token)), address(endpoint), owner
        );
        app = address(adapter);
        vm.startPrank(owner);
        token.setMinter(app);
        adapter.setPeer(REMOTE_EID, remotePeer);
        adapter.setPeer(OTHER_EID, otherPeer);
        adapter.setPauseUntilDuration(8 hours);
        token.setPauseUntilDuration(8 hours);
        token.grantRole(token.PAUSER_ROLE(), pauser);
        token.grantRole(token.UNPAUSER_ROLE(), unpauser);
        token.grantRole(token.PAUSER_UNTIL_ROLE(), guardian);
        token.grantRole(token.BLACKLISTER_ROLE(), blacklister);
        vm.stopPrank();
        _grantControlRoles(app);
        _receive(app, REMOTE_EID, remotePeer, alice, 100 ether);
    }

    function test_adapter_ownerIsAdminAndDelegate() public view {
        assertEq(adapter.owner(), owner);
        assertTrue(adapter.hasRole(adapter.DEFAULT_ADMIN_ROLE(), owner));
        assertEq(endpoint.delegates(app), owner);
        assertFalse(adapter.approvalRequired());
    }

    function test_defaults_sendBurnsAndReceiveMints() public {
        _send(app, alice, REMOTE_EID, 10 ether);
        assertEq(token.balanceOf(alice), 90 ether);
        assertEq(token.totalSupply(), 90 ether);
    }

    // F12: the token's own pauses gate mint and burn

    function test_tokenTimedPause_gatesMintAndBurn() public {
        vm.prank(guardian);
        token.pauseBridgeUntil();
        bytes memory err =
            abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, token.pausedUntil());
        vm.expectRevert(err);
        vm.prank(app);
        token.mint(alice, 1 ether);
        vm.expectRevert(err);
        vm.prank(app);
        token.burn(alice, 1 ether);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
        vm.prank(alice);
        token.transfer(bob, 1 ether); // transfers keep working

        vm.warp(token.pausedUntil() + 1);
        vm.prank(app);
        token.mint(alice, 1 ether);
    }

    function test_tokenGlobalPause_gatesMintAndBurn() public {
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(abi.encodeWithSignature("EnforcedPause()"));
        vm.prank(app);
        token.mint(alice, 1 ether);
        _expectReceiveRevert(
            app, REMOTE_EID, remotePeer, bob, 1 ether, abi.encodeWithSignature("EnforcedPause()")
        );
    }

    function test_tokenRevokePauser() public {
        vm.prank(unpauser);
        token.revokePauser(guardian);
        assertFalse(token.hasRole(token.PAUSER_UNTIL_ROLE(), guardian));
        vm.expectRevert(_unauthorized(guardian, token.UNPAUSER_ROLE()));
        vm.prank(guardian);
        token.revokePauser(pauser);
    }

    // F3 / F4 / F5 on the token

    function test_tokenBlacklist_blocksTransfersAndBridgeSend() public {
        _armBlacklist();
        vm.prank(blacklister);
        token.setBlacklisted(_allowlistParams(alice, true));
        bytes memory err = abi.encodeWithSelector(
            IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Blacklist
        );
        vm.expectRevert(err);
        vm.prank(alice);
        token.transfer(bob, 1 ether);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
    }

    function test_tokenBlacklist_bridgeCreditGoesToEscrow() public {
        _armBlacklist();
        vm.prank(blacklister);
        token.setBlacklisted(_allowlistParams(bob, true));
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 3 ether);
        vm.expectEmit(address(token));
        emit OFTAllowlist.CreditRedirected(bob, escrowAddr, 3 ether);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(escrowAddr), 3 ether);
        assertEq(token.balanceOf(bob), 0);
    }

    function test_tokenRecoverFunds() public {
        _armBlacklist();
        vm.prank(blacklister);
        token.setBlacklisted(_allowlistParams(alice, true));
        vm.expectRevert(_ownableUnauthorized(blacklister));
        vm.prank(blacklister);
        token.recoverFunds(alice, escrowAddr, 1 ether);
        vm.prank(owner);
        token.recoverFunds(alice, escrowAddr, 100 ether);
        assertEq(token.balanceOf(escrowAddr), 100 ether);
        vm.expectRevert(abi.encodeWithSelector(EthfiL2Token.CannotRecoverFrom.selector, bob));
        vm.prank(owner);
        token.recoverFunds(bob, escrowAddr, 0);
    }

    // Lane controls on the adapter

    function test_adapterLanePauseAndGlobalPause() public {
        vm.prank(pauser);
        adapter.setLanePaused(REMOTE_EID, true);
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            1 ether,
            abi.encodeWithSelector(OFTControls.LanePaused.selector, REMOTE_EID)
        );
        _send(app, alice, OTHER_EID, 1 ether);
        vm.prank(pauser);
        adapter.pauseBridge();
        _expectSendRevert(
            app, alice, OTHER_EID, 1 ether, abi.encodeWithSignature("EnforcedPause()")
        );
        vm.expectRevert(_unauthorized(pauser, adapter.UNPAUSER_ROLE()));
        vm.prank(pauser);
        adapter.unpauseBridge();
    }

    function test_adapterTimedPause() public {
        vm.prank(guardian);
        adapter.pauseBridgeUntil();
        _expectReceiveRevert(
            app,
            REMOTE_EID,
            remotePeer,
            bob,
            1 ether,
            abi.encodeWithSelector(
                PausableUntil.ContractPausedUntil.selector, adapter.pausedUntil()
            )
        );
    }

    function test_adapterRateLimitsAndGuardianFloor() public {
        vm.startPrank(owner);
        adapter.setRateLimit(REMOTE_EID, true, 50 ether, 1 hours);
        adapter.setRateLimitFloor(REMOTE_EID, true, 10 ether);
        vm.stopPrank();
        vm.prank(guardian);
        adapter.lowerRateLimit(REMOTE_EID, true, 10 ether);
        _expectReceiveRevert(
            app,
            REMOTE_EID,
            remotePeer,
            bob,
            11 ether,
            abi.encodeWithSelector(LaneRateLimiter.InboundRateLimitExceeded.selector)
        );
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        vm.prank(guardian);
        adapter.lowerRateLimit(REMOTE_EID, true, 9 ether);
    }

    function test_adapterChannelOpsAndPathwayBlock() public {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 1 ether);
        vm.prank(nilifier);
        adapter.nilify(
            REMOTE_EID, remotePeer, origin.nonce, keccak256(abi.encodePacked(guid, message))
        );
        vm.prank(guardian);
        adapter.blockPathway(REMOTE_EID, true);
        (address recv,) = endpoint.getReceiveLibrary(app, REMOTE_EID);
        assertEq(recv, endpoint.blockedLibrary());
    }

    function _armBlacklist() private {
        vm.startPrank(owner);
        token.setEscrow(escrowAddr);
        token.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
    }
}
