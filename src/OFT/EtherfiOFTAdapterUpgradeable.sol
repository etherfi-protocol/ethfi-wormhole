// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.22 <0.9.0;

import {OFTAdapterUpgradeable} from "@layerzerolabs/oft-evm-upgradeable/contracts/oft/OFTAdapterUpgradeable.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {AccessControlEnumerableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {OFTAllowlist} from "src/OFT/controls/OFTAllowlist.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";

/// @title EtherfiOFTAdapterUpgradeable
/// @notice OFTAdapter uses a deployed ERC-20 token and SafeERC20 to interact with the OFTCore contract.
/// @dev This adapter enables cross-chain token transfers via LayerZero with pause functionality,
/// role-based access control and the incident controls in OFTControls and OFTAllowlist. It is the
/// lockbox for every ETHFI lane, so it also has an aggregate inbound rate limit across all lanes.
contract EtherfiOFTAdapterUpgradeable is
    OFTAdapterUpgradeable,
    UUPSUpgradeable,
    AccessControlEnumerableUpgradeable,
    PausableUpgradeable,
    OFTControls,
    OFTAllowlist
{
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

    /// @notice Internal function to handle token debits with pause, allowlist and rate limit checks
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
        _checkOutbound(_dstEid, _amountLD);
        _requireAllowlisted(_from);
        return super._debit(_from, _amountLD, _minAmountLD, _dstEid);
    }

    /// @notice Internal function to handle token credits with pause and rate limit checks
    /// @dev A blocked recipient's tokens go to the escrow, so the message still executes.
    /// @param _to The address to credit tokens to
    /// @param _amountLD The amount to credit in local decimals
    /// @param _srcEid The source endpoint ID
    /// @return amountReceivedLD The amount `_to` received: zero when the credit went to the escrow
    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused returns (uint256 amountReceivedLD) {
        _checkInbound(_srcEid, _amountLD);
        _checkAndUpdateAggregateInboundRateLimit(_amountLD);
        address recipient = _redirectCredit(_to, _amountLD);
        super._credit(recipient, _amountLD, _srcEid);
        return recipient == _to ? _amountLD : 0;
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

    /// @notice Caps what all lanes together can unlock in one window. Every peer uses the same DVN
    /// set, so per-lane limits alone add up across lanes.
    /// @dev `window == 0` with `limit == 0` removes the cap.
    function setAggregateInboundRateLimit(uint256 _limit, uint256 _window) external onlyOwner {
        _setAggregateInboundRateLimit(_limit, _window);
    }

    function aggregateInboundRateLimit() external view returns (RateLimit memory) {
        return _aggregateInboundRateLimit();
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

    function _revokeControlRole(bytes32 _role, address _account) internal override {
        _revokeRole(_role, _account);
    }

    function _controlEndpoint() internal view override returns (ILayerZeroEndpointV2) {
        return endpoint;
    }
}
