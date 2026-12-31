// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    SetConfigParam
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {IControlsApp} from "script/oft-controls/BatchBase.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {ControlsSetup} from "script/oft-controls/ControlsSetup.sol";
import {LaneReads} from "script/oft-controls/LaneReads.sol";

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

/// @notice Configures the new Arbitrum or Base mint-burn adapter: checks its code and owner, copies the
///         old adapter's live lanes (peers, libraries, ULN and executor configs), sets the lzReceive
///         gas and turns on the controls.
abstract contract AdapterCopy is ControlsSetup {
    uint32 internal constant CONFIG_TYPE_EXECUTOR = 1;
    uint32 internal constant CONFIG_TYPE_ULN = 2;

    function _adapterSetup(
        ChainInputs memory c
    ) internal {
        ILayerZeroEndpointV2 ep = IControlsApp(c.oldAdapter).endpoint();
        _requireNewAdapter(c, ep);
        _requireEveryLaneListed(c);
        _requireLimits(c, c.lanes);
        for (uint256 i = 0; i < c.lanes.length; i++) {
            _copyLane(c, ep, c.lanes[i]);
        }
        _raiseReceiveGas(c.safe, c.newAdapter, c.lanes);
        _configureControls(c, c.newAdapter);
    }

    /// @dev The new adapter's address on Arbitrum or Base. Reverts when the config has none.
    function _requireNewAdapterFor(
        ChainInputs memory c,
        uint32 eid
    ) internal pure returns (address adapter) {
        adapter = _newAdapterFor(c, eid);
        require(adapter != address(0), _note("config: newAdapter not set for chain", eid));
    }

    function _requireNewAdapter(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep
    ) private {
        address adapter = _requireNewAdapterFor(c, c.eid);
        _requireLocalBuild(adapter, _adapterCode(c), "newAdapter");
        require(IControlsApp(adapter).owner() == c.safe, "newAdapter: owner is not the Safe");
        (bool ok, bytes memory ret) =
            address(ep).staticcall(abi.encodeWithSignature("delegates(address)", adapter));
        require(
            ok && abi.decode(ret, (address)) == c.safe,
            "newAdapter: LayerZero delegate is not the Safe"
        );
        require(
            _hasRole(adapter, bytes32(0), c.safe)
                && _readUint(
                        adapter, abi.encodeWithSignature("getRoleMemberCount(bytes32)", bytes32(0))
                    ) == 1,
            "newAdapter: the Safe must be the only admin"
        );
    }

    /// @dev Every live lane of the old adapter must be in `lanes`. Scroll is left out on purpose: its
    ///      lanes to Arbitrum and Base close for good.
    function _requireEveryLaneListed(
        ChainInputs memory c
    ) private view {
        uint32[] memory live = LaneReads.livePeers(c.oldAdapter);
        for (uint256 i = 0; i < live.length; i++) {
            if (live[i] == SCROLL_EID) continue;
            bool listed;
            for (uint256 j = 0; j < c.lanes.length; j++) {
                if (c.lanes[j] == live[i]) listed = true;
            }
            require(listed, _note("live lane is missing from lanes in config.json:", live[i]));
        }
    }

    function _copyLane(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep,
        uint32 eid
    ) private {
        bytes32 peer = (eid == ARBITRUM_EID || eid == BASE_EID)
            ? _peerOf(_requireNewAdapterFor(c, eid))
            : IControlsApp(c.oldAdapter).peers(eid);
        require(peer != bytes32(0), _note("old adapter has no peer for lane", eid));
        if (IControlsApp(c.newAdapter).peers(eid) != peer) {
            _push(
                c.safe,
                c.newAdapter,
                abi.encodeWithSignature("setPeer(uint32,bytes32)", eid, peer),
                _note("setPeer", eid)
            );
        }

        address sendLib = _sendLibraryToCopy(c, ep, eid);
        if (
            ep.isDefaultSendLibrary(c.newAdapter, eid)
                || ep.getSendLibrary(c.newAdapter, eid) != sendLib
        ) {
            _push(
                c.safe,
                address(ep),
                abi.encodeCall(ep.setSendLibrary, (c.newAdapter, eid, sendLib)),
                _note("setSendLibrary", eid)
            );
        }
        _copyExecutorConfig(c, ep, sendLib, eid);
        _copyUlnConfig(c, ep, sendLib, eid, "send ULN config");

        (address recvLib, bool isDefault) = ep.getReceiveLibrary(c.oldAdapter, eid);
        require(!isDefault, _note("old adapter has no pinned receive library for lane", eid));
        (address current, bool newIsDefault) = ep.getReceiveLibrary(c.newAdapter, eid);
        if (newIsDefault || current != recvLib) {
            _push(
                c.safe,
                address(ep),
                abi.encodeCall(ep.setReceiveLibrary, (c.newAdapter, eid, recvLib, 0)),
                _note("setReceiveLibrary", eid)
            );
        }
        _copyUlnConfig(c, ep, recvLib, eid, "receive ULN config");
    }

    /// @dev The old adapter's pinned send library. The freeze replaces that library, so during and
    ///      after the freeze the new adapter must already have its own, and it is kept.
    function _sendLibraryToCopy(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep,
        uint32 eid
    ) private view returns (address) {
        address app = c.oldAdapter;
        if (LaneReads.sendBlocked(ep, c.oldAdapter, eid)) {
            app = c.newAdapter;
            require(
                !ep.isDefaultSendLibrary(app, eid) && !LaneReads.sendBlocked(ep, app, eid),
                _note("old adapter is frozen and newAdapter has no send library for lane", eid)
            );
        }
        require(
            !ep.isDefaultSendLibrary(app, eid),
            _note("old adapter has no pinned send library for lane", eid)
        );
        return ep.getSendLibrary(app, eid);
    }

    function _copyExecutorConfig(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep,
        address lib,
        uint32 eid
    ) private {
        (uint32 size, address executor) = IUlnConfigReader(lib).executorConfigs(c.oldAdapter, eid);
        (uint32 newSize, address newExecutor) =
            IUlnConfigReader(lib).executorConfigs(c.newAdapter, eid);
        if (size == newSize && executor == newExecutor) return;
        bytes memory config = abi.encode(ExecutorConfig(size, executor));
        _setConfig(c, ep, lib, eid, CONFIG_TYPE_EXECUTOR, config, "executor config");
    }

    function _copyUlnConfig(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep,
        address lib,
        uint32 eid,
        string memory what
    ) private {
        UlnConfig memory live = IUlnConfigReader(lib).getAppUlnConfig(c.oldAdapter, eid);
        require(live.requiredDVNCount != 0, _note("old adapter has no DVN config for lane", eid));
        bytes memory config = abi.encode(live);
        bytes memory current = abi.encode(IUlnConfigReader(lib).getAppUlnConfig(c.newAdapter, eid));
        if (keccak256(config) == keccak256(current)) return;
        _setConfig(c, ep, lib, eid, CONFIG_TYPE_ULN, config, what);
    }

    function _setConfig(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep,
        address lib,
        uint32 eid,
        uint32 configType,
        bytes memory config,
        string memory what
    ) private {
        SetConfigParam[] memory params = new SetConfigParam[](1);
        params[0] = SetConfigParam(eid, configType, config);
        _push(
            c.safe,
            address(ep),
            abi.encodeCall(ep.setConfig, (c.newAdapter, lib, params)),
            _note(what, eid)
        );
    }
}
