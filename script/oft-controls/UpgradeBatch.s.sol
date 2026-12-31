// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/console.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {AdapterCopy} from "script/oft-controls/AdapterCopy.sol";
import {IControlsApp} from "script/oft-controls/BatchBase.sol";
import {ChainInputs, LaneLimit} from "script/oft-controls/ControlsConfig.sol";
import {ControlsSetup} from "script/oft-controls/ControlsSetup.sol";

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
contract UpgradeBatch is ControlsSetup, AdapterCopy {
    uint32 internal constant SCROLL_EID = 30214;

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
}
