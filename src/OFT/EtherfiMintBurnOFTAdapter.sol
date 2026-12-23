// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    AccessControlEnumerable
} from "@openzeppelin/contracts/access/extensions/AccessControlEnumerable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {MintBurnOFTAdapter} from "@layerzerolabs/oft-evm/contracts/MintBurnOFTAdapter.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";

/// @title EtherfiMintBurnOFTAdapter
/// @notice A concrete MintBurnOFTAdapter for the EthfiL2Token that uses mint/burn for cross-chain
///         transfers
/// @dev This adapter is used on L2 chains where the EthfiL2Token implements IMintableBurnable.
///      Unlike the lock/unlock OFTAdapter, this burns tokens on send and mints on receive.
/// The token and minterBurner can be the same address since EthfiL2Token implements
/// IMintableBurnable. The adapter is not upgradeable. It carries the lane controls in OFTControls.
/// The allowlist, escrow and token pauses live on EthfiL2Token, which checks them in mint and burn.
contract EtherfiMintBurnOFTAdapter is
    MintBurnOFTAdapter,
    AccessControlEnumerable,
    Pausable,
    OFTControls
{
    /// @notice Initializes the EtherfiMintBurnOFTAdapter
    /// @param _token The address of the EthfiL2Token
    /// @param _minterBurner The contract implementing IMintableBurnable (can be same as _token)
    /// @param _lzEndpoint The LayerZero endpoint address
    /// @param _delegate The address that will own the adapter, be the LayerZero delegate and hold
    ///        DEFAULT_ADMIN_ROLE
    constructor(
        address _token,
        IMintableBurnable _minterBurner,
        address _lzEndpoint,
        address _delegate
    ) MintBurnOFTAdapter(_token, _minterBurner, _lzEndpoint, _delegate) Ownable(_delegate) {
        _grantRole(DEFAULT_ADMIN_ROLE, _delegate);
    }

    function pauseBridge() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpauseBridge() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    function _debit(
        address _from,
        uint256 _amountLD,
        uint256 _minAmountLD,
        uint32 _dstEid
    )
        internal
        virtual
        override
        whenNotPaused
        returns (uint256 amountSentLD, uint256 amountReceivedLD)
    {
        _checkOutbound(_dstEid, _amountLD);
        return super._debit(_from, _amountLD, _minAmountLD, _dstEid);
    }

    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused returns (uint256 amountReceivedLD) {
        _checkInbound(_srcEid, _amountLD);
        return super._credit(_to, _amountLD, _srcEid);
    }

    function _checkControlOwner() internal view override {
        _checkOwner();
    }

    function _checkControlRole(
        bytes32 _role
    ) internal view override {
        _checkRole(_role);
    }

    function _revokeControlRole(
        bytes32 _role,
        address _account
    ) internal override {
        _revokeRole(_role, _account);
    }

    function _controlEndpoint() internal view override returns (ILayerZeroEndpointV2) {
        return endpoint;
    }
}
