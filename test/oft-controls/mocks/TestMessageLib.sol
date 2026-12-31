// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC165} from "@openzeppelin/contracts/utils/introspection/ERC165.sol";
import {
    IMessageLib,
    MessageLibType
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLib.sol";
import {
    SetConfigParam
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {Packet} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {
    MessagingFee
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    PacketV1Codec
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";

/// @notice Minimal send and receive library for unit tests. Sends charge a flat native fee. It stores
///         ULN and executor configs so the batch builder can copy them. Tests
///         verify inbound packets by calling the endpoint's verify while pranking this library.
contract TestMessageLib is ERC165 {
    uint256 public constant NATIVE_FEE = 100;

    struct UlnConfig {
        uint64 confirmations;
        uint8 requiredDVNCount;
        uint8 optionalDVNCount;
        uint8 optionalDVNThreshold;
        address[] requiredDVNs;
        address[] optionalDVNs;
    }

    struct ExecutorConfig {
        uint32 maxMessageSize;
        address executor;
    }

    mapping(address oapp => mapping(uint32 eid => UlnConfig)) private ulnConfigs;
    mapping(address oapp => mapping(uint32 eid => ExecutorConfig)) public executorConfigs;

    receive() external payable {}

    /// @dev Same config types and encoding as LayerZero's ULN libraries: 1 executor, 2 ULN.
    function setConfig(
        address oapp,
        SetConfigParam[] calldata params
    ) external {
        for (uint256 i = 0; i < params.length; i++) {
            if (params[i].configType == 1) {
                executorConfigs[oapp][params[i].eid] =
                    abi.decode(params[i].config, (ExecutorConfig));
            } else {
                ulnConfigs[oapp][params[i].eid] = abi.decode(params[i].config, (UlnConfig));
            }
        }
    }

    function getAppUlnConfig(
        address oapp,
        uint32 eid
    ) external view returns (UlnConfig memory) {
        return ulnConfigs[oapp][eid];
    }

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
