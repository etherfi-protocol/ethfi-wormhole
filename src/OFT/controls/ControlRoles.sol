// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {PausableUntil} from "src/OFT/controls/PausableUntil.sol";

/// @title ControlRoles
/// @notice Pause roles and the timed pause shared by the ETHFI OFTs and the L2 token.
/// @dev Each concrete contract maps the hooks to its own OpenZeppelin AccessControl and owner.
abstract contract ControlRoles is PausableUntil {
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 public constant UNPAUSER_ROLE = keccak256("UNPAUSER_ROLE");
    bytes32 public constant PAUSER_UNTIL_ROLE = keccak256("PAUSER_UNTIL_ROLE");

    event PauserRevoked(address indexed account);

    error PauseUntilDurationNotSet();

    /// @notice Pauses until `pauseUntilDuration` has passed. The pause ends on its own.
    function pauseBridgeUntil() external {
        _checkControlRole(PAUSER_UNTIL_ROLE);
        if (_getPausableUntilStorage().pauseUntilDuration == 0) revert PauseUntilDurationNotSet();
        _pauseUntil();
    }

    function unpauseBridgeUntil() external {
        _checkControlRole(UNPAUSER_ROLE);
        _unpauseUntil();
    }

    function setPauseUntilDuration(
        uint256 duration
    ) external {
        _checkControlOwner();
        _setPauseUntilDuration(duration);
    }

    /// @notice Lets an UNPAUSER remove both pause roles from `account`, so a stolen pauser key
    ///         cannot keep pausing until the owner acts.
    function revokePauser(
        address account
    ) external {
        _checkControlRole(UNPAUSER_ROLE);
        _revokeControlRole(PAUSER_ROLE, account);
        _revokeControlRole(PAUSER_UNTIL_ROLE, account);
        emit PauserRevoked(account);
    }

    /// @dev Reverts unless the caller is the contract owner.
    function _checkControlOwner() internal view virtual;

    /// @dev Reverts unless the caller holds `role`.
    function _checkControlRole(
        bytes32 role
    ) internal view virtual;

    /// @dev Removes `role` from `account` without an admin check.
    function _revokeControlRole(
        bytes32 role,
        address account
    ) internal virtual;
}
