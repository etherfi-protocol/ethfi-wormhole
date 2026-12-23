// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {
    AllowlistBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/allowlist/AllowlistBaseUpgradeable.sol";
import {ControlRoles} from "src/OFT/controls/ControlRoles.sol";

// The ERC-7201 storage getters use assembly, which the linter reads as an external call.
// forge-lint: disable-start(reentrancy-events)
/// @title OFTAllowlist
/// @notice Blacklist and whitelist (LayerZero allowlist module) plus an escrow for bridged tokens
///         whose recipient is blocked. The mode starts as Open, so nothing changes until the owner
///         arms it.
/// @dev Same rules as the weETH OFT controls: the mode cannot leave Open without an escrow, and the
///      escrow cannot be cleared while the mode is not Open.
abstract contract OFTAllowlist is ControlRoles, AllowlistBaseUpgradeable {
    bytes32 public constant BLACKLISTER_ROLE = keccak256("BLACKLISTER_ROLE");
    bytes32 public constant WHITELISTER_ROLE = keccak256("WHITELISTER_ROLE");

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.Escrow
    struct EscrowStorage {
        address escrow;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.OFTControls.Escrow")) - 1)) &
    // ~bytes32(uint256(0xff))
    bytes32 private constant ESCROW_STORAGE_LOCATION =
        0xf2658147a7b10195249e4f8aa0b3228ff5a4c05adc743b486607e14ef4c5fb00;

    event EscrowSet(address indexed escrow);
    /// @dev Same signature as the LayerZero ICreditRedirect event.
    event CreditRedirected(address indexed from, address indexed to, uint256 amountLD);

    error EscrowNotSet();

    function setAllowlistMode(
        AllowlistMode mode
    ) external {
        _checkControlOwner();
        if (mode != AllowlistMode.Open && escrow() == address(0)) revert EscrowNotSet();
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

    function escrow() public view returns (address) {
        return _getEscrowStorage().escrow;
    }

    /// @notice Sets where bridged tokens go when the recipient is blocked.
    function setEscrow(
        address newEscrow
    ) external {
        _checkControlOwner();
        if (newEscrow == address(0) && allowlistMode() != AllowlistMode.Open) {
            revert EscrowNotSet();
        }
        _getEscrowStorage().escrow = newEscrow;
        emit EscrowSet(newEscrow);
    }

    function _requireAllowlisted(
        address user
    ) internal view {
        if (!isAllowlisted(user)) revert NotAllowlisted(user, allowlistMode());
    }

    /// @dev Returns `to`, or the escrow when `to` is blocked.
    function _redirectCredit(
        address to,
        uint256 amountLD
    ) internal returns (address) {
        if (isAllowlisted(to)) return to;
        address escrow_ = escrow();
        emit CreditRedirected(to, escrow_, amountLD);
        return escrow_;
    }

    function _getEscrowStorage() private pure returns (EscrowStorage storage $) {
        assembly ("memory-safe") {
            $.slot := ESCROW_STORAGE_LOCATION
        }
    }
}
// forge-lint: disable-end(reentrancy-events)
