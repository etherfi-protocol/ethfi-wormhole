// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {
    OFTUpgradeable as OFTUpgradeableBase
} from "@layerzerolabs/oft-evm-upgradeable/contracts/oft/OFTUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    AccessControlUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";

/// @dev No global pause: LayerZero PauseBaseUpgradeable does not fit under 24,576 bytes here. PAUSER
/// pauses each peer lane with `setLanePaused`.
contract OFTUpgradeable is
    OFTUpgradeableBase,
    UUPSUpgradeable,
    AccessControlUpgradeable,
    OFTControls
{
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(
        address _lzEndpoint
    ) OFTUpgradeableBase(_lzEndpoint) {
        _disableInitializers();
    }

    function initialize(
        string memory _name,
        string memory _symbol,
        address _owner
    ) public initializer {
        __OFT_init(_name, _symbol, _owner);
        __Ownable_init(_owner);
    }

    /// @notice Adds AccessControl to an OFT initialized with version 1: the owner becomes the default
    /// admin, and GUARDIAN_ROLE becomes the admin of PAUSER_ROLE.
    /// @dev Call through upgradeToAndCall, or right after initialize on a new deployment.
    function initializeV2() external reinitializer(2) {
        _grantRole(DEFAULT_ADMIN_ROLE, owner());
        _setRoleAdmin(PAUSER_ROLE, GUARDIAN_ROLE);
    }

    function _debit(
        address _from,
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    ) internal virtual override returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        _checkOutbound(_dstEid, _from, _amountLD);
        return super._debit(_from, _amountLD, _minAmountLD, _dstEid);
    }

    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override returns (uint256 amountReceivedLD) {
        return super._credit(_checkInbound(_srcEid, _to, _amountLD), _amountLD, _srcEid);
    }

    function _authorizeUpgrade(
        address
    ) internal override onlyOwner {}

    function _checkControlOwner() internal view override {
        _checkOwner();
    }

    function _checkControlRole(
        bytes32 _role
    ) internal view override {
        _checkRole(_role);
    }

    function _controlEndpoint() internal view override returns (ILayerZeroEndpointV2) {
        return endpoint;
    }
}
