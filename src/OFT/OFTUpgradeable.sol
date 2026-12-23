// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OFTUpgradeable as OFTUpgradeableBase} from "@layerzerolabs/oft-evm-upgradeable/contracts/oft/OFTUpgradeable.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {
    ERC20Upgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {OFTAllowlist} from "src/OFT/controls/OFTAllowlist.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";

/// @title OFTUpgradeable
/// @notice Native ETHFI OFT (Optimism) with role-based access control and the incident controls in
/// OFTControls and OFTAllowlist. A blocked address cannot send or receive transfers, and the
/// owner can move its balance out with `recoverFunds`.
/// @dev There is no OpenZeppelin Pausable here: it does not fit under the 24,576 byte limit. PAUSER
/// stops every lane with `setLanePaused(ALL_LANES, true)`, and PAUSER_UNTIL stops everything for a
/// bounded time.
contract OFTUpgradeable is
    OFTUpgradeableBase,
    UUPSUpgradeable,
    AccessControlUpgradeable,
    OFTControls,
    OFTAllowlist
{
    event FundsRecovered(address indexed from, address indexed to, uint256 amount);

    error CannotRecoverFrom(address from);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(address _lzEndpoint) OFTUpgradeableBase(_lzEndpoint) {
        _disableInitializers();
    }

    function initialize(string memory _name, string memory _symbol, address _owner) public initializer {
        __OFT_init(_name, _symbol, _owner);
        __Ownable_init(_owner);
    }

    /// @notice Adds AccessControl to an OFT initialized with version 1.
    /// @dev Call through upgradeToAndCall, or right after initialize on a new deployment. Grants
    /// DEFAULT_ADMIN_ROLE to the current owner.
    function initializeV2() external reinitializer(2) {
        __AccessControl_init();
        _grantRole(DEFAULT_ADMIN_ROLE, owner());
    }

    /// @notice Moves tokens out of a blacklisted address. Only works in Blacklist mode.
    function recoverFunds(address _from, address _to, uint256 _amount) external onlyOwner {
        if (allowlistMode() != AllowlistMode.Blacklist || !isBlacklisted(_from)) {
            revert CannotRecoverFrom(_from);
        }
        if (_to == address(0)) revert ERC20InvalidReceiver(address(0));
        ERC20Upgradeable._update(_from, _to, _amount);
        // forge-lint: disable-next-line(reentrancy-events) storage getters use assembly, no external call
        emit FundsRecovered(_from, _to, _amount);
    }

    function _debit(
        address _from,
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    ) internal virtual override returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        _checkOutbound(_dstEid, _amountLD);
        _requireAllowlisted(_from);
        return super._debit(_from, _amountLD, _minAmountLD, _dstEid);
    }

    /// @dev A blocked recipient's tokens are minted to the escrow, so the message still executes.
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override returns (uint256 amountReceivedLD) {
        _checkInbound(_srcEid, _amountLD);
        address recipient = _redirectCredit(_to, _amountLD);
        super._credit(recipient, _amountLD, _srcEid);
        return recipient == _to ? _amountLD : 0;
    }

    /// @dev Transfers need both sides allowlisted. _credit and _debit check mints and burns.
    function _update(address _from, address _to, uint256 _value) internal virtual override {
        if (_from != address(0) && _to != address(0)) {
            _requireAllowlisted(_from);
            _requireAllowlisted(_to);
        }
        super._update(_from, _to, _value);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    function _checkControlOwner() internal view override {
        _checkOwner();
    }

    function _checkControlRole(bytes32 _role) internal view override {
        _checkRole(_role);
    }

    function _revokeControlRole(bytes32 _role, address _account) internal override {
        _revokeRole(_role, _account);
    }

    function _controlEndpoint() internal view override returns (ILayerZeroEndpointV2) {
        return endpoint;
    }
}
