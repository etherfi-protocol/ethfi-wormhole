// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {console} from "forge-std/console.sol";
import {AdapterCopy} from "script/oft-controls/AdapterCopy.sol";
import {IControlsApp} from "script/oft-controls/BatchBase.sol";
import {CheckDrain} from "script/oft-controls/CheckDrain.s.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {LaneReads} from "script/oft-controls/LaneReads.sol";

/// @notice Builds the Safe batches for the ETHFI OFT controls rollout from live state. Every call is
///         checked against the chain first and emitted only when it changes something. A missing or
///         inconsistent value in config.json stops the build.
///
/// Phases, in order. README.md has the full steps.
/// - upgrade: upgrade the lockbox, the Optimism OFT and the L2 tokens; set roles, escrow, rate limits,
///   allowlist mode and lzReceive gas; on Arbitrum and Base also configure the new mint-burn adapter.
/// - scroll: Scroll only. Block the Scroll adapter's sends to Arbitrum and Base, whose new adapters
///   have no Scroll lane, and raise the lzReceive gas of its other lanes.
/// - freeze: stop every send into or out of the old L2 adapters by pointing the send libraries at the
///   endpoint's BlockedMessageLib. Inbound delivery stays open so in-flight messages land.
/// - switch: make the new adapter the token minter on Arbitrum and Base; on Ethereum and Optimism
///   repoint the Arbitrum and Base peers and restore the pinned send library in the same batch.
///
/// Each phase reads its stage from the chain, so an earlier phase can run again at any time without
/// undoing a later one. Freeze and switch refuse to build until the upgrade phase has nothing left.
///
/// FOUNDRY_PROFILE=oft-controls PHASE=upgrade TARGET_CHAIN=ethereum forge script \
///   script/oft-controls/UpgradeBatch.s.sol
///
/// Forks the chain from the RPC variable in config.json. Do not pass --rpc-url: forge 1.8.3 crashes
/// when a script that starts on Optimism or Base also reads another chain.
///
/// Simulates the batch on the fork, then writes output/oft-controls/<chain>-<phase>.json for the chain
/// Safe and, when another account is the guardian and must grant PAUSER_ROLE,
/// <chain>-<phase>-guardian.json. Never broadcasts.
contract UpgradeBatch is AdapterCopy {
    function run() external {
        string memory phase = vm.envString("PHASE");
        string memory name = vm.envString("TARGET_CHAIN");
        string memory base = string.concat(_outputDir(), "/", name, "-", phase);
        clearBundles(base);

        string memory json = vm.readFile(vm.envOr("OFT_CONTROLS_CONFIG", DEFAULT_CONFIG));
        ChainInputs memory c = _loadChainWithLimits(json, name);
        vm.createSelectFork(vm.envString(c.rpcVar));
        require(block.chainid == c.chainId, string.concat(c.rpcVar, " is for another chain"));
        if (c.eid != SCROLL_EID) checkLanePairs(json);
        if (_is(phase, "upgrade") && c.oapp != address(0)) _requireScrollFits(json);
        if (_is(phase, "switch")) _requireDrained();

        Call[] memory out = build(phase, c);
        if (out.length == 0) {
            console.log("Nothing to change for %s %s", name, phase);
            return;
        }
        simulate(out);
        require(build(phase, c).length == 0, "calls are left after the simulation");
        writeBundles(base, c, out);
    }

    /// @notice Returns the calls for one phase on the current fork.
    function build(
        string memory phase,
        ChainInputs memory c
    ) public returns (Call[] memory) {
        delete calls;
        require(
            _is(phase, "scroll") == (c.eid == SCROLL_EID),
            "Scroll has only the scroll phase, and only Scroll has it"
        );
        if (_is(phase, "upgrade")) _buildUpgrade(c);
        else if (_is(phase, "scroll")) _buildScroll(c);
        else if (_is(phase, "freeze")) _buildFreeze(c);
        else if (_is(phase, "switch")) _buildSwitch(c);
        else revert("PHASE must be upgrade, scroll, freeze or switch");
        return _takeCalls();
    }

    /// @notice Removes the files of an earlier run, so a failed build leaves nothing to sign.
    function clearBundles(
        string memory base
    ) public {
        _removeIfPresent(string.concat(base, ".json"));
        _removeIfPresent(string.concat(base, "-guardian.json"));
    }

    function writeBundles(
        string memory base,
        ChainInputs memory c,
        Call[] memory out
    ) public {
        vm.createDir(_outputDir(), true);
        _write(string.concat(base, ".json"), c.chainId, c.safe, out);
        if (c.roles.guardian == c.safe) return;
        _write(string.concat(base, "-guardian.json"), c.chainId, c.roles.guardian, out);
    }

    // ---------------------------------------------------------------------------------------------
    // upgrade
    // ---------------------------------------------------------------------------------------------

    function _buildUpgrade(
        ChainInputs memory c
    ) internal {
        _requireConfig(c);
        if (c.token != address(0)) {
            _upgradeProxy(c, c.token, _guardianInit(c.token, "initializeV3()"));
            _grantTokenRoles(c, c.token);
            // Until the switch the old adapter still sends to the upgraded contracts on these chains.
            _raiseReceiveGas(c.safe, c.oldAdapter, _ethereumAndOptimism());
            _adapterSetup(c);
            return;
        }
        _requireLimits(c, LaneReads.livePeers(c.oapp));
        bytes memory init = c.eid == OPTIMISM_EID
            ? (_hasRole(c.oapp, bytes32(0), c.safe)
                    ? bytes("")
                    : abi.encodeWithSignature("initializeV2()"))
            : _guardianInit(c.oapp, "initializeV2()");
        _upgradeProxy(c, c.oapp, init);
        _configureControls(c, c.oapp);
        uint32[] memory gasLanes = new uint32[](3);
        (gasLanes[0], gasLanes[1]) = (ARBITRUM_EID, BASE_EID);
        gasLanes[2] = c.eid == ETHEREUM_EID ? OPTIMISM_EID : ETHEREUM_EID;
        _raiseReceiveGas(c.safe, c.oapp, gasLanes);
    }

    /// @dev Freeze and switch depend on everything the upgrade phase sets: the new adapter's lanes can
    ///      only be copied before the freeze, and the switch must not hand over to a contract without
    ///      limits or a pauser.
    function _requireUpgradeDone(
        ChainInputs memory c
    ) private {
        _buildUpgrade(c);
        for (uint256 i = 0; i < calls.length; i++) {
            console.log("  not executed yet: %s", calls[i].note);
        }
        require(calls.length == 0, "the upgrade phase still has calls to execute");
    }

    // ---------------------------------------------------------------------------------------------
    // scroll
    // ---------------------------------------------------------------------------------------------

    function _buildScroll(
        ChainInputs memory c
    ) private {
        ILayerZeroEndpointV2 ep = IControlsApp(c.oldAdapter).endpoint();
        _blockSends(c, ep, c.oldAdapter, ARBITRUM_EID);
        _blockSends(c, ep, c.oldAdapter, BASE_EID);
        _raiseReceiveGas(c.safe, c.oldAdapter, _ethereumAndOptimism());
    }

    function _ethereumAndOptimism() private pure returns (uint32[] memory eids) {
        eids = new uint32[](2);
        (eids[0], eids[1]) = (ETHEREUM_EID, OPTIMISM_EID);
    }

    // ---------------------------------------------------------------------------------------------
    // freeze
    // ---------------------------------------------------------------------------------------------

    function _buildFreeze(
        ChainInputs memory c
    ) private {
        _requireUpgradeDone(c);
        if (c.token != address(0)) {
            ILayerZeroEndpointV2 oldEp = IControlsApp(c.oldAdapter).endpoint();
            uint32[] memory live = LaneReads.livePeers(c.oldAdapter);
            for (uint256 i = 0; i < live.length; i++) {
                _blockSends(c, oldEp, c.oldAdapter, live[i]);
            }
            return;
        }
        ILayerZeroEndpointV2 ep = IControlsApp(c.oapp).endpoint();
        address pinned = _pinnedSendLibrary(c, ep);
        uint32[2] memory l2s = [ARBITRUM_EID, BASE_EID];
        for (uint256 i = 0; i < l2s.length; i++) {
            if (_isSwitched(c, l2s[i]) || LaneReads.sendBlocked(ep, c.oapp, l2s[i])) continue;
            require(
                !ep.isDefaultSendLibrary(c.oapp, l2s[i])
                    && ep.getSendLibrary(c.oapp, l2s[i]) == pinned,
                _note("the switch could not restore the send library of lane", l2s[i])
            );
            _blockSends(c, ep, c.oapp, l2s[i]);
        }
    }

    function _blockSends(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep,
        address app,
        uint32 eid
    ) private {
        if (IControlsApp(app).peers(eid) == bytes32(0) || LaneReads.sendBlocked(ep, app, eid)) {
            return;
        }
        _push(
            c.safe,
            address(ep),
            abi.encodeCall(ep.setSendLibrary, (app, eid, LaneReads.blockedLibrary(ep))),
            _note("block sends to", eid)
        );
    }

    /// @dev All ETHFI lanes of one chain use one pinned send library. The lane between Ethereum and
    ///      Optimism is never frozen, so it shows which library the switch restores.
    function _pinnedSendLibrary(
        ChainInputs memory c,
        ILayerZeroEndpointV2 ep
    ) private view returns (address) {
        uint32 openLane = c.eid == ETHEREUM_EID ? OPTIMISM_EID : ETHEREUM_EID;
        require(
            !ep.isDefaultSendLibrary(c.oapp, openLane)
                && !LaneReads.sendBlocked(ep, c.oapp, openLane),
            _note("no pinned send library to restore from on lane", openLane)
        );
        return ep.getSendLibrary(c.oapp, openLane);
    }

    /// @dev The switch batch sets the peer and the send library together, so the peer alone tells.
    function _isSwitched(
        ChainInputs memory c,
        uint32 eid
    ) private view returns (bool) {
        return IControlsApp(c.oapp).peers(eid) == _peerOf(_requireNewAdapterFor(c, eid));
    }

    // ---------------------------------------------------------------------------------------------
    // switch
    // ---------------------------------------------------------------------------------------------

    function _buildSwitch(
        ChainInputs memory c
    ) private {
        _requireUpgradeDone(c);
        if (c.token != address(0)) {
            if (IControlsApp(c.token).minter() == c.newAdapter) return;
            uint32[] memory live = LaneReads.livePeers(c.oldAdapter);
            for (uint256 i = 0; i < live.length; i++) {
                _requireLaneReady(c.oldAdapter, live[i]);
            }
            _push(
                c.safe,
                c.token,
                abi.encodeWithSignature("setMinter(address)", c.newAdapter),
                "setMinter to the new adapter"
            );
            return;
        }
        ILayerZeroEndpointV2 ep = IControlsApp(c.oapp).endpoint();
        address pinned = _pinnedSendLibrary(c, ep);
        uint32[2] memory l2s = [ARBITRUM_EID, BASE_EID];
        for (uint256 i = 0; i < l2s.length; i++) {
            if (_isSwitched(c, l2s[i])) continue;
            _requireLaneReady(c.oapp, l2s[i]);
            _push(
                c.safe,
                c.oapp,
                abi.encodeWithSignature(
                    "setPeer(uint32,bytes32)", l2s[i], _peerOf(_newAdapterFor(c, l2s[i]))
                ),
                _note("setPeer", l2s[i])
            );
            _push(
                c.safe,
                address(ep),
                abi.encodeCall(ep.setSendLibrary, (c.oapp, l2s[i], pinned)),
                _note("restore send library", l2s[i])
            );
        }
    }

    /// @dev What one chain can see: its own sends are blocked and nothing verified here still waits.
    function _requireLaneReady(
        address app,
        uint32 eid
    ) private view {
        ILayerZeroEndpointV2 ep = IControlsApp(app).endpoint();
        require(
            LaneReads.sendBlocked(ep, app, eid),
            _note("lane still sends, run the freeze phase first:", eid)
        );
        require(
            LaneReads.verifiedPending(ep, app, eid, IControlsApp(app).peers(eid)) == 0,
            _note("messages are verified but not executed from", eid)
        );
    }

    /// @dev Reads the ETHFI supply on Scroll. Needs the Scroll RPC URL.
    function _requireScrollFits(
        string memory json
    ) private {
        uint256 here = vm.activeFork();
        ChainInputs memory scroll = _loadChain(json, "scroll");
        vm.createSelectFork(vm.envString(scroll.rpcVar));
        require(block.chainid == scroll.chainId, "the Scroll RPC is for another chain");
        uint256 supply = _readUint(scroll.token, abi.encodeWithSignature("totalSupply()"));
        require(supply != 0, "cannot read the ETHFI supply on Scroll");
        vm.selectFork(here);
        checkScrollSupply(json, supply);
    }

    /// @dev Both ends of every pathway. Needs the RPC URL of all five chains.
    function _requireDrained() private {
        uint256 here = vm.activeFork();
        CheckDrain drain = new CheckDrain();
        vm.makePersistent(address(drain));
        drain.run();
        vm.selectFork(here);
    }

    function _is(
        string memory a,
        string memory b
    ) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
