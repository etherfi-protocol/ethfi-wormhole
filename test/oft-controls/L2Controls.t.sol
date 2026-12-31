// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {IPause} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IPause.sol";
import {
    ICreditRedirect
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";
import {PooledComposer} from "test/oft-controls/mocks/PooledComposer.sol";

/// @notice Unit tests for an L2 chain: the new mint-burn adapter carries the controls; EthfiL2Token
/// keeps its own pause on mint and burn and gets GUARDIAN_ROLE as PAUSER_ROLE's admin.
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
        token.initializeV3();
        adapter = new EtherfiMintBurnOFTAdapter(
            address(token), IMintableBurnable(address(token)), address(endpoint), owner
        );
        app = address(adapter);
        vm.startPrank(owner);
        token.setMinter(app);
        adapter.setPeer(REMOTE_EID, remotePeer);
        adapter.setPeer(OTHER_EID, otherPeer);
        token.grantRole(token.GUARDIAN_ROLE(), guardian);
        token.grantRole(token.UNPAUSER_ROLE(), unpauser);
        vm.stopPrank();
        bytes32 tokenPauser = token.PAUSER_ROLE();
        vm.prank(guardian);
        token.grantRole(tokenPauser, pauser);
        _grantControlRoles(app);
        _openLane(app, REMOTE_EID);
        _openLane(app, OTHER_EID);
        _receive(app, REMOTE_EID, remotePeer, alice, 100 ether);
    }

    function test_adapter_ownerAdminDelegateAndGuardian() public view {
        assertEq(adapter.owner(), owner);
        assertTrue(adapter.hasRole(adapter.DEFAULT_ADMIN_ROLE(), owner));
        assertEq(adapter.getRoleAdmin(adapter.PAUSER_ROLE()), adapter.GUARDIAN_ROLE());
        assertEq(endpoint.delegates(app), owner);
    }

    function test_sendBurnsAndReceiveMints() public {
        _send(app, alice, REMOTE_EID, 10 ether);
        assertEq(token.balanceOf(alice), 90 ether);
        assertEq(token.totalSupply(), 90 ether);
    }

    // F12: the token's existing pause still gates mint and burn.

    function test_tokenPause_gatesMintAndBurn() public {
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(abi.encodeWithSignature("EnforcedPause()"));
        vm.prank(app);
        token.mint(alice, 1 ether);
        _expectReceiveRevert(
            app, REMOTE_EID, remotePeer, bob, 1 ether, abi.encodeWithSignature("EnforcedPause()")
        );
        _expectSendRevert(
            app, alice, REMOTE_EID, 1 ether, abi.encodeWithSignature("EnforcedPause()")
        );
    }

    function test_tokenGuardianRevokesPauser() public {
        bytes32 pauserRole = token.PAUSER_ROLE();
        assertEq(token.getRoleAdmin(pauserRole), token.GUARDIAN_ROLE());
        vm.prank(guardian);
        token.revokeRole(pauserRole, pauser);
        vm.expectRevert(_unauthorized(pauser, pauserRole));
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        token.initializeV3();
    }

    // Adapter controls

    function test_adapterGlobalPause() public {
        vm.prank(pauser);
        adapter.pause();
        _expectSendRevert(
            app, alice, OTHER_EID, 1 ether, abi.encodeWithSelector(IPause.Paused.selector)
        );
        _expectReceiveRevert(
            app,
            REMOTE_EID,
            remotePeer,
            bob,
            1 ether,
            abi.encodeWithSelector(IPause.Paused.selector)
        );
        vm.expectRevert(_unauthorized(pauser, adapter.UNPAUSER_ROLE()));
        vm.prank(pauser);
        adapter.unpause();
        vm.prank(unpauser);
        adapter.unpause();
        _send(app, alice, OTHER_EID, 1 ether);
    }

    function test_adapterLanePause() public {
        vm.prank(pauser);
        adapter.setLanePaused(REMOTE_EID, true);
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            1 ether,
            abi.encodeWithSelector(LanePause.LanePaused.selector, REMOTE_EID)
        );
        _send(app, alice, OTHER_EID, 1 ether);
    }

    function test_adapterSetLanePaused_zeroPausesEveryLane() public {
        _checkAllLanesPause(app);
    }

    function test_adapterEscrow_rejectsOwnAddressAndToken() public {
        address[2] memory bad = [app, address(token)];
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(OFTControls.InvalidEscrow.selector);
            vm.prank(owner);
            adapter.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(app, bad[i]));
        }
    }

    function test_adapterRedirectedCompose_reportsZeroReceived() public {
        PooledComposer composer = new PooledComposer(token);
        vm.prank(alice);
        token.transfer(address(composer), 50 ether);
        _checkRedirectedCompose(app, token, composer);
    }

    function test_adapterBlacklist_blocksSendAndRedirectsMint() public {
        _setEscrow(app, escrowAddr);
        vm.prank(owner);
        adapter.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.startPrank(blacklister);
        adapter.setBlacklisted(_allowlistParams(alice, true));
        adapter.setBlacklisted(_allowlistParams(bob, true));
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
            _verify(app, REMOTE_EID, remotePeer, bob, 3 ether);
        vm.expectEmit(app);
        emit ICreditRedirect.CreditRedirected(bob, escrowAddr, 3 ether);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(escrowAddr), 3 ether);
        assertEq(token.balanceOf(bob), 0);
    }

    function test_adapterRateLimits() public {
        _setLimit(app, REMOTE_EID, 50 ether, 10 ether, 1 hours);
        _expectReceiveRevert(
            app, REMOTE_EID, remotePeer, bob, 11 ether, _rateLimitExceeded(10 ether, 11 ether)
        );
        _send(app, alice, REMOTE_EID, 50 ether);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, _rateLimitExceeded(0, 1 ether));
    }

    function test_adapterChannelOps() public {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 1 ether);
        vm.prank(nilifier);
        adapter.nilify(
            REMOTE_EID, remotePeer, origin.nonce, keccak256(abi.encodePacked(guid, message))
        );
        assertEq(
            endpoint.inboundPayloadHash(app, REMOTE_EID, remotePeer, origin.nonce),
            bytes32(type(uint256).max)
        );
    }

    function test_adapterLaneLimit_changeSettlesUsageFirst() public {
        _checkLimitChangeSettlesUsage(app);
    }
}
