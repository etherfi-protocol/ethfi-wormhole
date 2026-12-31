// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {
    ILayerZeroEndpointV2,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    AllowlistBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/allowlist/AllowlistBaseUpgradeable.sol";
import {
    CreditRedirectBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/credit-redirect/CreditRedirectBaseUpgradeable.sol";
import {
    RateLimiterBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/RateLimiterBaseUpgradeable.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";

/// @title OFTControls
/// @notice Wires the LayerZero 4.0.27 allowlist, credit-redirect and rate-limiter modules into an ETHFI
/// OApp behind the contract's own OpenZeppelin roles, plus the shared LanePause module and role-gated
/// pass-throughs to the endpoint's clear, nilify and burn.
/// @dev Rate limits use the peer EID as the id. An id with no config is closed, so the upgrade batch sets
/// every peered lane in the same transaction as the upgrade.
abstract contract OFTControls is
    AllowlistBaseUpgradeable,
    CreditRedirectBaseUpgradeable,
    RateLimiterBaseUpgradeable,
    LanePause
{
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");
    bytes32 public constant BLACKLISTER_ROLE = keccak256("BLACKLISTER_ROLE");
    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");
    bytes32 public constant MESSAGE_OPERATOR_ROLE = keccak256("MESSAGE_OPERATOR_ROLE");
    bytes32 public constant NILIFIER_ROLE = keccak256("NILIFIER_ROLE");
    /// @notice Admin of PAUSER_ROLE, so it can revoke a compromised pauser with `revokeRole`.
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    /// @dev Lane id that pauses the whole bridge. No LayerZero endpoint has EID 0.
    uint32 internal constant ALL_LANES = 0;

    error EscrowNotSet();
    error InvalidEscrow();
    error GlobalStateNotSupported();

    constructor() RateLimiterBaseUpgradeable(0) {}

    // ---------------------------------------------------------------------------------------------
    // Wiring: role-gated wrappers around the LayerZero module setters
    // ---------------------------------------------------------------------------------------------

    /// @notice Leaving Open needs an escrow, so a credit to a blocked recipient never reaches it.
    function setAllowlistMode(
        AllowlistMode mode
    ) external {
        _checkControlOwner();
        if (mode != AllowlistMode.Open && creditRedirectConfig().escrow == address(0)) {
            revert EscrowNotSet();
        }
        _setAllowlistMode(mode);
    }

    function setBlacklisted(
        SetAllowlistParam[] calldata params
    ) external {
        _checkControlRole(BLACKLISTER_ROLE);
        _setBlacklisted(params);
    }

    function setWhitelisted(
        SetAllowlistParam[] calldata params
    ) external {
        _checkControlRole(WHITELISTER_ROLE);
        _setWhitelisted(params);
    }

    /// @notice Sets the escrow. `allowlist` must be nonzero with the escrow; this contract always checks
    /// its own allowlist. The escrow cannot be cleared while the mode is not Open, and cannot be this
    /// contract or the token it bridges.
    function setCreditRedirectConfig(
        CreditRedirectConfig calldata config
    ) external {
        _checkControlOwner();
        if (config.escrow == address(0) && allowlistMode() != AllowlistMode.Open) {
            revert EscrowNotSet();
        }
        if (config.escrow == address(this) || config.escrow == _controlToken()) {
            revert InvalidEscrow();
        }
        _setCreditRedirectConfig(config);
    }

    /// @notice Settles each id's usage at its old rate before the new limit and window apply.
    function setRateLimitConfigs(
        SetRateLimitConfigParam[] calldata params
    ) external {
        _checkControlOwner();
        for (uint256 i = 0; i < params.length; ++i) {
            _checkpointRateLimit(params[i].id);
        }
        _setRateLimitConfigs(params);
    }

    function checkpointRateLimits(
        uint256[] calldata ids
    ) external {
        _checkControlOwner();
        _checkpointRateLimits(ids);
    }

    function setRateLimitStates(
        SetRateLimitStateParam[] calldata params
    ) external {
        _checkControlOwner();
        _setRateLimitStates(params);
    }

    function setRateLimitAddressExemptions(
        SetRateLimitAddressExemptionParam[] calldata params
    ) external {
        _checkControlOwner();
        _setRateLimitAddressExemptions(params);
    }

    /// @notice Global state would make every id, the lockbox aggregate id included, share one bucket.
    function setRateLimitGlobalConfig(
        RateLimitGlobalConfig memory config
    ) external {
        _checkControlOwner();
        if (config.useGlobalState) revert GlobalStateNotSupported();
        _setRateLimitGlobalConfig(config);
    }

    /// @notice Pauses sends to and receipts from one peer chain with PAUSER, unpauses with UNPAUSER.
    /// `eid` 0 (ALL_LANES) stops every lane. A lane that is already in the requested state is left
    /// alone, so one call of a prepared batch never reverts the others.
    function setLanePaused(
        uint32 eid,
        bool paused
    ) external {
        _checkControlRole(paused ? PAUSER_ROLE : UNPAUSER_ROLE);
        if (isLanePaused(eid) != paused) _setLanePaused(eid, paused);
    }

    // ---------------------------------------------------------------------------------------------
    // Custom: endpoint channel pass-throughs
    // ---------------------------------------------------------------------------------------------

    function clear(
        Origin calldata origin,
        bytes32 guid,
        bytes calldata message
    ) external {
        _checkControlRole(MESSAGE_OPERATOR_ROLE);
        _controlEndpoint().clear(address(this), origin, guid, message);
    }

    function nilify(
        uint32 srcEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 payloadHash
    ) external {
        _checkControlRole(NILIFIER_ROLE);
        _controlEndpoint().nilify(address(this), srcEid, sender, nonce, payloadHash);
    }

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
    // Hooks for the concrete _debit / _credit
    // ---------------------------------------------------------------------------------------------

    /// @param amountLD The amount after dust removal, which is what leaves.
    function _checkOutbound(
        uint32 dstEid,
        address from,
        uint256 amountLD
    ) internal {
        _requireNotPaused(dstEid);
        if (!isAllowlisted(from)) revert NotAllowlisted(from, allowlistMode());
        _outflow(dstEid, from, amountLD);
    }

    /// @return recipient `to`, or the escrow when `to` is blocked.
    function _checkInbound(
        uint32 srcEid,
        address to,
        uint256 amountLD
    ) internal returns (address) {
        _requireNotPaused(srcEid);
        _inflow(srcEid, to, amountLD);
        return _redirectCredit(to, amountLD);
    }

    function _requireNotPaused(
        uint32 eid
    ) private view {
        _requireLaneNotPaused(ALL_LANES);
        _requireLaneNotPaused(eid);
    }

    /// @dev Credit redirect reads this contract's own allowlist, never an external one.
    function _isAllowlisted(
        address user
    ) internal view override returns (bool) {
        return isAllowlisted(user);
    }

    function _checkControlOwner() internal view virtual;

    function _checkControlRole(
        bytes32 role
    ) internal view virtual;

    function _controlEndpoint() internal view virtual returns (ILayerZeroEndpointV2);

    function _controlToken() internal view virtual returns (address);
}
