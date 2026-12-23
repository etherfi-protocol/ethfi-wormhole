// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {OFTAllowlist} from "src/OFT/controls/OFTAllowlist.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {ControlRoles} from "src/OFT/controls/ControlRoles.sol";
import {LaneRateLimiter} from "src/OFT/controls/LaneRateLimiter.sol";
import {PausableUntil} from "src/OFT/controls/PausableUntil.sol";
import {ERC20Mock} from "test/mocks/ERC20Mock.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";

/// @notice Unit tests for the Ethereum lockbox. The shared OFTControls behavior is tested here
///         once.
contract LockboxControlsTest is ControlsTestBase {
    EtherfiOFTAdapterUpgradeable internal lockbox;
    ERC20Mock internal token;
    address internal app;

    function setUp() public {
        _deployEndpoint();
        token = new ERC20Mock("ether.fi governance token", "ETHFI");
        address impl = address(new EtherfiOFTAdapterUpgradeable(address(token), address(endpoint)));
        app = _proxy(impl, abi.encodeCall(EtherfiOFTAdapterUpgradeable.initialize, (owner)));
        lockbox = EtherfiOFTAdapterUpgradeable(app);
        vm.startPrank(owner);
        lockbox.setPeer(REMOTE_EID, remotePeer);
        lockbox.setPeer(OTHER_EID, otherPeer);
        vm.stopPrank();
        _grantControlRoles(app);
        vm.startPrank(owner);
        lockbox.grantRole(lockbox.BLACKLISTER_ROLE(), blacklister);
        lockbox.grantRole(lockbox.WHITELISTER_ROLE(), whitelister);
        lockbox.setPauseUntilDuration(8 hours);
        vm.stopPrank();

        token.mint(alice, 1_000 ether);
        token.mint(app, 1_000 ether); // tokens locked by earlier sends
        vm.prank(alice);
        token.approve(app, type(uint256).max);
    }

    // ---------------------------------------------------------------------------------------------
    // Upgrade leaves behavior unchanged
    // ---------------------------------------------------------------------------------------------

    function test_defaults_everyControlOff() public {
        assertFalse(lockbox.isLanePaused(REMOTE_EID));
        assertEq(lockbox.pausedUntil(), 0);
        assertEq(uint256(lockbox.allowlistMode()), uint256(IAllowlist.AllowlistMode.Open));
        assertEq(lockbox.escrow(), address(0));
        (, uint256 available) = lockbox.availableRateLimit(REMOTE_EID, false);
        assertEq(available, type(uint256).max);
        _send(app, alice, REMOTE_EID, 10 ether);
        _receive(app, REMOTE_EID, remotePeer, bob, 10 ether);
        assertEq(token.balanceOf(bob), 10 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F1 timed pause
    // ---------------------------------------------------------------------------------------------

    function test_pauseBridgeUntil_blocksBothDirectionsAndExpires() public {
        vm.prank(guardian);
        lockbox.pauseBridgeUntil();
        uint256 until = lockbox.pausedUntil();
        assertEq(until, block.timestamp + 8 hours);
        bytes memory err = abi.encodeWithSelector(PausableUntil.ContractPausedUntil.selector, until);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
        _expectReceiveRevert(app, REMOTE_EID, remotePeer, bob, 1 ether, err);

        vm.warp(until + 1);
        _send(app, alice, REMOTE_EID, 1 ether);
        _receive(app, REMOTE_EID, remotePeer, bob, 1 ether);
    }

    function test_pauseBridgeUntil_revertsForNonHolder() public {
        vm.expectRevert(_unauthorized(stranger, lockbox.PAUSER_UNTIL_ROLE()));
        vm.prank(stranger);
        lockbox.pauseBridgeUntil();
    }

    function test_pauseBridgeUntil_revertsWithoutDuration() public {
        address impl = address(new EtherfiOFTAdapterUpgradeable(address(token), address(endpoint)));
        EtherfiOFTAdapterUpgradeable fresh = EtherfiOFTAdapterUpgradeable(
            _proxy(impl, abi.encodeCall(EtherfiOFTAdapterUpgradeable.initialize, (owner)))
        );
        bytes32 role = fresh.PAUSER_UNTIL_ROLE();
        vm.prank(owner);
        fresh.grantRole(role, guardian);
        vm.expectRevert(ControlRoles.PauseUntilDurationNotSet.selector);
        vm.prank(guardian);
        fresh.pauseBridgeUntil();
    }

    function test_pauseBridgeUntil_cooldownStopsRepeatPause() public {
        vm.prank(guardian);
        lockbox.pauseBridgeUntil();
        vm.warp(lockbox.pausedUntil() + 1);
        vm.expectRevert(PausableUntil.PauserCooldownStillActive.selector);
        vm.prank(guardian);
        lockbox.pauseBridgeUntil();
        vm.warp(block.timestamp + 1 days);
        vm.prank(guardian);
        lockbox.pauseBridgeUntil();
    }

    function test_unpauseBridgeUntil_onlyUnpauser() public {
        vm.prank(guardian);
        lockbox.pauseBridgeUntil();
        vm.expectRevert(_unauthorized(guardian, lockbox.UNPAUSER_ROLE()));
        vm.prank(guardian);
        lockbox.unpauseBridgeUntil();
        vm.prank(unpauser);
        lockbox.unpauseBridgeUntil();
        assertEq(lockbox.pausedUntil(), 0);
        vm.expectRevert(PausableUntil.ContractNotPausedUntil.selector);
        vm.prank(unpauser);
        lockbox.unpauseBridgeUntil();
    }

    function test_setPauseUntilDuration_boundsAndOwner() public {
        vm.startPrank(owner);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        lockbox.setPauseUntilDuration(8 hours - 1);
        vm.expectRevert(PausableUntil.InvalidPauseUntilDuration.selector);
        lockbox.setPauseUntilDuration(3 days + 1);
        lockbox.setPauseUntilDuration(3 days);
        vm.stopPrank();
        assertEq(lockbox.pauseUntilDuration(), 3 days);
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.setPauseUntilDuration(1 days);
    }

    // ---------------------------------------------------------------------------------------------
    // F11 UNPAUSER revokes pauser roles
    // ---------------------------------------------------------------------------------------------

    function test_revokePauser_removesBothPauseRoles() public {
        vm.startPrank(owner);
        lockbox.grantRole(lockbox.PAUSER_UNTIL_ROLE(), pauser);
        vm.stopPrank();
        vm.prank(unpauser);
        lockbox.revokePauser(pauser);
        assertFalse(lockbox.hasRole(lockbox.PAUSER_ROLE(), pauser));
        assertFalse(lockbox.hasRole(lockbox.PAUSER_UNTIL_ROLE(), pauser));
        vm.expectRevert(_unauthorized(pauser, lockbox.PAUSER_ROLE()));
        vm.prank(pauser);
        lockbox.pauseBridge();
    }

    function test_revokePauser_onlyUnpauser() public {
        vm.expectRevert(_unauthorized(pauser, lockbox.UNPAUSER_ROLE()));
        vm.prank(pauser);
        lockbox.revokePauser(guardian);
        assertTrue(lockbox.hasRole(lockbox.PAUSER_UNTIL_ROLE(), guardian));
    }

    // ---------------------------------------------------------------------------------------------
    // F2 lane pause
    // ---------------------------------------------------------------------------------------------

    function test_setLanePaused_blocksOneLaneBothDirections() public {
        vm.prank(pauser);
        lockbox.setLanePaused(REMOTE_EID, true);
        bytes memory err = abi.encodeWithSelector(OFTControls.LanePaused.selector, REMOTE_EID);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
        _expectReceiveRevert(app, REMOTE_EID, remotePeer, bob, 1 ether, err);
        _send(app, alice, OTHER_EID, 1 ether);
        _receive(app, OTHER_EID, otherPeer, bob, 1 ether);

        vm.prank(unpauser);
        lockbox.setLanePaused(REMOTE_EID, false);
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_setLanePaused_allLanes() public {
        uint32 allLanes = lockbox.ALL_LANES();
        vm.prank(pauser);
        lockbox.setLanePaused(allLanes, true);
        assertTrue(lockbox.isLanePaused(REMOTE_EID));
        assertTrue(lockbox.isLanePaused(OTHER_EID));
        _expectSendRevert(
            app,
            alice,
            OTHER_EID,
            1 ether,
            abi.encodeWithSelector(OFTControls.LanePaused.selector, OTHER_EID)
        );
    }

    function test_setLanePaused_roles() public {
        vm.expectRevert(_unauthorized(stranger, lockbox.PAUSER_ROLE()));
        vm.prank(stranger);
        lockbox.setLanePaused(REMOTE_EID, true);
        vm.prank(pauser);
        lockbox.setLanePaused(REMOTE_EID, true);
        vm.expectRevert(_unauthorized(pauser, lockbox.UNPAUSER_ROLE()));
        vm.prank(pauser);
        lockbox.setLanePaused(REMOTE_EID, false);
    }

    function test_pauseBridge_existingGlobalPauseStillWorks() public {
        vm.prank(pauser);
        lockbox.pauseBridge();
        _expectSendRevert(
            app, alice, REMOTE_EID, 1 ether, abi.encodeWithSignature("EnforcedPause()")
        );
        vm.prank(unpauser);
        lockbox.unpauseBridge();
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F3 / F4 allowlist and escrow
    // ---------------------------------------------------------------------------------------------

    function test_setAllowlistMode_needsEscrowAndOwner() public {
        vm.expectRevert(OFTAllowlist.EscrowNotSet.selector);
        vm.prank(owner);
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.expectRevert(_ownableUnauthorized(stranger));
        vm.prank(stranger);
        lockbox.setEscrow(escrowAddr);
        _armBlacklist();
        vm.expectRevert(OFTAllowlist.EscrowNotSet.selector);
        vm.prank(owner);
        lockbox.setEscrow(address(0));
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
        emit OFTAllowlist.CreditRedirected(alice, escrowAddr, 5 ether);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(escrowAddr), 5 ether);
        assertEq(token.balanceOf(alice), 1_000 ether);
    }

    function test_whitelist_onlyWhitelistedSend() public {
        vm.startPrank(owner);
        lockbox.setEscrow(escrowAddr);
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Whitelist);
        vm.stopPrank();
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
    }

    // ---------------------------------------------------------------------------------------------
    // F7 lane rate limits
    // ---------------------------------------------------------------------------------------------

    function test_outboundRateLimit_capsAndDecays() public {
        vm.prank(owner);
        lockbox.setRateLimit(REMOTE_EID, false, 10 ether, 1 hours);
        _send(app, alice, REMOTE_EID, 10 ether);
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            1 ether,
            abi.encodeWithSelector(LaneRateLimiter.OutboundRateLimitExceeded.selector)
        );
        _send(app, alice, OTHER_EID, 20 ether); // other lane has no limit
        vm.warp(block.timestamp + 30 minutes);
        _send(app, alice, REMOTE_EID, 5 ether);
    }

    function test_inboundRateLimit_capsAndMessageStaysRetryable() public {
        vm.prank(owner);
        lockbox.setRateLimit(REMOTE_EID, true, 10 ether, 1 hours);
        _receive(app, REMOTE_EID, remotePeer, bob, 10 ether);
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 4 ether);
        vm.expectRevert(LaneRateLimiter.InboundRateLimitExceeded.selector);
        endpoint.lzReceive(origin, app, guid, message, "");
        vm.warp(block.timestamp + 1 hours);
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(bob), 14 ether);
    }

    function test_rateLimit_zeroLimitClosesLane() public {
        vm.prank(owner);
        lockbox.setRateLimit(REMOTE_EID, false, 0, 1 hours);
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            1 ether,
            abi.encodeWithSelector(LaneRateLimiter.OutboundRateLimitExceeded.selector)
        );
        vm.prank(owner);
        lockbox.setRateLimit(REMOTE_EID, false, 0, 0);
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_setRateLimit_validatesAndOwnerOnly() public {
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        vm.prank(owner);
        lockbox.setRateLimit(REMOTE_EID, false, 1 ether, 0);
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.setRateLimit(REMOTE_EID, false, 1 ether, 1 hours);
    }

    // ---------------------------------------------------------------------------------------------
    // F9 guardian lowers to a floor, owner raises
    // ---------------------------------------------------------------------------------------------

    function test_lowerRateLimit_withinFloor() public {
        _limitWithFloor(100 ether, 20 ether);
        vm.prank(guardian);
        lockbox.lowerRateLimit(REMOTE_EID, false, 20 ether);
        assertEq(lockbox.rateLimit(REMOTE_EID, false).limit, 20 ether);
        assertEq(lockbox.rateLimit(REMOTE_EID, false).window, 4 hours);
        _expectSendRevert(
            app,
            alice,
            REMOTE_EID,
            21 ether,
            abi.encodeWithSelector(LaneRateLimiter.OutboundRateLimitExceeded.selector)
        );
    }

    function test_lowerRateLimit_cannotGoBelowFloorOrRaise() public {
        _limitWithFloor(100 ether, 20 ether);
        vm.startPrank(guardian);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        lockbox.lowerRateLimit(REMOTE_EID, false, 20 ether - 1);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        lockbox.lowerRateLimit(REMOTE_EID, false, 0);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        lockbox.lowerRateLimit(REMOTE_EID, false, 100 ether);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        lockbox.lowerRateLimit(REMOTE_EID, false, 150 ether);
        vm.stopPrank();
    }

    function test_lowerRateLimit_needsFloorAndRole() public {
        vm.prank(owner);
        lockbox.setRateLimit(REMOTE_EID, false, 100 ether, 4 hours);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        vm.prank(guardian);
        lockbox.lowerRateLimit(REMOTE_EID, false, 50 ether);
        _limitWithFloor(100 ether, 20 ether);
        vm.expectRevert(_unauthorized(stranger, lockbox.GUARDIAN_ROLE()));
        vm.prank(stranger);
        lockbox.lowerRateLimit(REMOTE_EID, false, 50 ether);
        vm.prank(guardian);
        lockbox.lowerRateLimit(REMOTE_EID, true, 50 ether); // inbound has its own floor
    }

    function test_setRateLimitFloor_validation() public {
        vm.startPrank(owner);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        lockbox.setRateLimitFloor(REMOTE_EID, false, 1 ether); // lane has no limit
        lockbox.setRateLimit(REMOTE_EID, false, 10 ether, 1 hours);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        lockbox.setRateLimitFloor(REMOTE_EID, false, 11 ether);
        lockbox.setRateLimitFloor(REMOTE_EID, false, 10 ether);
        vm.stopPrank();
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.setRateLimitFloor(REMOTE_EID, false, 1 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F10 aggregate inbound cap
    // ---------------------------------------------------------------------------------------------

    function test_aggregateInbound_capsAllLanesTogether() public {
        vm.startPrank(owner);
        lockbox.setRateLimit(REMOTE_EID, true, 10 ether, 1 hours);
        lockbox.setRateLimit(OTHER_EID, true, 10 ether, 1 hours);
        lockbox.setAggregateInboundRateLimit(15 ether, 1 hours);
        vm.stopPrank();
        _receive(app, REMOTE_EID, remotePeer, bob, 10 ether);
        _expectReceiveRevert(
            app,
            OTHER_EID,
            otherPeer,
            bob,
            6 ether,
            abi.encodeWithSelector(LaneRateLimiter.AggregateInboundRateLimitExceeded.selector)
        );
        _receive(app, OTHER_EID, otherPeer, bob, 5 ether);
        assertEq(lockbox.aggregateInboundRateLimit().amountInFlight, 15 ether);
    }

    function test_aggregateInbound_ownerOnly() public {
        vm.expectRevert(_ownableUnauthorized(guardian));
        vm.prank(guardian);
        lockbox.setAggregateInboundRateLimit(1 ether, 1 hours);
    }

    // ---------------------------------------------------------------------------------------------
    // F8 channel operations
    // ---------------------------------------------------------------------------------------------

    function test_skip_operatorOnly() public {
        vm.expectRevert(_unauthorized(nilifier, lockbox.MESSAGE_OPERATOR_ROLE()));
        vm.prank(nilifier);
        lockbox.skip(REMOTE_EID, remotePeer, 1);
        vm.prank(operator);
        lockbox.skip(REMOTE_EID, remotePeer, 1);
        assertEq(endpoint.lazyInboundNonce(app, REMOTE_EID, remotePeer), 1);
    }

    function test_clear_removesVerifiedPacket() public {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, REMOTE_EID, remotePeer, bob, 1 ether);
        vm.expectRevert(_unauthorized(stranger, lockbox.MESSAGE_OPERATOR_ROLE()));
        vm.prank(stranger);
        lockbox.clear(origin, guid, message);
        vm.prank(operator);
        lockbox.clear(origin, guid, message);
        bytes32 hash = endpoint.inboundPayloadHash(app, REMOTE_EID, remotePeer, origin.nonce);
        assertEq(hash, bytes32(0));
        vm.expectRevert();
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(bob), 0);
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
        vm.expectRevert();
        endpoint.lzReceive(origin, app, guid, message, "");
    }

    function test_burn_removesPacketBelowLazyNonce() public {
        (Origin memory first, bytes32 guid1, bytes memory message1) =
            _verify(app, REMOTE_EID, remotePeer, bob, 1 ether);
        (Origin memory second, bytes32 guid2, bytes memory message2) =
            _verify(app, REMOTE_EID, remotePeer, bob, 2 ether);
        // moves the lazy nonce past the first packet
        endpoint.lzReceive(second, app, guid2, message2, "");
        bytes32 hash1 = keccak256(abi.encodePacked(guid1, message1));
        vm.expectRevert(_unauthorized(nilifier, lockbox.MESSAGE_OPERATOR_ROLE()));
        vm.prank(nilifier);
        lockbox.burn(REMOTE_EID, remotePeer, first.nonce, hash1);
        vm.prank(operator);
        lockbox.burn(REMOTE_EID, remotePeer, first.nonce, hash1);
        assertEq(endpoint.inboundPayloadHash(app, REMOTE_EID, remotePeer, first.nonce), bytes32(0));
        assertEq(token.balanceOf(bob), 2 ether);
    }

    // ---------------------------------------------------------------------------------------------
    // F13 pathway block
    // ---------------------------------------------------------------------------------------------

    function test_blockPathway_outboundAndInbound() public {
        address blocked = endpoint.blockedLibrary();
        vm.startPrank(guardian);
        lockbox.blockPathway(REMOTE_EID, false);
        lockbox.blockPathway(REMOTE_EID, true);
        vm.stopPrank();
        assertEq(endpoint.getSendLibrary(app, REMOTE_EID), blocked);
        (address recv,) = endpoint.getReceiveLibrary(app, REMOTE_EID);
        assertEq(recv, blocked);
        assertFalse(endpoint.isValidReceiveLibrary(app, REMOTE_EID, address(msgLib)));
        vm.expectRevert(Errors.LZ_NotImplemented.selector);
        lockbox.quoteSend(_sendParam(REMOTE_EID, 1 ether), false);
        _send(app, alice, OTHER_EID, 1 ether);

        vm.expectRevert(Errors.LZ_SameValue.selector);
        vm.prank(guardian);
        lockbox.blockPathway(REMOTE_EID, false);

        // Only the owner or delegate restores the pathway.
        vm.startPrank(owner);
        endpoint.setSendLibrary(app, REMOTE_EID, address(msgLib));
        endpoint.setReceiveLibrary(app, REMOTE_EID, address(msgLib), 0);
        vm.stopPrank();
        _send(app, alice, REMOTE_EID, 1 ether);
    }

    function test_blockPathway_guardianOnly() public {
        vm.expectRevert(_unauthorized(pauser, lockbox.GUARDIAN_ROLE()));
        vm.prank(pauser);
        lockbox.blockPathway(REMOTE_EID, false);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _armBlacklist() private {
        vm.startPrank(owner);
        lockbox.setEscrow(escrowAddr);
        lockbox.setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.stopPrank();
    }

    function _limitWithFloor(
        uint256 limit,
        uint256 floor
    ) private {
        vm.startPrank(owner);
        lockbox.setRateLimit(REMOTE_EID, false, limit, 4 hours);
        lockbox.setRateLimitFloor(REMOTE_EID, false, floor);
        lockbox.setRateLimit(REMOTE_EID, true, limit, 4 hours);
        lockbox.setRateLimitFloor(REMOTE_EID, true, floor);
        vm.stopPrank();
    }
}
