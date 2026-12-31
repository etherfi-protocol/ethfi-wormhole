// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {CutOffChain} from "script/oft-controls/CutOffChain.s.sol";
import {BuilderTestBase} from "test/oft-controls/BuilderTestBase.sol";
import {LegacyOApp} from "test/oft-controls/mocks/LegacyOApp.sol";

/// @notice CutOffChain on an upgraded lockbox: the calls close the lane and only that lane.
contract CutOffChainEthereumTest is BuilderTestBase {
    string internal constant BASE = "cache/oft-controls-test/cut-off/ethereum";
    CutOffChain internal cutOff;
    EtherfiOFTAdapterUpgradeable internal app;

    function setUp() public {
        _setUpEthereum();
        _execute("upgrade");
        app = EtherfiOFTAdapterUpgradeable(c.oapp);
        cutOff = new CutOffChain();
    }

    function test_plan_pausesFirstThenBlocksBothLibraries() public {
        CutOffChain.Plan memory p = cutOff.plan(c, ARB_EID);
        assertTrue(p.upgraded);
        assertEq(p.lanes, 1);
        assertEq(p.pause.length, 2, "one call per live pauser");
        assertEq(p.pause[0].from, pauser);
        assertEq(p.pause[1].from, safe);
        assertEq(p.pause[0].data, abi.encodeCall(app.setLanePaused, (ARB_EID, true)));
        assertEq(p.libraries.length, 2);

        // Planning leaves the pause state alone. Either pauser alone closes the lane.
        assertFalse(app.isLanePaused(ARB_EID));
        vm.prank(pauser);
        (bool ok,) = p.pause[0].target.call(p.pause[0].data);
        assertTrue(ok);
        assertTrue(app.isLanePaused(ARB_EID));
        assertFalse(app.isLanePaused(BASE_EID));
        assertEq(endpoint.getSendLibrary(c.oapp, BASE_EID), address(msgLib));
    }

    function test_plan_emitsOnlyWhatChangesSomething() public {
        vm.prank(pauser);
        app.setLanePaused(ARB_EID, true);
        address blocked = endpoint.blockedLibrary();
        vm.prank(safe);
        endpoint.setSendLibrary(c.oapp, ARB_EID, blocked);
        CutOffChain.Plan memory p = cutOff.plan(c, ARB_EID);
        assertEq(p.pause.length, 0);
        assertEq(p.libraries.length, 1);
        assertEq(
            p.libraries[0].data,
            abi.encodeCall(endpoint.setReceiveLibrary, (c.oapp, ARB_EID, blocked, 0))
        );
        // Planning already applied step 2 to this chain state, so a second plan is empty.
        p = cutOff.plan(c, ARB_EID);
        assertEq(p.pause.length + p.libraries.length, 0);
    }

    /// @dev Unpausing the whole bridge later must not reopen the lane to the compromised chain.
    function test_plan_pausesTheLaneUnderAWholeBridgePause() public {
        vm.prank(pauser);
        app.setLanePaused(0, true);
        assertEq(cutOff.plan(c, ARB_EID).pause.length, 2);
    }

    function test_plan_endsAnOpenGracePeriod() public {
        address blocked = endpoint.blockedLibrary();
        vm.startPrank(safe);
        endpoint.setSendLibrary(c.oapp, ARB_EID, blocked);
        endpoint.setReceiveLibrary(c.oapp, ARB_EID, blocked, 100); // blocked, with 100 blocks of grace
        vm.stopPrank();
        bytes32 peer = app.peers(ARB_EID);
        _verify(c.oapp, ARB_EID, peer, bob, 1 ether); // the old library still verifies

        CutOffChain.Plan memory p = cutOff.plan(c, ARB_EID); // applies step 2 to this chain state
        assertEq(p.libraries.length, 1);
        assertEq(
            p.libraries[0].data,
            abi.encodeCall(endpoint.setReceiveLibraryTimeout, (c.oapp, ARB_EID, address(msgLib), 0))
        );
        assertFalse(endpoint.isValidReceiveLibrary(c.oapp, ARB_EID, address(msgLib)));
        assertEq(cutOff.plan(c, ARB_EID).libraries.length, 0);
    }

    function test_plan_readsLanesFromTheChain() public {
        assertEq(cutOff.plan(c, 30332).lanes, 0, "no peer, no lane");
        vm.startPrank(safe);
        app.setPeer(30332, remotePeer); // a lane that config.json does not name
        app.setPeer(ARB_EID, bytes32(0));
        vm.stopPrank();
        endpoint.setDefaultSendLibrary(30332, address(msgLib));
        endpoint.setDefaultReceiveLibrary(30332, address(msgLib), 0);
        assertEq(cutOff.plan(c, 30332).lanes, 1);
        assertEq(cutOff.plan(c, ARB_EID).lanes, 0);
    }

    function test_plan_failsWhenNobodyCanPause() public {
        bytes32 role = app.PAUSER_ROLE();
        vm.startPrank(safe);
        app.revokeRole(role, pauser);
        app.revokeRole(role, safe);
        vm.stopPrank();
        vm.expectRevert(bytes("nobody holds PAUSER_ROLE"));
        cutOff.plan(c, ARB_EID);
    }

    function test_plan_failsWhenTheSafeIsNotTheDelegate() public {
        vm.prank(safe);
        app.setDelegate(stranger);
        vm.expectRevert(bytes("the LayerZero delegate is not the config.json Safe"));
        cutOff.plan(c, ARB_EID);
    }

    function test_files_splitBySenderAndClear() public {
        vm.createDir("cache/oft-controls-test/cut-off", true);
        CutOffChain.Plan memory p = cutOff.plan(c, ARB_EID);
        cutOff.writeFiles(BASE, c, p);
        string memory raw = vm.readFile(string.concat(BASE, "-1-pause-raw.json"));
        assertEq(vm.parseJsonAddress(raw, "[0].from"), pauser);
        assertEq(vm.parseJsonAddress(raw, "[0].to"), c.oapp);
        assertEq(vm.parseJsonString(raw, "[0].value"), "0");
        assertEq(vm.parseJsonBytes(raw, "[0].data"), p.pause[0].data);
        assertFalse(vm.keyExistsJson(raw, "[1]"), "the Safe has its own file");
        string memory pause = vm.readFile(string.concat(BASE, "-1-pause-safe.json"));
        assertEq(vm.parseJsonBytes(pause, ".transactions[0].data"), p.pause[1].data);
        string memory libs = vm.readFile(string.concat(BASE, "-2-block-libraries-safe.json"));
        assertEq(vm.parseJsonAddress(libs, ".transactions[1].to"), address(endpoint));
        assertEq(vm.parseJsonBytes(libs, ".transactions[1].data"), p.libraries[1].data);
        cutOff.clearFiles(BASE);
        assertFalse(vm.isFile(string.concat(BASE, "-1-pause-raw.json")));
        assertFalse(vm.isFile(string.concat(BASE, "-1-pause-safe.json")));
        assertFalse(vm.isFile(string.concat(BASE, "-2-block-libraries-safe.json")));
    }

    /// @dev Undo, as the README lists it: pinned libraries back, then unpause.
    function test_undo_reopensTheLane() public {
        CutOffChain.Plan memory p = cutOff.plan(c, ARB_EID); // step 2 is applied by the plan
        cutOff.simulate(p.pause);
        _expectSendRevert(
            c.oapp,
            alice,
            ARB_EID,
            0,
            abi.encodeWithSelector(LanePause.LanePaused.selector, ARB_EID)
        );
        vm.startPrank(safe);
        endpoint.setSendLibrary(c.oapp, ARB_EID, address(msgLib));
        endpoint.setReceiveLibrary(c.oapp, ARB_EID, address(msgLib), 0);
        app.setLanePaused(ARB_EID, false);
        vm.stopPrank();
        _send(c.oapp, alice, ARB_EID, 0);
    }
}

/// @notice CutOffChain on an L2, before and after the switch, and on contracts without a lane pause.
contract CutOffChainL2Test is BuilderTestBase {
    CutOffChain internal cutOff;

    function setUp() public {
        _setUpArbitrum();
        cutOff = new CutOffChain();
    }

    function test_plan_coversBothAdaptersBeforeTheSwitch() public {
        _execute("upgrade");
        // The local copy of the live adapter has the lane pause, so it needs its own pauser.
        EtherfiMintBurnOFTAdapter old = EtherfiMintBurnOFTAdapter(c.oldAdapter);
        bytes32 guardianRole = old.GUARDIAN_ROLE();
        bytes32 pauserRole = old.PAUSER_ROLE();
        vm.startPrank(safe);
        old.grantRole(guardianRole, safe);
        old.grantRole(pauserRole, pauser);
        vm.stopPrank();
        CutOffChain.Plan memory p = cutOff.plan(c, ETH_EID);
        assertEq(p.lanes, 2);
        assertEq(p.pause[0].target, c.oldAdapter);
        assertEq(p.pause[1].target, c.newAdapter);
        assertEq(p.libraries.length, 4);
    }

    function test_plan_coversTheNewAdapterAfterTheSwitch() public {
        _execute("upgrade");
        _execute("freeze");
        _execute("switch");
        CutOffChain.Plan memory p = cutOff.plan(c, BASE_EID);
        assertEq(p.lanes, 1);
        assertEq(p.pause[0].target, c.newAdapter);
        assertEq(cutOff.plan(c, SCROLL_EID).lanes, 0, "the new adapter has no Scroll lane");
    }

    function test_plan_withoutLanePauseFallsBackToTheTokenPause() public {
        LegacyOApp old = _legacy();
        vm.prank(safe);
        EthfiL2Token(c.token).setMinter(address(old));
        CutOffChain.Plan memory p = cutOff.plan(c, ETH_EID);
        assertFalse(p.upgraded);
        assertEq(p.pause.length, 1);
        assertEq(p.pause[0].from, pauser);
        assertEq(p.pause[0].target, c.token);
        assertEq(p.pause[0].data, abi.encodeWithSignature("pause()"));
        assertEq(p.libraries.length, 2, "libraries are blocked before the upgrade too");

        vm.prank(pauser);
        EthfiL2Token(c.token).pause();
        assertEq(cutOff.plan(c, ETH_EID).pause.length, 0, "already paused");
    }

    function test_plan_onOptimismBeforeTheUpgradeOnlyBlocksLibraries() public {
        c.oapp = address(_legacy());
        c.token = address(0);
        c.newAdapter = address(0);
        c.eid = OP_EID;
        CutOffChain.Plan memory p = cutOff.plan(c, ETH_EID);
        assertFalse(p.upgraded);
        assertEq(p.pause.length, 0);
        assertEq(p.libraries.length, 2);
        address blocked = endpoint.blockedLibrary();
        assertEq(endpoint.getSendLibrary(c.oapp, ETH_EID), blocked);
        (address receiveLib,) = endpoint.getReceiveLibrary(c.oapp, ETH_EID);
        assertEq(receiveLib, blocked);
    }

    function _legacy() private returns (LegacyOApp app) {
        app = new LegacyOApp(address(endpoint), safe);
        app.setPeer(ETH_EID, remotePeer);
    }
}
