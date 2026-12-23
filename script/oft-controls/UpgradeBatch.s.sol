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
import {GnosisHelpers} from "script/utils/GnosisHelpers.sol";
import {
    ChainInputs,
    ControlsConfig,
    LaneLimit,
    RoleHolders
} from "script/oft-controls/ControlsConfig.sol";

interface IControlsApp {
    function peers(
        uint32 eid
    ) external view returns (bytes32);
    function enforcedOptions(
        uint32 eid,
        uint16 msgType
    ) external view returns (bytes memory);
    function endpoint() external view returns (ILayerZeroEndpointV2);
    function minter() external view returns (address);
}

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

struct RateLimitView {
    uint256 amountInFlight;
    uint256 lastUpdated;
    uint256 limit;
    uint256 window;
    uint256 floor;
}

/// @notice Builds the Safe batches for the ETHFI OFT controls rollout from live state. Every call
///         is checked against the chain first and only emitted when it changes something. Undecided
///         config values (empty in script/oft-controls/config.json) are skipped and logged.
///
/// Phases, in order, each run on its chain once the previous phase has executed everywhere:
/// - upgrade: upgrade the lockbox, the OP OFT and the L2 tokens; configure their controls; on
///   Arbitrum and Base also configure the new mint-burn adapter as a copy of the old one's lanes
///   (peers, libraries, ULN and executor configs, enforced options) plus its controls. Nothing
///   moves to the new adapter yet.
/// - freeze: stop every send into or out of the old L2 adapters. Ethereum and Optimism close the
///   outbound limit to Arbitrum and Base; Arbitrum and Base point the old adapter's send libraries
///   at the endpoint's BlockedMessageLib (the Safe is the old adapter's delegate). Inbound delivery
///   stays open so in-flight messages land. Run CheckDrain.s.sol until every pathway is empty
///   before the next phase.
/// - switch: make the new adapter the token minter on Arbitrum and Base; on Ethereum and Optimism
///   repoint the Arbitrum and Base peers at the new adapters and restore the outbound limit from
///   the config.
///
/// PHASE=upgrade TARGET_CHAIN=ethereum forge script script/oft-controls/UpgradeBatch.s.sol
/// --rpc-url <rpc>
///
/// Writes output/oft-controls/<chain>-<phase>.json for the Safe Transaction Builder. No
/// --broadcast.
contract UpgradeBatch is ControlsConfig, GnosisHelpers {
    struct Call {
        address target;
        bytes data;
        string note;
    }

    uint32 internal constant SCROLL_EID = 30214;
    uint32 internal constant CONFIG_TYPE_EXECUTOR = 1;
    uint32 internal constant CONFIG_TYPE_ULN = 2;
    /// @dev A one-second window with a zero limit: the lane is closed, and restoring it is one
    ///      call.
    uint256 internal constant CLOSED_WINDOW = 1;
    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    Call[] internal calls;

    function run() external {
        string memory phase = vm.envString("PHASE");
        string memory json = vm.readFile(vm.envOr("OFT_CONTROLS_CONFIG", DEFAULT_CONFIG));
        ChainInputs memory c = _loadChain(json, vm.envString("TARGET_CHAIN"));
        require(block.chainid == c.chainId, "RPC chain id does not match TARGET_CHAIN");
        Call[] memory out = build(phase, c);
        if (out.length == 0) {
            console.log("Nothing to change for %s %s", c.name, phase);
            return;
        }
        vm.createDir("output/oft-controls", true);
        _write(string.concat("output/oft-controls/", c.name, "-", phase, ".json"), c, out);
    }

    /// @notice Returns the calls for one phase on the current fork. Public so fork tests run the
    ///         same code.
    function build(
        string memory phase,
        ChainInputs memory c
    ) public returns (Call[] memory out) {
        delete calls;
        bytes32 p = keccak256(bytes(phase));
        if (p == keccak256("upgrade")) _buildUpgrade(c);
        else if (p == keccak256("freeze")) _buildFreeze(c);
        else if (p == keccak256("switch")) _buildSwitch(c);
        else revert("PHASE must be upgrade, freeze or switch");
        out = new Call[](calls.length);
        for (uint256 i = 0; i < calls.length; i++) {
            out[i] = calls[i];
            console.log("  %s: %s", i + 1, calls[i].note);
        }
    }

    // ---------------------------------------------------------------------------------------------
    // upgrade
    // ---------------------------------------------------------------------------------------------

    function _buildUpgrade(
        ChainInputs memory c
    ) internal {
        if (c.token != address(0)) {
            _upgradeProxy(c.token, c.implementation, "");
            _tokenControls(c);
            _adapterSetup(c);
            return;
        }
        bytes memory init;
        if (c.eid == OPTIMISM_EID && !_hasRole(c.oapp, bytes32(0), c.safe)) {
            init = abi.encodeWithSignature("initializeV2()");
        }
        _upgradeProxy(c.oapp, c.implementation, init);
        _grantRoles(c.oapp, c.roles, true, true);
        _pauseDuration(c.oapp, c.pauseUntilDuration);
        _escrow(c.oapp, c.escrow);
        _rateLimits(c.oapp, c.rateLimits);
        if (c.eid == ETHEREUM_EID) _aggregate(c);
        _allowlistMode(c.oapp, c.allowlistMode);
    }

    function _tokenControls(
        ChainInputs memory c
    ) internal {
        _grantRoles(c.token, c.roles, true, false);
        _pauseDuration(c.token, c.pauseUntilDuration);
        _escrow(c.token, c.escrow);
        _allowlistMode(c.token, c.allowlistMode);
    }

    function _adapterSetup(
        ChainInputs memory c
    ) internal {
        if (c.newAdapter == address(0)) {
            console.log("SKIP new adapter: newAdapter not set for %s", c.name);
            return;
        }
        require(
            address(IControlsApp(c.newAdapter).endpoint())
                == address(IControlsApp(c.oldAdapter).endpoint()),
            "endpoint mismatch"
        );
        _requireNotFrozen(c);
        for (uint256 i = 0; i < c.lanes.length; i++) {
            _copyLane(c, c.lanes[i]);
        }
        _copyEnforcedOptions(c);
        _grantRoles(c.newAdapter, c.roles, false, true);
        _pauseDuration(c.newAdapter, c.pauseUntilDuration);
        _rateLimits(c.newAdapter, c.rateLimits);
    }

    /// @dev Peer, libraries and raw (app-level) ULN and executor configs for one lane.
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

    // ---------------------------------------------------------------------------------------------
    // freeze
    // ---------------------------------------------------------------------------------------------

    function _buildFreeze(
        ChainInputs memory c
    ) internal {
        if (c.token != address(0)) {
            _freezeOldAdapter(c);
            return;
        }
        uint32[2] memory l2s = [ARBITRUM_EID, BASE_EID];
        for (uint256 i = 0; i < l2s.length; i++) {
            RateLimitView memory current = _rateLimitOf(c.oapp, l2s[i], false);
            if (current.limit == 0 && current.window != 0) continue; // already closed
            (bool found, LaneLimit memory target) = _configLimit(c, l2s[i], false);
            bool matches = found
                ? current.limit == target.limit && current.window == target.window
                : current.window == 0;
            require(
                matches, "live outbound limit differs from the config: switch could not restore it"
            );
            _push(
                c.oapp,
                abi.encodeWithSignature(
                    "setRateLimit(uint32,bool,uint256,uint256)", l2s[i], false, 0, CLOSED_WINDOW
                ),
                _note("close outbound lane", l2s[i])
            );
        }
    }

    function _freezeOldAdapter(
        ChainInputs memory c
    ) internal {
        ILayerZeroEndpointV2 ep = IControlsApp(c.oldAdapter).endpoint();
        address blocked = _blockedLibrary(ep);
        uint32[4] memory eids = [
            ETHEREUM_EID, OPTIMISM_EID, c.eid == ARBITRUM_EID ? BASE_EID : ARBITRUM_EID, SCROLL_EID
        ];
        for (uint256 i = 0; i < eids.length; i++) {
            if (IControlsApp(c.oldAdapter).peers(eids[i]) == bytes32(0)) continue;
            if (
                !ep.isDefaultSendLibrary(c.oldAdapter, eids[i])
                    && ep.getSendLibrary(c.oldAdapter, eids[i]) == blocked
            ) {
                continue;
            }
            _push(
                address(ep),
                abi.encodeCall(ep.setSendLibrary, (c.oldAdapter, eids[i], blocked)),
                _note("block old adapter sends", eids[i])
            );
        }
    }

    // ---------------------------------------------------------------------------------------------
    // switch
    // ---------------------------------------------------------------------------------------------

    function _buildSwitch(
        ChainInputs memory c
    ) internal {
        if (c.token != address(0)) {
            require(c.newAdapter != address(0), "newAdapter not set");
            require(_isFrozen(c), "old adapter still sends: run the freeze phase first");
            if (IControlsApp(c.token).minter() != c.newAdapter) {
                _push(
                    c.token,
                    abi.encodeWithSignature("setMinter(address)", c.newAdapter),
                    "setMinter to the new adapter"
                );
            }
            return;
        }
        uint32[2] memory l2s = [ARBITRUM_EID, BASE_EID];
        for (uint256 i = 0; i < l2s.length; i++) {
            address fresh = _newAdapterFor(c, l2s[i]);
            if (fresh == address(0)) {
                console.log("SKIP lane %s: new adapter not set", l2s[i]);
                continue;
            }
            bytes32 peer = bytes32(uint256(uint160(fresh)));
            if (IControlsApp(c.oapp).peers(l2s[i]) != peer) {
                _push(
                    c.oapp,
                    abi.encodeWithSignature("setPeer(uint32,bytes32)", l2s[i], peer),
                    _note("setPeer", l2s[i])
                );
            }
            (bool found, LaneLimit memory target) = _configLimit(c, l2s[i], false);
            RateLimitView memory current = _rateLimitOf(c.oapp, l2s[i], false);
            if (current.limit != target.limit || current.window != target.window) {
                _push(
                    c.oapp,
                    abi.encodeWithSignature(
                        "setRateLimit(uint32,bool,uint256,uint256)",
                        l2s[i],
                        false,
                        target.limit,
                        target.window
                    ),
                    found
                        ? _note("restore outbound limit", l2s[i])
                        : _note("remove outbound limit", l2s[i])
                );
            }
        }
    }

    // ---------------------------------------------------------------------------------------------
    // shared builders
    // ---------------------------------------------------------------------------------------------

    function _upgradeProxy(
        address proxy,
        address impl,
        bytes memory init
    ) internal {
        if (impl == address(0)) {
            console.log("SKIP upgrade of %s: implementation not set", proxy);
            return;
        }
        require(impl.code.length != 0, "no code at implementation: run DeployControls first");
        if (address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) == impl) return;
        _push(
            proxy,
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", impl, init),
            "upgradeToAndCall"
        );
    }

    function _grantRoles(
        address app,
        RoleHolders memory r,
        bool allowlist,
        bool oapp
    ) internal {
        _grant(app, "PAUSER_ROLE", r.pauser);
        _grant(app, "UNPAUSER_ROLE", r.unpauser);
        _grant(app, "PAUSER_UNTIL_ROLE", r.pauserUntil);
        if (allowlist) {
            _grant(app, "BLACKLISTER_ROLE", r.blacklister);
            _grant(app, "WHITELISTER_ROLE", r.whitelister);
        }
        if (oapp) {
            _grant(app, "MESSAGE_OPERATOR_ROLE", r.messageOperator);
            _grant(app, "NILIFIER_ROLE", r.nilifier);
            _grant(app, "GUARDIAN_ROLE", r.guardian);
        }
    }

    function _grant(
        address app,
        string memory role,
        address holder
    ) internal {
        if (holder == address(0)) {
            console.log("SKIP %s on %s: holder not set", role, app);
            return;
        }
        bytes32 id = keccak256(bytes(role));
        if (_hasRole(app, id, holder)) return;
        _push(
            app,
            abi.encodeWithSignature("grantRole(bytes32,address)", id, holder),
            string.concat("grant ", role)
        );
    }

    function _pauseDuration(
        address app,
        uint256 duration
    ) internal {
        if (duration == 0) {
            console.log("SKIP setPauseUntilDuration on %s: not set", app);
            return;
        }
        if (_readUint(app, abi.encodeWithSignature("pauseUntilDuration()")) == duration) return;
        _push(
            app,
            abi.encodeWithSignature("setPauseUntilDuration(uint256)", duration),
            "setPauseUntilDuration"
        );
    }

    function _escrow(
        address app,
        address escrow
    ) internal {
        if (escrow == address(0)) {
            console.log("SKIP setEscrow on %s: not set", app);
            return;
        }
        if (address(uint160(_readUint(app, abi.encodeWithSignature("escrow()")))) == escrow) {
            return;
        }
        _push(app, abi.encodeWithSignature("setEscrow(address)", escrow), "setEscrow");
    }

    function _allowlistMode(
        address app,
        uint8 mode
    ) internal {
        if (mode == 0) {
            console.log("SKIP setAllowlistMode on %s: not set", app);
            return;
        }
        require(mode <= 2, "allowlistMode must be 1 (Blacklist) or 2 (Whitelist)");
        if (_readUint(app, abi.encodeWithSignature("allowlistMode()")) == mode) return;
        _push(app, abi.encodeWithSignature("setAllowlistMode(uint8)", mode), "setAllowlistMode");
    }

    function _rateLimits(
        address app,
        LaneLimit[] memory limits
    ) internal {
        for (uint256 i = 0; i < limits.length; i++) {
            LaneLimit memory l = limits[i];
            RateLimitView memory current = _rateLimitOf(app, l.eid, l.inbound);
            if (current.limit != l.limit || current.window != l.window) {
                _push(
                    app,
                    abi.encodeWithSignature(
                        "setRateLimit(uint32,bool,uint256,uint256)",
                        l.eid,
                        l.inbound,
                        l.limit,
                        l.window
                    ),
                    _note(l.inbound ? "setRateLimit inbound" : "setRateLimit outbound", l.eid)
                );
            }
            if (current.floor != l.floor) {
                _push(
                    app,
                    abi.encodeWithSignature(
                        "setRateLimitFloor(uint32,bool,uint256)", l.eid, l.inbound, l.floor
                    ),
                    _note(
                        l.inbound ? "setRateLimitFloor inbound" : "setRateLimitFloor outbound",
                        l.eid
                    )
                );
            }
        }
    }

    function _aggregate(
        ChainInputs memory c
    ) internal {
        if (!c.hasAggregate) {
            console.log("SKIP setAggregateInboundRateLimit: not set");
            return;
        }
        (bool ok, bytes memory ret) =
            c.oapp.staticcall(abi.encodeWithSignature("aggregateInboundRateLimit()"));
        if (ok && ret.length >= 160) {
            RateLimitView memory current = abi.decode(ret, (RateLimitView));
            if (current.limit == c.aggregateLimit && current.window == c.aggregateWindow) return;
        }
        _push(
            c.oapp,
            abi.encodeWithSignature(
                "setAggregateInboundRateLimit(uint256,uint256)", c.aggregateLimit, c.aggregateWindow
            ),
            "setAggregateInboundRateLimit"
        );
    }

    // ---------------------------------------------------------------------------------------------
    // live reads
    // ---------------------------------------------------------------------------------------------

    /// @dev Reads before the upgrade fail, so they return zero and the call is emitted.
    function _rateLimitOf(
        address app,
        uint32 eid,
        bool inbound
    ) internal view returns (RateLimitView memory r) {
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("rateLimit(uint32,bool)", eid, inbound));
        if (ok && ret.length >= 160) r = abi.decode(ret, (RateLimitView));
    }

    function _configLimit(
        ChainInputs memory c,
        uint32 eid,
        bool inbound
    ) internal pure returns (bool found, LaneLimit memory l) {
        for (uint256 i = 0; i < c.rateLimits.length; i++) {
            if (c.rateLimits[i].eid == eid && c.rateLimits[i].inbound == inbound) {
                return (true, c.rateLimits[i]);
            }
        }
    }

    function _hasRole(
        address app,
        bytes32 role,
        address holder
    ) internal view returns (bool) {
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("hasRole(bytes32,address)", role, holder));
        return ok && ret.length == 32 && abi.decode(ret, (bool));
    }

    function _readUint(
        address app,
        bytes memory data
    ) internal view returns (uint256) {
        (bool ok, bytes memory ret) = app.staticcall(data);
        return ok && ret.length == 32 ? abi.decode(ret, (uint256)) : 0;
    }

    function _blockedLibrary(
        ILayerZeroEndpointV2 ep
    ) internal view returns (address) {
        (bool ok, bytes memory ret) =
            address(ep).staticcall(abi.encodeWithSignature("blockedLibrary()"));
        require(ok && ret.length == 32, "endpoint has no blockedLibrary()");
        return abi.decode(ret, (address));
    }

    function _isFrozen(
        ChainInputs memory c
    ) internal view returns (bool) {
        ILayerZeroEndpointV2 ep = IControlsApp(c.oldAdapter).endpoint();
        address blocked = _blockedLibrary(ep);
        for (uint256 i = 0; i < c.lanes.length; i++) {
            if (IControlsApp(c.oldAdapter).peers(c.lanes[i]) == bytes32(0)) continue;
            if (ep.isDefaultSendLibrary(c.oldAdapter, c.lanes[i])) return false;
            if (ep.getSendLibrary(c.oldAdapter, c.lanes[i]) != blocked) return false;
        }
        return true;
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

    // ---------------------------------------------------------------------------------------------
    // output
    // ---------------------------------------------------------------------------------------------

    function _push(
        address target,
        bytes memory data,
        string memory note
    ) internal {
        calls.push(Call(target, data, note));
    }

    function _note(
        string memory what,
        uint32 eid
    ) internal pure returns (string memory) {
        return string.concat(what, " ", vm.toString(uint256(eid)));
    }

    function _write(
        string memory file,
        ChainInputs memory c,
        Call[] memory out
    ) internal {
        string memory json = _getGnosisHeader(vm.toString(c.chainId), addressToHex(c.safe));
        for (uint256 i = 0; i < out.length; i++) {
            json = string.concat(
                json,
                _getGnosisTransaction(
                    addressToHex(out[i].target), iToHex(out[i].data), "0", i == out.length - 1
                )
            );
        }
        vm.writeFile(file, json);
        console.log("Wrote %s (%s calls, Safe %s)", file, out.length, c.safe);
    }
}
