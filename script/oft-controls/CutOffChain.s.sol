// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {console} from "forge-std/console.sol";
import {BatchBase, IControlsApp} from "script/oft-controls/BatchBase.sol";
import {ChainInputs, ControlsConfig} from "script/oft-controls/ControlsConfig.sol";
import {LaneReads} from "script/oft-controls/LaneReads.sol";

/// @notice Builds, on one healthy chain, the transactions that close its lane to a compromised chain:
///         step 1 pauses the lane on every live ETHFI contract, step 2 points the lane's LayerZero
///         libraries at the endpoint's BlockedMessageLib. Lanes, pause state, pausers and libraries are
///         read from the chain, every call is simulated from the account that sends it, and calls that
///         would change nothing are left out. Never broadcasts.
///
/// cut-off-chain.sh runs this on every chain in config.json. For one chain:
///   COMPROMISED_EID=30110 TARGET_CHAIN=base forge script script/oft-controls/CutOffChain.s.sol
///
/// Writes to output/oft-controls/cut-off-<eid>/:
/// - <chain>-1-pause-raw.json: from, to, value and data for each pauser that is not the chain Safe
/// - <chain>-1-pause-safe.json: the same calls for the chain Safe, when it holds PAUSER_ROLE
/// - <chain>-2-block-libraries-safe.json: step 2 for the chain Safe, which is the LayerZero delegate
///
/// The last line starts with RESULT. On a chain that has no lane pause yet, step 1 is the whole-bridge
/// pause where one exists, and cut-off-chain.sh lists the chain as needing attention.
contract CutOffChain is BatchBase, ControlsConfig {
    /// @dev Native balance an externally owned pauser should have per transaction, on top of gas at
    ///      twice the current base fee: covers the L1 data fee of an L2 transaction.
    uint256 internal constant DATA_FEE_ALLOWANCE = 0.00002 ether;
    uint256 internal constant PAUSE_GAS = 100_000;

    struct Plan {
        uint256 lanes;
        bool upgraded;
        Call[] pause;
        Call[] libraries;
    }

    function run() external {
        string memory name = vm.envString("TARGET_CHAIN");
        uint256 eid = vm.envUint("COMPROMISED_EID");
        require(eid != 0 && eid <= type(uint32).max, "COMPROMISED_EID is not an endpoint id");
        string memory dir = string.concat(_outputDir(), "/cut-off-", vm.toString(eid));
        string memory base = string.concat(dir, "/", name);
        clearFiles(base);

        string memory json = vm.readFile(vm.envOr("OFT_CONTROLS_CONFIG", DEFAULT_CONFIG));
        ChainInputs memory c = _loadChain(json, name);
        vm.createSelectFork(vm.envString(c.rpcVar));
        require(block.chainid == c.chainId, string.concat(c.rpcVar, " is for another chain"));
        require(c.eid != eid, "TARGET_CHAIN is the compromised chain");

        Plan memory p = plan(c, uint32(eid));
        if (p.lanes == 0) {
            console.log("RESULT no live lane to this endpoint id");
            return;
        }
        vm.createDir(dir, true);
        writeFiles(base, c, p);
        console.log(p.upgraded ? "RESULT ready" : "RESULT not upgraded, step 1 is the fallback");
    }

    function clearFiles(
        string memory base
    ) public {
        _removeIfPresent(string.concat(base, "-1-pause-raw.json"));
        _removeIfPresent(string.concat(base, "-1-pause-safe.json"));
        _removeIfPresent(string.concat(base, "-2-block-libraries-safe.json"));
    }

    function writeFiles(
        string memory base,
        ChainInputs memory c,
        Plan memory p
    ) public {
        _writeRaw(string.concat(base, "-1-pause-raw.json"), c.safe, p.pause);
        _write(string.concat(base, "-1-pause-safe.json"), c.chainId, c.safe, p.pause);
        _write(string.concat(base, "-2-block-libraries-safe.json"), c.chainId, c.safe, p.libraries);
    }

    /// @notice Builds and simulates both steps on the current fork. Reverts when a call fails, when
    ///         nobody can pause, or when the lane is still open afterwards.
    function plan(
        ChainInputs memory c,
        uint32 eid
    ) public returns (Plan memory p) {
        address[] memory apps = _appsWithLane(c, eid);
        p.lanes = apps.length;
        p.upgraded = true;

        delete calls;
        console.log("Step 1: pause the lane");
        for (uint256 i = 0; i < apps.length; i++) {
            if (!_pauseLane(c, apps[i], eid)) p.upgraded = false;
        }
        p.pause = _takeCalls();
        _printRaw(c.safe, p.pause);

        delete calls;
        console.log("Step 2: block the LayerZero libraries");
        for (uint256 i = 0; i < apps.length; i++) {
            _blockLibraries(c, apps[i], eid);
        }
        p.libraries = _takeCalls();
        simulate(p.libraries);
        for (uint256 i = 0; i < apps.length; i++) {
            ILayerZeroEndpointV2 ep = IControlsApp(apps[i]).endpoint();
            require(LaneReads.sendBlocked(ep, apps[i], eid), "send library is not blocked");
            require(LaneReads.receiveBlocked(ep, apps[i], eid), "receive library is not blocked");
            require(
                LaneReads.graceLibrary(ep, apps[i], eid) == address(0),
                "the old receive library can still verify"
            );
        }
    }

    /// @dev The contracts that can move ETHFI on this chain now and peer `eid`. On an L2 the token's
    ///      minter is the live adapter, before and after the switch. The new adapter from config.json
    ///      is included before the switch too, once it has peers.
    function _appsWithLane(
        ChainInputs memory c,
        uint32 eid
    ) private view returns (address[] memory apps) {
        address live = c.token == address(0) ? c.oapp : IControlsApp(c.token).minter();
        address[2] memory all = [live, c.newAdapter == live ? address(0) : c.newAdapter];
        apps = new address[](2);
        uint256 n;
        for (uint256 i = 0; i < all.length; i++) {
            if (all[i] == address(0) || IControlsApp(all[i]).peers(eid) == bytes32(0)) continue;
            apps[n++] = all[i];
        }
        assembly ("memory-safe") {
            mstore(apps, n)
        }
    }

    // ---------------------------------------------------------------------------------------------
    // step 1
    // ---------------------------------------------------------------------------------------------

    /// @return upgraded False when the contract has no lane pause, so the whole-bridge pause is used.
    function _pauseLane(
        ChainInputs memory c,
        address app,
        uint32 eid
    ) private returns (bool upgraded) {
        bytes memory isPaused = abi.encodeWithSignature("isLanePaused(uint32)", eid);
        (bool ok, bytes memory ret) = app.staticcall(isPaused);
        if (ok && ret.length == 32) {
            console.log("Whole bridge instead of one lane, setLanePaused(0, true): to %s", app);
            console.logBytes(abi.encodeWithSignature("setLanePaused(uint32,bool)", 0, true));
            _pushPause(
                c,
                app,
                isPaused,
                abi.encodeWithSignature("setLanePaused(uint32,bool)", eid, true),
                "setLanePaused"
            );
            return true;
        }
        console.log("NOT UPGRADED: %s has no lane pause", app);
        bytes memory paused = abi.encodeWithSignature("paused()");
        if (c.token != address(0)) {
            // Stops every bridge mint and burn. Transfers between holders keep working.
            _pushPause(
                c, c.token, paused, abi.encodeWithSignature("pause()"), "every lane: token pause"
            );
        } else if (c.eid == ETHEREUM_EID) {
            _pushPause(
                c, app, paused, abi.encodeWithSignature("pauseBridge()"), "every lane: pauseBridge"
            );
        } else {
            console.log("It has no pause at all before the upgrade, so step 2 is the only step");
        }
        return false;
    }

    /// @dev One call per live pauser, any one of them is enough. Each is simulated on its own.
    function _pushPause(
        ChainInputs memory c,
        address target,
        bytes memory isPaused,
        bytes memory data,
        string memory note
    ) private {
        if (_readUint(target, isPaused) == 1) {
            console.log("Already paused, nothing to send: %s", target);
            return;
        }
        address[] memory pausers = _livePausers(c, target);
        require(pausers.length != 0, "nobody holds PAUSER_ROLE");
        for (uint256 i = 0; i < pausers.length; i++) {
            Call[] memory one = new Call[](1);
            one[0] = Call(
                pausers[i],
                target,
                data,
                string.concat(note, ", from pauser ", vm.toString(pausers[i]))
            );
            uint256 snapshot = vm.snapshot();
            simulate(one);
            require(_readUint(target, isPaused) == 1, "still open after the pause call");
            vm.revertTo(snapshot);
            calls.push(one[0]);
            _reportPauser(pausers[i]);
        }
    }

    /// @dev Every holder where the contract lists them. Where it does not, only the holders named in
    ///      config.json can be found.
    function _livePausers(
        ChainInputs memory c,
        address target
    ) private view returns (address[] memory out) {
        uint256 listed =
            _readUint(target, abi.encodeWithSignature("getRoleMemberCount(bytes32)", PAUSER_ROLE));
        if (listed != 0) {
            out = new address[](listed);
            for (uint256 i = 0; i < listed; i++) {
                bytes memory read =
                    abi.encodeWithSignature("getRoleMember(bytes32,uint256)", PAUSER_ROLE, i);
                out[i] = address(uint160(_readUint(target, read)));
            }
            return out;
        }
        address[] memory known = c.roles.pauser;
        out = new address[](known.length);
        uint256 n;
        for (uint256 i = 0; i < known.length; i++) {
            if (_hasRole(target, PAUSER_ROLE, known[i])) out[n++] = known[i];
        }
        assembly ("memory-safe") {
            mstore(out, n)
        }
        console.log("%s does not list its pausers: checked config.json only", target);
    }

    /// @dev console.log with a uint argument prints nothing in this forge-std version, hence toString.
    function _reportPauser(
        address pauser
    ) private view {
        if (_isContract(pauser)) {
            console.log("Pauser %s is a contract", pauser);
            return;
        }
        uint256 needed = PAUSE_GAS * 2 * block.basefee + DATA_FEE_ALLOWANCE;
        console.log("Pauser %s holds %s wei for gas", pauser, vm.toString(pauser.balance));
        if (pauser.balance >= needed) return;
        console.log("WARNING this is too little gas money, it needs about %s", vm.toString(needed));
    }

    // ---------------------------------------------------------------------------------------------
    // step 2
    // ---------------------------------------------------------------------------------------------

    function _blockLibraries(
        ChainInputs memory c,
        address app,
        uint32 eid
    ) private {
        ILayerZeroEndpointV2 ep = IControlsApp(app).endpoint();
        uint256 delegate =
            _readUint(address(ep), abi.encodeWithSignature("delegates(address)", app));
        require(delegate == uint160(c.safe), "the LayerZero delegate is not the config.json Safe");
        address blocked = LaneReads.blockedLibrary(ep);
        if (LaneReads.sendBlocked(ep, app, eid)) {
            console.log("Send library already blocked: %s", app);
        } else {
            _push(
                c.safe,
                address(ep),
                abi.encodeCall(ep.setSendLibrary, (app, eid, blocked)),
                "setSendLibrary to blockedLibrary"
            );
        }
        address grace = LaneReads.graceLibrary(ep, app, eid);
        if (LaneReads.receiveBlocked(ep, app, eid)) {
            console.log("Receive library already blocked: %s", app);
            if (grace == address(0)) return;
            _push(
                c.safe,
                address(ep),
                abi.encodeCall(ep.setReceiveLibraryTimeout, (app, eid, grace, 0)),
                "setReceiveLibraryTimeout: end the old library's grace period"
            );
        } else {
            // A grace period of 0 also ends one that is still open.
            _push(
                c.safe,
                address(ep),
                abi.encodeCall(ep.setReceiveLibrary, (app, eid, blocked, 0)),
                "setReceiveLibrary to blockedLibrary"
            );
        }
    }

    // ---------------------------------------------------------------------------------------------
    // output
    // ---------------------------------------------------------------------------------------------

    function _printRaw(
        address safe,
        Call[] memory out
    ) private view {
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].from == safe) continue;
            console.log("Send from %s, value 0", out[i].from);
            console.log("  to   %s", out[i].target);
            console.log("  data %s", vm.toString(out[i].data));
        }
    }

    function _writeRaw(
        string memory file,
        address safe,
        Call[] memory out
    ) private {
        string memory list;
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].from == safe) continue;
            list = string.concat(
                list,
                bytes(list).length == 0 ? "" : ",",
                '\n  {"from":"',
                vm.toString(out[i].from),
                '","to":"',
                vm.toString(out[i].target),
                '","value":"0","data":"',
                vm.toString(out[i].data),
                '"}'
            );
        }
        if (bytes(list).length == 0) return;
        vm.writeFile(file, string.concat("[", list, "\n]\n"));
        console.log("Wrote %s", file);
    }
}
