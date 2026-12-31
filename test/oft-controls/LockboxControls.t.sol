// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {MessagingFee, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {
    ICreditRedirect
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {ERC20Mock} from "test/mocks/ERC20Mock.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";
import {PooledComposer} from "test/oft-controls/mocks/PooledComposer.sol";

/// @notice Unit tests for the Ethereum lockbox. The shared OFTControls wiring is tested here once.
contract LockboxControlsTest is ControlsTestBase {
    EtherfiOFTAdapterUpgradeable internal lockbox;
    ERC20Mock internal token;
    address internal app;
    uint256 internal aggregateId;

    function setUp() public {
        _deployEndpoint();
        token = new ERC20Mock("ether.fi governance token", "ETHFI");
        address impl = address(new EtherfiOFTAdapterUpgradeable(address(token), address(endpoint)));
        app = _proxy(impl, abi.encodeCall(EtherfiOFTAdapterUpgradeable.initialize, (owner)));
        lockbox = EtherfiOFTAdapterUpgradeable(app);
        lockbox.initializeV2();
        aggregateId = lockbox.AGGREGATE_INBOUND_ID();
        vm.startPrank(owner);
        lockbox.setPeer(REMOTE_EID, remotePeer);
        lockbox.setPeer(OTHER_EID, otherPeer);
        vm.stopPrank();
        _grantControlRoles(app);
        _openLane(app, REMOTE_EID);
        _openLane(app, OTHER_EID);
        _openLane(app, aggregateId);

        token.mint(alice, 1000 ether);
        token.mint(app, 1000 ether);
        vm.prank(alice);
        token.approve(app, type(uint256).max);
    }

    // ---------------------------------------------------------------------------------------------
    // Rate-limit defaults: an unconfigured id is closed in LayerZero 4.0.27
    // ---------------------------------------------------------------------------------------------

    function test_unconfiguredLane_isClosedBothWays() public {
        uint32 newEid = 4;
        vm.prank(owner);
        lockbox.setPeer(newEid, remotePeer);
        endpoint.setDefaultSendLibrary(newEid, address(msgLib));
        endpoint.setDefaultReceiveLibrary(newEid, address(msgLib), 0);
        _expectSendRevert(app, alice, newEid, 1 ether, _rateLimitExceeded(0, 1 ether));
        _expectReceiveRevert(app, newEid, remotePeer, bob, 1 ether, _rateLimitExceeded(0, 1 ether));
    }

    function test_unconfiguredAggregate_blocksEveryInbound() public {
        IRateLimiter.SetRateLimitConfigParam[] memory params =
            new IRateLimiter.SetRateLimitConfigParam[](1);
        params[0].id = aggregateId; // active = false: back to "no config"
        vm.prank(owner);
        lockbox.setRateLimitConfigs(params);
        _expectReceiveRevert(
            app, REMOTE_EID, remotePeer, bob, 1 ether, _rateLimitExceeded(0, 1 ether)
        );
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_openLanes_bridgeWorks() public {
        _send(app, alice, REMOTE_EID, 10 ether);
        _receive(app, REMOTE_EID, remotePeer, bob, 10 ether);
        assertEq(token.balanceOf(bob), 10 ether);
        assertEq(uint256(lockbox.allowlistMode()), uint256(IAllowlist.AllowlistMode.Open));
    }

    function test_receive_zeroRecipientGoesToDeadAddress() public {
        uint256 locked = token.balanceOf(app);
        _receive(app, REMOTE_EID, remotePeer, address(0), 5 ether);
        assertEq(token.balanceOf(address(0xdead)), 5 ether);
        assertEq(token.balanceOf(app), locked - 5 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // Global pause (existing OZ Pausable) and F2 lane pause
    // ---------------------------------------------------------------------------------------------

    function test_pauseBridge_existingGlobalPause() public {
        vm.prank(pauser);
        lockbox.pauseBridge();
        _expectSendRevert(
            app, alice, REMOTE_EID, 1 ether, abi.encodeWithSignature("EnforcedPause()")
        );
        vm.prank(unpauser);
        lockbox.unpauseBridge();
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_setLanePaused_blocksOneLaneBothDirections() public {
        vm.prank(pauser);
        lockbox.setLanePaused(REMOTE_EID, true);
        bytes memory err = abi.encodeWithSelector(LanePause.LanePaused.selector, REMOTE_EID);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
        _expectReceiveRevert(app, REMOTE_EID, remotePeer, bob, 1 ether, err);
        _send(app, alice, OTHER_EID, 1 ether);
        _receive(app, OTHER_EID, otherPeer, bob, 1 ether);
        vm.prank(unpauser);
        lockbox.setLanePaused(REMOTE_EID, false);
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_setLanePaused_roles() public {
        vm.expectRevert(_unauthorized(stranger, lockbox.PAUSER_ROLE()));
        vm.prank(stranger);
        lockbox.setLanePaused(REMOTE_EID, true);
        vm.expectRevert(_unauthorized(pauser, lockbox.UNPAUSER_ROLE()));
        vm.prank(pauser);
        lockbox.setLanePaused(REMOTE_EID, false);
    }

    function test_setLanePaused_repeatChangesNothing() public {
        vm.startPrank(pauser);
        lockbox.setLanePaused(REMOTE_EID, true);
        vm.recordLogs();
        lockbox.setLanePaused(REMOTE_EID, true);
        vm.stopPrank();
        vm.prank(unpauser);
        lockbox.setLanePaused(OTHER_EID, false);
        assertEq(vm.getRecordedLogs().length, 0, "a repeat emits no event");
        assertTrue(lockbox.isLanePaused(REMOTE_EID));
        assertFalse(lockbox.isLanePaused(OTHER_EID));
        // The role check runs first, also for a repeat.
        vm.expectRevert(_unauthorized(stranger, lockbox.PAUSER_ROLE()));
        vm.prank(stranger);
        lockbox.setLanePaused(REMOTE_EID, true);
    }

    function test_setLanePaused_zeroPausesEveryLane() public {
        _checkAllLanesPause(app);
    }

    // ---------------------------------------------------------------------------------------------
    // F3 allowlist and F4 credit redirect
    // ---------------------------------------------------------------------------------------------

    function test_setAllowlistMode_needsEscrow() public {
        vm.expectRevert(OFTControls.EscrowNotSet.selector);
        vm.prank(owner);
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        _armBlacklist();
        vm.expectRevert(OFTControls.EscrowNotSet.selector);
        vm.prank(owner);
        lockbox.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(0), address(0))
        );
    }

    function test_setCreditRedirectConfig_rules() public {
        vm.expectRevert(ICreditRedirect.InvalidCreditRedirectConfig.selector);
        vm.prank(owner);
        lockbox.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(0), escrowAddr)
        );
        vm.expectRevert(_ownableUnauthorized(stranger));
        vm.prank(stranger);
        lockbox.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(app, escrowAddr));
    }

    function test_setCreditRedirectConfig_rejectsOwnAddressAndToken() public {
        address[2] memory bad = [app, address(token)];
        for (uint256 i = 0; i < bad.length; i++) {
            vm.expectRevert(OFTControls.InvalidEscrow.selector);
            vm.prank(owner);
            lockbox.setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(app, bad[i]));
        }
    }

    function test_redirectedCompose_reportsZeroReceived() public {
        PooledComposer composer = new PooledComposer(token);
        token.mint(address(composer), 100 ether);
        _checkRedirectedCompose(app, token, composer);
    }

    function test_blacklist_blocksSenderAndRedirectsCredit() public {
        _armBlacklist();
        vm.prank(blacklister);
        lockbox.setBlacklisted(_allowlistParams(alice, true));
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
            _verify(app, REMOTE_EID, remotePeer, alice, 5 ether);
        vm.expectEmit(app);
        emit ICreditRedirect.CreditRedirected(alice, escrowAddr, 5 ether);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(escrowAddr), 5 ether);
        assertEq(token.balanceOf(alice), 1000 ether);
    }

    function test_creditRedirect_usesOwnAllowlistNotConfiguredAddress() public {
        vm.startPrank(owner);
        lockbox.setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(0xdead), escrowAddr)
        );
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
        _receive(app, REMOTE_EID, remotePeer, bob, 1 ether); // no call to 0xdead
        assertEq(token.balanceOf(bob), 1 ether);
    }

    function test_whitelist_onlyWhitelistedSend() public {
        _setEscrow(app, escrowAddr);
        vm.prank(owner);
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            1 ether,
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, alice, IAllowlist.AllowlistMode.Whitelist
            )
        );
        vm.prank(whitelister);
        lockbox.setWhitelisted(_allowlistParams(alice, true));
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_allowlistRoles() public {
        vm.expectRevert(_unauthorized(whitelister, lockbox.BLACKLISTER_ROLE()));
        vm.prank(whitelister);
        lockbox.setBlacklisted(_allowlistParams(alice, true));
        vm.expectRevert(_unauthorized(blacklister, lockbox.WHITELISTER_ROLE()));
        vm.prank(blacklister);
        lockbox.setWhitelisted(_allowlistParams(alice, true));
        vm.expectRevert(_ownableUnauthorized(blacklister));
        vm.prank(blacklister);
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
    }

    // ---------------------------------------------------------------------------------------------
    // F7 lane rate limits and F10 aggregate inbound cap
    // ---------------------------------------------------------------------------------------------

    function test_laneLimit_capsAndDecays() public {
        _setLimit(app, REMOTE_EID, 10 ether, 10 ether, 1 hours);
        _send(app, alice, REMOTE_EID, 10 ether);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, _rateLimitExceeded(0, 1 ether));
        _send(app, alice, OTHER_EID, 20 ether); // other lane is open
        vm.warp(block.timestamp + 30 minutes);
        _send(app, alice, REMOTE_EID, 5 ether);
    }

    /// @dev The dust below the shared decimals stays with the sender, so it does not use the limit.
    function test_laneLimit_countsAmountWithoutDust() public {
        _setLimit(app, REMOTE_EID, 10 ether, 10 ether, 1 hours);
        SendParam memory param = _sendParam(REMOTE_EID, 10 ether + 1);
        param.minAmountLD = 10 ether;
        vm.deal(alice, 100);
        vm.prank(alice);
        lockbox.send{value: 100}(param, MessagingFee(100, 0), alice);
        assertEq(token.balanceOf(alice), 990 ether);
        (uint256 used,,,) = lockbox.getRateLimitUsages(REMOTE_EID);
        assertEq(used, 10 ether);
    }

    function test_laneLimit_inboundMessageStaysRetryable() public {
        _setLimit(app, REMOTE_EID, 10 ether, 10 ether, 1 hours);
        _receive(app, REMOTE_EID, remotePeer, bob, 10 ether);
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 4 ether);
        vm.expectRevert(_rateLimitExceeded(0, 4 ether));
        endpoint.lzReceive(origin, app, guid, message, "");
        vm.warp(block.timestamp + 1 hours);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(bob), 14 ether);
    }

    function test_laneLimit_changeSettlesUsageFirst() public {
        _checkLimitChangeSettlesUsage(app);
    }

    function test_laneLimit_zeroLimitClosesLane() public {
        _setLimit(app, REMOTE_EID, 0, 0, 1 hours);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, _rateLimitExceeded(0, 1 ether));
    }

    function test_rateLimitSetters_ownerOnly() public {
        IRateLimiter.SetRateLimitConfigParam[] memory params =
            new IRateLimiter.SetRateLimitConfigParam[](0);
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.setRateLimitConfigs(params);
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.checkpointRateLimits(new uint256[](0));
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.setRateLimitStates(new IRateLimiter.SetRateLimitStateParam[](0));
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.setRateLimitAddressExemptions(
            new IRateLimiter.SetRateLimitAddressExemptionParam[](0)
        );
    }

    function test_globalState_rejected() public {
        vm.expectRevert(OFTControls.GlobalStateNotSupported.selector);
        vm.prank(owner);
        lockbox.setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(true, false));
        vm.prank(owner);
        lockbox.setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(false, true)); // disable all
        _setLimit(app, REMOTE_EID, 0, 0, 1 hours);
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_aggregate_capsAllLanesTogether() public {
        _setLimit(app, REMOTE_EID, 10 ether, 10 ether, 1 hours);
        _setLimit(app, OTHER_EID, 10 ether, 10 ether, 1 hours);
        _setLimit(app, aggregateId, 0, 15 ether, 1 hours);
        _receive(app, REMOTE_EID, remotePeer, bob, 10 ether);
        _expectReceiveRevert(
            app, OTHER_EID, otherPeer, bob, 6 ether, _rateLimitExceeded(5 ether, 6 ether)
        );
        _receive(app, OTHER_EID, otherPeer, bob, 5 ether);
        (,, uint256 inboundUsage,) = lockbox.getRateLimitUsages(aggregateId);
        assertEq(inboundUsage, 15 ether);
    }

    function test_aggregate_independentOfDefaultId() public {
        _setLimit(app, aggregateId, 0, 5 ether, 1 hours);
        _setLimit(app, 0, 100 ether, 100 ether, 1 hours); // GLOBAL_STATE_ID config does not leak
        _expectReceiveRevert(
            app, REMOTE_EID, remotePeer, bob, 6 ether, _rateLimitExceeded(5 ether, 6 ether)
        );
        assertEq(lockbox.rateLimits(aggregateId).inboundLimit, 5 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F8 channel operations
    // ---------------------------------------------------------------------------------------------

    function test_clear_removesVerifiedPacket() public {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 1 ether);
        vm.expectRevert(_unauthorized(stranger, lockbox.MESSAGE_OPERATOR_ROLE()));
        vm.prank(stranger);
        lockbox.clear(origin, guid, message);
        vm.prank(operator);
        lockbox.clear(origin, guid, message);
        assertEq(endpoint.inboundPayloadHash(app, REMOTE_EID, remotePeer, origin.nonce), bytes32(0));
        vm.expectRevert();
        endpoint.lzReceive(origin, app, guid, message, "");
    }

    function test_nilify_nilifierOnly() public {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 1 ether);
        bytes32 hash = keccak256(abi.encodePacked(guid, message));
        vm.expectRevert(_unauthorized(operator, lockbox.NILIFIER_ROLE()));
        vm.prank(operator);
        lockbox.nilify(REMOTE_EID, remotePeer, origin.nonce, hash);
        vm.prank(nilifier);
        lockbox.nilify(REMOTE_EID, remotePeer, origin.nonce, hash);
        assertEq(
            endpoint.inboundPayloadHash(app, REMOTE_EID, remotePeer, origin.nonce),
            bytes32(type(uint256).max)
        );
    }

    function test_burn_removesPacketBelowLazyNonce() public {
        (Origin memory first, bytes32 guid1, bytes memory message1) =
            _verify(app, REMOTE_EID, remotePeer, bob, 1 ether);
        (Origin memory second, bytes32 guid2, bytes memory message2) =
            _verify(app, REMOTE_EID, remotePeer, bob, 2 ether);
        // Executing the second packet moves the lazy nonce past the first.
        endpoint.lzReceive(second, app, guid2, message2, "");
        bytes32 hash1 = keccak256(abi.encodePacked(guid1, message1));
        vm.expectRevert(_unauthorized(nilifier, lockbox.MESSAGE_OPERATOR_ROLE()));
        vm.prank(nilifier);
        lockbox.burn(REMOTE_EID, remotePeer, first.nonce, hash1);
        vm.prank(operator);
        lockbox.burn(REMOTE_EID, remotePeer, first.nonce, hash1);
        assertEq(endpoint.inboundPayloadHash(app, REMOTE_EID, remotePeer, first.nonce), bytes32(0));
    }

    // ---------------------------------------------------------------------------------------------
    // F11 guardian revokes a pauser with standard revokeRole
    // ---------------------------------------------------------------------------------------------

    function test_guardianRevokesPauser() public {
        bytes32 pauserRole = lockbox.PAUSER_ROLE();
        assertEq(lockbox.getRoleAdmin(pauserRole), lockbox.GUARDIAN_ROLE());
        vm.prank(guardian);
        lockbox.revokeRole(pauserRole, pauser);
        vm.expectRevert(_unauthorized(pauser, pauserRole));
        vm.prank(pauser);
        lockbox.pauseBridge();
    }

    function test_onlyGuardianAdministersPauser() public {
        bytes32 pauserRole = lockbox.PAUSER_ROLE();
        bytes32 guardianRole = lockbox.GUARDIAN_ROLE();
        vm.expectRevert(_unauthorized(unpauser, guardianRole));
        vm.prank(unpauser);
        lockbox.revokeRole(pauserRole, pauser);
        vm.expectRevert(_unauthorized(owner, guardianRole)); // DEFAULT_ADMIN needs GUARDIAN too
        vm.prank(owner);
        lockbox.grantRole(pauserRole, stranger);
    }

    function test_initializeV2_runsOnce() public {
        assertEq(lockbox.getRoleAdmin(lockbox.PAUSER_ROLE()), lockbox.GUARDIAN_ROLE());
        vm.expectRevert(abi.encodeWithSignature("InvalidInitialization()"));
        lockbox.initializeV2();
    }

    function _armBlacklist() private {
        _setEscrow(app, escrowAddr);
        vm.prank(owner);
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
    }
}
