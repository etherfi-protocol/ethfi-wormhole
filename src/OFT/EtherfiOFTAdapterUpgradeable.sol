// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.22 <0.9.0;

import {OFTAdapterUpgradeable} from "@layerzerolabs/oft-evm-upgradeable/contracts/oft/OFTAdapterUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {AccessControlEnumerableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";

/// @title EtherfiOFTAdapterUpgradeable
/// @notice OFTAdapter uses a deployed ERC-20 token and SafeERC20 to interact with the OFTCore contract.
/// @dev This adapter enables cross-chain token transfers via LayerZero with pause functionality and role-based access control.
/// @dev PAUSER_ROLE, UNPAUSER_ROLE and the control roles are defined in OFTControls.
contract EtherfiOFTAdapterUpgradeable is OFTAdapterUpgradeable, UUPSUpgradeable, AccessControlEnumerableUpgradeable, PausableUpgradeable, OFTControls {
    /// @notice Rate-limit id for the cap on what all lanes together can unlock. Outside the uint32 EID
    /// range, and not GLOBAL_STATE_ID (0).
    uint256 public constant AGGREGATE_INBOUND_ID = 1 << 32;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(
        address _token,
        address _lzEndpoint
    ) OFTAdapterUpgradeable(_token, _lzEndpoint) {
        _disableInitializers();
    }

    /// @notice Initializes the contract with the specified owner
    /// @param _owner The address that will be granted the default admin role and ownership
    function initialize(address _owner) public initializer {
        __Ownable_init(_owner);
        __OFTAdapter_init(_owner);
        __AccessControlEnumerable_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, _owner);
    }

    /// @notice Makes GUARDIAN_ROLE the admin of PAUSER_ROLE, so a guardian can revoke a pauser.
    /// @dev Call through upgradeToAndCall, or right after initialize on a new deployment.
    function initializeV2() external reinitializer(2) {
        _setRoleAdmin(PAUSER_ROLE, GUARDIAN_ROLE);
    }

    /// @notice Internal function to handle token debits with pause check
    /// @param _from The address to debit tokens from
    /// @param _amountLD The amount to debit in local decimals
    /// @param _minAmountLD The minimum amount expected in local decimals
    /// @param _dstEid The destination endpoint ID
    /// @return amountSentLD The amount actually sent in local decimals
    /// @return amountReceivedLD The amount that will be received on the destination in local decimals
    function _debit(
        address _from,
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    ) internal virtual override whenNotPaused returns (uint256 amountSentLD, uint256 amountReceivedLD) {
        _checkOutbound(_dstEid, _from, _removeDust(_amountLD));
        return super._debit(_from, _amountLD, _minAmountLD, _dstEid);
    }

    /// @notice Internal function to handle token credits with pause check
    /// @param _to The address to credit tokens to
    /// @param _amountLD The amount to credit in local decimals
    /// @param _srcEid The source endpoint ID
    /// @return amountReceivedLD The amount actually received in local decimals
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused returns (uint256 amountReceivedLD) {
        // A transfer to address zero reverts, which would leave the message stuck in the endpoint.
        if (_to == address(0)) _to = address(0xdead);
        _inflow(AGGREGATE_INBOUND_ID, _to, _amountLD);
        address recipient = _checkInbound(_srcEid, _to, _amountLD);
        amountReceivedLD = super._credit(recipient, _amountLD, _srcEid);
        // A redirected credit counts as nothing received, so a compose message to `_to` carries 0.
        if (recipient != _to) amountReceivedLD = 0;
    }

    /// @notice Pauses the bridge, preventing debit and credit operations
    /// @dev Can only be called by accounts with the PAUSER_ROLE
    function pauseBridge() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /// @notice Unpauses the bridge, allowing debit and credit operations
    /// @dev Can only be called by accounts with the UNPAUSER_ROLE
    function unpauseBridge() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    /// @notice Authorizes contract upgrades
    /// @param _newImplementation The address of the new implementation
    /// @dev Can only be called by accounts with the DEFAULT_ADMIN_ROLE
    function _authorizeUpgrade(
        address _newImplementation
    ) internal override onlyRole(DEFAULT_ADMIN_ROLE) {}

    function _checkControlOwner() internal view override {
        _checkOwner();
    }

    function _checkControlRole(bytes32 _role) internal view override {
        _checkRole(_role);
    }

    function _controlEndpoint() internal view override returns (ILayerZeroEndpointV2) {
        return endpoint;
    }

    function _controlToken() internal view override returns (address) {
        return address(innerToken);
    }
}
