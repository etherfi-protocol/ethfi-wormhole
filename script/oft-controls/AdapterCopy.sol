// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/console.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    SetConfigParam
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {
    EnforcedOptionParam
} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppOptionsType3.sol";
import {BatchBase, IControlsApp} from "script/oft-controls/BatchBase.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";

interface IUlnConfigReader {
    function getAppUlnConfig(
        address oapp,
        uint32 eid
    ) external view returns (UlnConfig memory);
    function executorConfigs(
        address oapp,
        uint32 eid
    ) external view returns (uint32, address);
}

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

/// @notice Copies the live lanes of the old Arbitrum or Base mint-burn adapter to the new one: peers,
///         libraries, ULN and executor configs, enforced options.
abstract contract AdapterCopy is BatchBase {
    uint32 internal constant CONFIG_TYPE_EXECUTOR = 1;
    uint32 internal constant CONFIG_TYPE_ULN = 2;

    function _copyLane(
        ChainInputs memory c,
        uint32 eid
    ) internal {
        bytes32 peer = (eid == ARBITRUM_EID || eid == BASE_EID)
            ? bytes32(uint256(uint160(_newAdapterFor(c, eid))))
            : IControlsApp(c.oldAdapter).peers(eid);
        if (peer == bytes32(0)) {
            console.log("SKIP lane %s: no peer (new adapter for that chain not set)", eid);
            return;
        }
        if (IControlsApp(c.newAdapter).peers(eid) != peer) {
            _push(
                c.newAdapter,
                abi.encodeWithSignature("setPeer(uint32,bytes32)", eid, peer),
                _note("setPeer", eid)
            );
        }
        ILayerZeroEndpointV2 ep = IControlsApp(c.oldAdapter).endpoint();
        address sendLib = ep.getSendLibrary(c.oldAdapter, eid);
        if (!ep.isDefaultSendLibrary(c.oldAdapter, eid)) {
            if (
                ep.isDefaultSendLibrary(c.newAdapter, eid)
                    || ep.getSendLibrary(c.newAdapter, eid) != sendLib
            ) {
                _push(
                    address(ep),
                    abi.encodeCall(ep.setSendLibrary, (c.newAdapter, eid, sendLib)),
                    _note("setSendLibrary", eid)
                );
            }
        }
        _copyExecutorConfig(ep, c, sendLib, eid);
        _copyUlnConfig(ep, c, sendLib, eid, "send ULN config");
        (address recvLib, bool isDefault) = ep.getReceiveLibrary(c.oldAdapter, eid);
        if (!isDefault) {
            (address current, bool newIsDefault) = ep.getReceiveLibrary(c.newAdapter, eid);
            if (newIsDefault || current != recvLib) {
                _push(
                    address(ep),
                    abi.encodeCall(ep.setReceiveLibrary, (c.newAdapter, eid, recvLib, 0)),
                    _note("setReceiveLibrary", eid)
                );
            }
        }
        _copyUlnConfig(ep, c, recvLib, eid, "receive ULN config");
    }

    function _copyExecutorConfig(
        ILayerZeroEndpointV2 ep,
        ChainInputs memory c,
        address lib,
        uint32 eid
    ) internal {
        (uint32 size, address executor) = IUlnConfigReader(lib).executorConfigs(c.oldAdapter, eid);
        (uint32 newSize, address newExecutor) =
            IUlnConfigReader(lib).executorConfigs(c.newAdapter, eid);
        if (size == newSize && executor == newExecutor) return;
        bytes memory config = abi.encode(ExecutorConfig(size, executor));
        _setConfig(ep, c.newAdapter, lib, eid, CONFIG_TYPE_EXECUTOR, config, "executor config");
    }

    function _copyUlnConfig(
        ILayerZeroEndpointV2 ep,
        ChainInputs memory c,
        address lib,
        uint32 eid,
        string memory what
    ) internal {
        bytes memory config = abi.encode(IUlnConfigReader(lib).getAppUlnConfig(c.oldAdapter, eid));
        if (
            keccak256(config)
                == keccak256(abi.encode(IUlnConfigReader(lib).getAppUlnConfig(c.newAdapter, eid)))
        ) {
            return;
        }
        _setConfig(ep, c.newAdapter, lib, eid, CONFIG_TYPE_ULN, config, what);
    }

    function _setConfig(
        ILayerZeroEndpointV2 ep,
        address app,
        address lib,
        uint32 eid,
        uint32 configType,
        bytes memory config,
        string memory what
    ) internal {
        SetConfigParam[] memory params = new SetConfigParam[](1);
        params[0] = SetConfigParam(eid, configType, config);
        _push(address(ep), abi.encodeCall(ep.setConfig, (app, lib, params)), _note(what, eid));
    }

    function _copyEnforcedOptions(
        ChainInputs memory c
    ) internal {
        EnforcedOptionParam[] memory tmp = new EnforcedOptionParam[](c.lanes.length * 2);
        uint256 n;
        for (uint256 i = 0; i < c.lanes.length; i++) {
            for (uint16 msgType = 1; msgType <= 2; msgType++) {
                bytes memory options =
                    IControlsApp(c.oldAdapter).enforcedOptions(c.lanes[i], msgType);
                if (
                    keccak256(options)
                        == keccak256(
                            IControlsApp(c.newAdapter).enforcedOptions(c.lanes[i], msgType)
                        )
                ) {
                    continue;
                }
                tmp[n++] = EnforcedOptionParam(c.lanes[i], msgType, options);
            }
        }
        if (n == 0) return;
        EnforcedOptionParam[] memory params = new EnforcedOptionParam[](n);
        for (uint256 i = 0; i < n; i++) {
            params[i] = tmp[i];
        }
        _push(
            c.newAdapter,
            abi.encodeWithSignature("setEnforcedOptions((uint32,uint16,bytes)[])", params),
            "setEnforcedOptions copied from the old adapter"
        );
    }

    function _requireNotFrozen(
        ChainInputs memory c
    ) internal view {
        ILayerZeroEndpointV2 ep = IControlsApp(c.oldAdapter).endpoint();
        address blocked = _blockedLibrary(ep);
        for (uint256 i = 0; i < c.lanes.length; i++) {
            require(
                ep.getSendLibrary(c.oldAdapter, c.lanes[i]) != blocked,
                "old adapter is frozen: its send library can no longer be copied"
            );
        }
    }
}
