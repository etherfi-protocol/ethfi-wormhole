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
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {
    RateLimiterUtils
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/libs/RateLimiterUtils.sol";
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

/// @notice Builds the Safe batches for the ETHFI OFT controls rollout from live state. Every call
///         is checked against the chain first and only emitted when it changes something. Undecided
///         role holders, escrow and allowlist mode (empty in config.json) are skipped and logged.
///         Rate limits are required: LayerZero 4.0.27 closes an id with no config, so the upgrade
///         phase refuses to build until every peered lane (and the Ethereum aggregate id) has an
///         entry, and sets them in the same batch as the upgrade.
///
/// Phases, in order, each run on its chain once the previous phase has executed everywhere:
/// - upgrade: upgrade the lockbox, the OP OFT and the L2 tokens (with the reinitializer that makes
///   GUARDIAN_ROLE the admin of PAUSER_ROLE); configure roles, escrow, rate limits and allowlist
///   mode; on Arbitrum and Base also configure the new mint-burn adapter as a copy of the old one's
///   lanes (peers, libraries, ULN and executor configs, enforced options) plus its controls.
/// - freeze: stop every send into or out of the old L2 adapters. Ethereum and Optimism close the
///   outbound limit to Arbitrum and Base; Arbitrum and Base point the old adapter's send libraries
///   at the endpoint's BlockedMessageLib (the Safe is the old adapter's delegate). Inbound delivery
///   stays open so in-flight messages land. Run CheckDrain.s.sol until every pathway is empty.
/// - switch: make the new adapter the token minter on Arbitrum and Base; on Ethereum and Optimism
///   repoint the Arbitrum and Base peers at the new adapters and restore the outbound limit.
///
/// PHASE=upgrade TARGET_CHAIN=ethereum forge script script/oft-controls/UpgradeBatch.s.sol
/// --rpc-url <rpc>
///
/// Writes output/oft-controls/<chain>-<phase>.json for the chain Safe and, when there are PAUSER_ROLE
/// grants, <chain>-<phase>-guardian.json for the guardian: GUARDIAN_ROLE administers PAUSER_ROLE.
/// No --broadcast.
contract UpgradeBatch is ControlsConfig, GnosisHelpers {
    struct Call {
        address target;
        bytes data;
        string note;
        bool asGuardian;
    }

    uint32 internal constant SCROLL_EID = 30214;
    uint32 internal constant CONFIG_TYPE_EXECUTOR = 1;
    uint32 internal constant CONFIG_TYPE_ULN = 2;
    uint256 internal constant AGGREGATE_INBOUND_ID = 1 << 32;
    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 internal constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 internal constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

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
        string memory base = string.concat("output/oft-controls/", c.name, "-", phase);
        _write(string.concat(base, ".json"), c.chainId, c.safe, out, false);
        _write(string.concat(base, "-guardian.json"), c.chainId, c.roles.guardian, out, true);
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
            _upgradeProxy(c.token, c.implementation, _guardianInit(c.token, "initializeV3()"));
            _grantRoles(c.token, c.roles, false);
            _adapterSetup(c);
            return;
        }
        bytes memory init = c.eid == OPTIMISM_EID
            ? (_hasRole(c.oapp, bytes32(0), c.safe)
                    ? bytes("")
                    : abi.encodeWithSignature("initializeV2()"))
            : _guardianInit(c.oapp, "initializeV2()");
        _upgradeProxy(c.oapp, c.implementation, init);
        _grantRoles(c.oapp, c.roles, true);
        _escrow(c.oapp, c.escrow);
        _requireLimits(c, c.oapp, _peeredEids(c.oapp));
        _rateLimits(c.oapp, c.rateLimits);
        _allowlistMode(c.oapp, c.allowlistMode);
    }

    /// @dev The reinitializer that makes GUARDIAN_ROLE the admin of PAUSER_ROLE, unless it already is.
    function _guardianInit(
        address app,
        string memory signature
    ) internal view returns (bytes memory) {
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("getRoleAdmin(bytes32)", PAUSER_ROLE));
        if (ok && ret.length == 32 && abi.decode(ret, (bytes32)) == GUARDIAN_ROLE) return "";
        return abi.encodeWithSignature(signature);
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
        _grantRoles(c.newAdapter, c.roles, true);
        _escrow(c.newAdapter, c.escrow);
        _requireLimits(c, c.newAdapter, c.lanes);
        _rateLimits(c.newAdapter, c.rateLimits);
        _allowlistMode(c.newAdapter, c.allowlistMode);
    }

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
            LaneLimit memory target = _configLimit(c, l2s[i]);
            IRateLimiter.RateLimitConfig memory closed = _config(target);
            closed.outboundEnabled = true;
            closed.outboundLimit = 0;
            if (_matches(c.oapp, l2s[i], closed)) continue;
            require(
                _matches(c.oapp, l2s[i], _config(target)),
                "live rate limit differs from the config: switch could not restore it"
            );
            _pushLimits(c.oapp, l2s[i], closed, _note("close outbound lane", l2s[i]));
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
            IRateLimiter.RateLimitConfig memory target = _config(_configLimit(c, l2s[i]));
            if (!_matches(c.oapp, l2s[i], target)) {
                _pushLimits(c.oapp, l2s[i], target, _note("restore outbound limit", l2s[i]));
            }
        }
    }

    // ---------------------------------------------------------------------------------------------
    // shared builders
    // ---------------------------------------------------------------------------------------------

    /// @dev PAUSER_ROLE grants go to the guardian bundle: GUARDIAN_ROLE administers PAUSER_ROLE.
    function _grantRoles(
        address app,
        RoleHolders memory r,
        bool oapp
    ) internal {
        _grant(app, "GUARDIAN_ROLE", r.guardian, false);
        _grant(app, "UNPAUSER_ROLE", r.unpauser, false);
        if (oapp) {
            _grant(app, "BLACKLISTER_ROLE", r.blacklister, false);
            _grant(app, "WHITELISTER_ROLE", r.whitelister, false);
            _grant(app, "MESSAGE_OPERATOR_ROLE", r.messageOperator, false);
            _grant(app, "NILIFIER_ROLE", r.nilifier, false);
        }
        _grant(app, "PAUSER_ROLE", r.pauser, true);
    }

    function _grant(
        address app,
        string memory role,
        address holder,
        bool asGuardian
    ) internal {
        if (holder == address(0)) {
            console.log("SKIP %s on %s: holder not set", role, app);
            return;
        }
        bytes32 id = keccak256(bytes(role));
        if (_hasRole(app, id, holder)) return;
        calls.push(
            Call(
                app,
                abi.encodeWithSignature("grantRole(bytes32,address)", id, holder),
                string.concat("grant ", role, asGuardian ? " (guardian bundle)" : ""),
                asGuardian
            )
        );
    }

    function _escrow(
        address app,
        address escrow
    ) internal {
        if (escrow == address(0)) {
            console.log("SKIP setCreditRedirectConfig on %s: escrow not set", app);
            return;
        }
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("creditRedirectConfig()"));
        if (ok && ret.length == 64) {
            (address allowlist, address current) = abi.decode(ret, (address, address));
            if (allowlist == app && current == escrow) return;
        }
        _push(
            app,
            abi.encodeWithSignature("setCreditRedirectConfig((address,address))", app, escrow),
            "setCreditRedirectConfig"
        );
    }

    /// @dev Reverts unless every id the app will use has a config entry. LayerZero 4.0.27 closes an
    ///      id with no config, so a missing entry would stop that lane at the upgrade.
    function _requireLimits(
        ChainInputs memory c,
        address app,
        uint32[] memory eids
    ) internal pure {
        for (uint256 i = 0; i < eids.length; i++) {
            _configLimit(c, eids[i]);
        }
        if (app == c.oapp && c.eid == ETHEREUM_EID) _configLimit(c, AGGREGATE_INBOUND_ID);
    }

    function _rateLimits(
        address app,
        LaneLimit[] memory limits
    ) internal {
        for (uint256 i = 0; i < limits.length; i++) {
            IRateLimiter.RateLimitConfig memory target = _config(limits[i]);
            if (_matches(app, limits[i].id, target)) continue;
            _pushLimits(app, limits[i].id, target, _note("setRateLimitConfigs", limits[i].id));
        }
    }

    function _pushLimits(
        address app,
        uint256 id,
        IRateLimiter.RateLimitConfig memory config,
        string memory note
    ) internal {
        IRateLimiter.SetRateLimitConfigParam[] memory params =
            new IRateLimiter.SetRateLimitConfigParam[](1);
        params[0] = IRateLimiter.SetRateLimitConfigParam(id, config);
        _push(app, abi.encodeCall(IRateLimiter.setRateLimitConfigs, (params)), note);
    }

    /// @dev A zero window turns that direction off (no limit).
    function _config(
        LaneLimit memory l
    ) internal pure returns (IRateLimiter.RateLimitConfig memory) {
        return IRateLimiter.RateLimitConfig({
            active: true,
            outboundEnabled: l.outboundWindow != 0,
            inboundEnabled: l.inboundWindow != 0,
            netAccountingEnabled: false,
            addressExemptionEnabled: false,
            outboundLimit: l.outboundLimit,
            inboundLimit: l.inboundLimit,
            outboundWindow: l.outboundWindow,
            inboundWindow: l.inboundWindow
        });
    }

    /// @dev Reads before the upgrade fail and return false, so the call is emitted.
    function _matches(
        address app,
        uint256 id,
        IRateLimiter.RateLimitConfig memory target
    ) internal view returns (bool) {
        (bool ok, bytes memory ret) = app.staticcall(abi.encodeCall(IRateLimiter.rateLimits, (id)));
        if (!ok || ret.length != 256) return false;
        IRateLimiter.RateLimit memory live = abi.decode(ret, (IRateLimiter.RateLimit));
        uint24 bitmap = RateLimiterUtils.encodeConfigBitmap(
            target.active,
            target.outboundEnabled,
            target.inboundEnabled,
            target.netAccountingEnabled,
            target.addressExemptionEnabled
        );
        return live.configBitmap == bitmap && live.outboundLimit == target.outboundLimit
            && live.inboundLimit == target.inboundLimit
            && live.outboundWindow == target.outboundWindow
            && live.inboundWindow == target.inboundWindow;
    }

    function _configLimit(
        ChainInputs memory c,
        uint256 id
    ) internal pure returns (LaneLimit memory) {
        for (uint256 i = 0; i < c.rateLimits.length; i++) {
            if (c.rateLimits[i].id == id) return c.rateLimits[i];
        }
        revert(string.concat("config.json has no rate limit for id ", vm.toString(id)));
    }

    function _peeredEids(
        address app
    ) internal view returns (uint32[] memory out) {
        uint32[5] memory known = [ETHEREUM_EID, ARBITRUM_EID, OPTIMISM_EID, BASE_EID, SCROLL_EID];
        uint32[] memory tmp = new uint32[](known.length);
        uint256 n;
        for (uint256 i = 0; i < known.length; i++) {
            if (IControlsApp(app).peers(known[i]) != bytes32(0)) tmp[n++] = known[i];
        }
        out = new uint32[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
    }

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

    function _note(
        string memory what,
        uint256 id
    ) internal pure returns (string memory) {
        return string.concat(what, " ", vm.toString(id));
    }

    // ---------------------------------------------------------------------------------------------
    // output
    // ---------------------------------------------------------------------------------------------

    function _push(
        address target,
        bytes memory data,
        string memory note
    ) internal {
        calls.push(Call(target, data, note, false));
    }

    function _write(
        string memory file,
        uint256 chainId,
        address signer,
        Call[] memory out,
        bool asGuardian
    ) internal {
        uint256 n;
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].asGuardian == asGuardian) n++;
        }
        if (n == 0) return;
        require(signer != address(0), "guardian not set for the guardian bundle");
        string memory json = _getGnosisHeader(vm.toString(chainId), addressToHex(signer));
        uint256 written;
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].asGuardian != asGuardian) continue;
            written++;
            json = string.concat(
                json,
                _getGnosisTransaction(
                    addressToHex(out[i].target), iToHex(out[i].data), "0", written == n
                )
            );
        }
        vm.writeFile(file, json);
        console.log("Wrote %s (%s calls, signer %s)", file, n, signer);
    }
}
