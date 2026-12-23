// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {
    ILayerZeroEndpointV2,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {ControlRoles} from "src/OFT/controls/ControlRoles.sol";
import {LaneRateLimiter} from "src/OFT/controls/LaneRateLimiter.sol";

interface IBlockedLibraryEndpoint {
    function blockedLibrary() external view returns (address);
}

// The ERC-7201 storage getters use assembly, which the linter reads as an external call.
// forge-lint: disable-start(reentrancy-events)
/// @title OFTControls
/// @notice Incident controls for an ETHFI OApp: lane pause, rate limits with guardian floors,
///         role-gated channel operations on the endpoint and a guardian pathway block. Every
///         control is off after an upgrade.
abstract contract OFTControls is ControlRoles, LaneRateLimiter {
    /// @notice May skip, clear and burn inbound packets.
    bytes32 public constant MESSAGE_OPERATOR_ROLE = keccak256("MESSAGE_OPERATOR_ROLE");
    /// @notice May nilify an inbound packet, which only forces DVNs to verify it again.
    bytes32 public constant NILIFIER_ROLE = keccak256("NILIFIER_ROLE");
    /// @notice May lower a lane limit down to its floor and point a pathway at the
    ///         BlockedMessageLib.
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.LanePause
    struct LanePauseStorage {
        mapping(uint32 eid => bool paused) paused;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.OFTControls.LanePause")) - 1)) &
    // ~bytes32(uint256(0xff))
    bytes32 private constant LANE_PAUSE_STORAGE_LOCATION =
        0xf5e07c24aa97361d9e28da9bb4acbbff4c757b8632cfb9a116efef5271709000;

    /// @notice Pausing this EID pauses every lane. No LayerZero endpoint uses EID 0.
    uint32 public constant ALL_LANES = 0;

    event LanePauseSet(uint32 indexed eid, bool paused);

    error LanePaused(uint32 eid);

    // ---------------------------------------------------------------------------------------------
    // Lane pause
    // ---------------------------------------------------------------------------------------------

    /// @notice Whether sends to and receipts from `eid` are paused, by its own flag or by
    ///         ALL_LANES.
    function isLanePaused(
        uint32 eid
    ) public view returns (bool) {
        LanePauseStorage storage $ = _getLanePauseStorage();
        return $.paused[eid] || $.paused[ALL_LANES];
    }

    /// @notice Pauses sends to and receipts from one peer chain, or every chain with ALL_LANES,
    ///         with PAUSER. Unpauses with UNPAUSER.
    function setLanePaused(
        uint32 eid,
        bool paused
    ) external {
        _checkControlRole(paused ? PAUSER_ROLE : UNPAUSER_ROLE);
        _getLanePauseStorage().paused[eid] = paused;
        emit LanePauseSet(eid, paused);
    }

    // ---------------------------------------------------------------------------------------------
    // Rate limits
    // ---------------------------------------------------------------------------------------------

    /// @notice Sets one lane's limit for one direction. `limit == 0` with `window == 0` removes the
    ///         limit.
    function setRateLimit(
        uint32 eid,
        bool inbound,
        uint256 limit,
        uint256 window
    ) external {
        _checkControlOwner();
        _setRateLimit(eid, inbound, limit, window);
    }

    /// @notice Sets the lowest limit the guardian can lower this lane to. Zero turns guardian
    ///         lowering off.
    function setRateLimitFloor(
        uint32 eid,
        bool inbound,
        uint256 floor
    ) external {
        _checkControlOwner();
        _setRateLimitFloor(eid, inbound, floor);
    }

    /// @notice Lowers one lane limit. Raising a limit stays with the owner.
    function lowerRateLimit(
        uint32 eid,
        bool inbound,
        uint256 newLimit
    ) external {
        _checkControlRole(GUARDIAN_ROLE);
        _lowerRateLimit(eid, inbound, newLimit);
    }

    // ---------------------------------------------------------------------------------------------
    // Channel operations on the endpoint
    // ---------------------------------------------------------------------------------------------

    /// @notice Skips the next inbound nonce from `sender` on `srcEid`.
    function skip(
        uint32 srcEid,
        bytes32 sender,
        uint64 nonce
    ) external {
        _checkControlRole(MESSAGE_OPERATOR_ROLE);
        _controlEndpoint().skip(address(this), srcEid, sender, nonce);
    }

    /// @notice Clears a verified packet without delivering it.
    function clear(
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message
    ) external {
        _checkControlRole(MESSAGE_OPERATOR_ROLE);
        _controlEndpoint().clear(address(this), origin, guid, message);
    }

    /// @notice Marks a packet as nil so it needs fresh DVN verification before it can execute.
    function nilify(
        uint32 srcEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 payloadHash
    ) external {
        _checkControlRole(NILIFIER_ROLE);
        _controlEndpoint().nilify(address(this), srcEid, sender, nonce, payloadHash);
    }

    /// @notice Deletes a verified packet at or below the lazy inbound nonce.
    function burn(
        uint32 srcEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 payloadHash
    ) external {
        _checkControlRole(MESSAGE_OPERATOR_ROLE);
        _controlEndpoint().burn(address(this), srcEid, sender, nonce, payloadHash);
    }

    // ---------------------------------------------------------------------------------------------
    // Pathway block
    // ---------------------------------------------------------------------------------------------

    /// @notice Points one direction of one pathway at the endpoint's BlockedMessageLib. An inbound
    ///         block has no grace period, so the old receive library stops verifying at once.
    ///         Packets that are already verified stay executable, so pair this with a lane pause.
    ///         Only the owner or the delegate can point the pathway back at a working library.
    ///         Reverts with the endpoint's LZ_SameValue if the pathway is already blocked.
    function blockPathway(
        uint32 eid,
        bool inbound
    ) external {
        _checkControlRole(GUARDIAN_ROLE);
        ILayerZeroEndpointV2 ep = _controlEndpoint();
        address blocked = IBlockedLibraryEndpoint(address(ep)).blockedLibrary();
        if (inbound) ep.setReceiveLibrary(address(this), eid, blocked, 0);
        else ep.setSendLibrary(address(this), eid, blocked);
    }

    // ---------------------------------------------------------------------------------------------
    // Hooks for the concrete _debit / _credit
    // ---------------------------------------------------------------------------------------------

    function _checkOutbound(
        uint32 dstEid,
        uint256 amountLD
    ) internal {
        _requireNotPausedUntil();
        if (isLanePaused(dstEid)) revert LanePaused(dstEid);
        _checkAndUpdateOutboundRateLimit(dstEid, amountLD);
    }

    function _checkInbound(
        uint32 srcEid,
        uint256 amountLD
    ) internal {
        _requireNotPausedUntil();
        if (isLanePaused(srcEid)) revert LanePaused(srcEid);
        _checkAndUpdateInboundRateLimit(srcEid, amountLD);
    }

    function _controlEndpoint() internal view virtual returns (ILayerZeroEndpointV2);

    function _getLanePauseStorage() private pure returns (LanePauseStorage storage $) {
        assembly ("memory-safe") {
            $.slot := LANE_PAUSE_STORAGE_LOCATION
        }
    }
}
// forge-lint: disable-end(reentrancy-events)
