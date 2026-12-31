// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {
    AccessControlEnumerable
} from "@openzeppelin/contracts/access/extensions/AccessControlEnumerable.sol";
import {MintBurnOFTAdapter} from "@layerzerolabs/oft-evm/contracts/MintBurnOFTAdapter.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    PauseBaseUpgradeable
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/pause/PauseBaseUpgradeable.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";

/// @title EtherfiMintBurnOFTAdapter
/// @notice A concrete MintBurnOFTAdapter for the EthfiL2Token that uses mint/burn for cross-chain transfers
/// @dev This adapter is used on L2 chains where the EthfiL2Token implements IMintableBurnable.
///      Unlike the lock/unlock OFTAdapter, this burns tokens on send and mints on receive.
///      The token and minterBurner can be the same address since EthfiL2Token implements IMintableBurnable.
contract EtherfiMintBurnOFTAdapter is
    MintBurnOFTAdapter,
    AccessControlEnumerable,
    PauseBaseUpgradeable,
    OFTControls
{
    /// @notice Initializes the EtherfiMintBurnOFTAdapter
    /// @param _token The address of the EthfiL2Token
    /// @param _minterBurner The contract implementing IMintableBurnable (can be same as _token)
    /// @param _lzEndpoint The LayerZero endpoint address
    /// @param _delegate Owner, LayerZero delegate and DEFAULT_ADMIN_ROLE holder
    constructor(
        address _token,
        IMintableBurnable _minterBurner,
        address _lzEndpoint,
        address _delegate
    ) MintBurnOFTAdapter(_token, _minterBurner, _lzEndpoint, _delegate) Ownable(_delegate) {
        _grantRole(DEFAULT_ADMIN_ROLE, _delegate);
        _setRoleAdmin(PAUSER_ROLE, GUARDIAN_ROLE);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(UNPAUSER_ROLE) {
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
        _checkOutbound(_dstEid, _from, _removeDust(_amountLD));
        return super._debit(_from, _amountLD, _minAmountLD, _dstEid);
    }

    function _credit(
        address _to,
        uint256 _amountLD,
        uint32 _srcEid
    ) internal virtual override whenNotPaused returns (uint256 amountReceivedLD) {
        address recipient = _checkInbound(_srcEid, _to, _amountLD);
        amountReceivedLD = super._credit(recipient, _amountLD, _srcEid);
        // A redirected credit counts as nothing received, so a compose message to `_to` carries 0.
        if (recipient != _to) amountReceivedLD = 0;
    }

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

    function _controlToken() internal view override returns (address) {
        return address(innerToken);
    }
}
