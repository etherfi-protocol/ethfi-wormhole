// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {
    IMessageLib,
    MessageLibType
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLib.sol";
import {Packet} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {
    MessagingFee
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    PacketV1Codec
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";

/// @notice Minimal send and receive library for unit tests. Sends charge a flat native fee. Tests
///         verify inbound packets by calling the endpoint's verify while pranking this library.
contract TestMessageLib is ERC165 {
    uint256 public constant NATIVE_FEE = 100;

    receive() external payable {}

    function supportsInterface(
        bytes4 interfaceId
    ) public view override returns (bool) {
        return interfaceId == type(IMessageLib).interfaceId || super.supportsInterface(interfaceId);
    }

    function send(
        Packet calldata packet,
        bytes calldata,
        bool
    ) external pure returns (MessagingFee memory, bytes memory) {
        return (MessagingFee(NATIVE_FEE, 0), PacketV1Codec.encode(packet));
    }

    function quote(
        Packet calldata,
        bytes calldata,
        bool
    ) external pure returns (MessagingFee memory) {
        return MessagingFee(NATIVE_FEE, 0);
    }

    function isSupportedEid(
        uint32
    ) external pure returns (bool) {
        return true;
    }

    function messageLibType() external pure returns (MessageLibType) {
        return MessageLibType.SendAndReceive;
    }

    function version() external pure returns (uint64, uint8, uint8) {
        return (1, 0, 2);
    }
}
