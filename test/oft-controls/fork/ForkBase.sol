// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {
    ILayerZeroEndpointV2,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {
    IOFT,
    SendParam,
    MessagingFee,
    MessagingReceipt
} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {BatchBase} from "script/oft-controls/BatchBase.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {CutOffChain} from "script/oft-controls/CutOffChain.s.sol";
import {DeployControls} from "script/oft-controls/DeployControls.s.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {LaneReads} from "script/oft-controls/LaneReads.sol";
import {UpgradeBatch} from "script/oft-controls/UpgradeBatch.s.sol";

interface IDelegates {
    function delegates(
        address oapp
    ) external view returns (address);
}

/// @notice Shared fork-test plumbing. Each test forks one chain at its latest block, deploys with
/// DeployControls, builds the Safe batch with UpgradeBatch from live state and executes every call as
/// the account that signs it. Deliveries get only the gas the source chain pays for, and isolation
/// makes each one start from cold storage. Tests skip when the chain's RPC env var is not set.
/// Limits and roles come from config.test.json. Nothing is written to the output folder.
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
abstract contract ForkBase is Test {
    address internal constant ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;
    address internal constant HYPERNATIVE = 0x9AF1298993DC1f397973C62A5D47a284CF76844D;
    address internal constant OFT_ADDRESS = 0xe0080d2F853ecDdbd81A643dC10DA075Df26fD3f;
    uint32 internal constant ETH_EID = 30101;
    uint32 internal constant ARB_EID = 30110;
    uint32 internal constant OP_EID = 30111;
    uint32 internal constant BASE_EID = 30184;
    uint32 internal constant SCROLL_EID = 30214;
    uint256 internal constant SD_UNIT = 1e12;
    uint256 internal constant RECEIVE_GAS = 280_000; // what the upgrade batch enforces

    uint256 internal constant AGGREGATE_INBOUND_ID = 1 << 32;

    // ERC-7201 slots the new code adds. They must be empty on the live proxies before the upgrade.
    bytes32 internal constant LANE_PAUSE_SLOT =
        0x577f33f768867bf7be7ab5578f7e38d2935e0b65c888fda3acd8a5012107ba00;
    bytes32 internal constant CREDIT_REDIRECT_SLOT =
        0xb868bd7fc06fef88c81262b11fe9b85cff6f00e2736baf361fa258c33ba8cd00;
    bytes32 internal constant RATE_LIMITER_SLOT =
        0xfc4b3847e0649a09792d4c694ef28e20c43dde62a8b3de98eff85ccb4e1f3000;
    bytes32 internal constant ALLOWLIST_SLOT =
        0xa9f917c522fb3fd8673bbc655e92a5c1f1ee3df7bf7ad06a1821b937d0205e00;
    // OpenZeppelin namespaces the live code already uses. They must not change across the upgrade.
    bytes32 internal constant INITIALIZABLE_SLOT =
        0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;
    bytes32 internal constant OWNABLE_SLOT =
        0x9016d09d72d40fdae2fd8ceac6b6234c7706214fd39c1cd1e609a0528c199300;
    bytes32 internal constant PAUSABLE_SLOT =
        0xcd5ed15c6e187e77e9aee88184c21f4f2182ab5827cb3b7e07fbedcd63f03300;
    bytes32 internal constant ERC20_SLOT =
        0x52c63247e1f47db19d5ce0460030c497f067ca4cebf71ba98eeadabe20bace00;
    bytes32 internal constant ACCESS_CONTROL_SLOT =
        0x02dd7bc7dec4dceedda775e58dd541e08a116c6c53815c0bd028192f7b626800;

    ILayerZeroEndpointV2 internal endpoint = ILayerZeroEndpointV2(ENDPOINT);
    DeployControls internal deployer;
    UpgradeBatch internal batch;
    ExecutorMock internal executor;
    address internal user = makeAddr("user");
    uint256 private guidCounter;

    /// @dev Forks `rpcVar` or skips the test. Returns false when skipped.
    function _fork(
        string memory rpcVar,
        uint32 expectedEid
    ) internal returns (bool) {
        string memory rpc = vm.envOr(rpcVar, string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return false;
        }
        vm.createSelectFork(rpc);
        assertEq(endpoint.eid(), expectedEid, "wrong chain");
        emit log_named_uint("fork block", block.number);
        deployer = new DeployControls();
        batch = new UpgradeBatch();
        executor = new ExecutorMock();
        return true;
    }

    function _config(
        string memory name
    ) internal view returns (ChainInputs memory) {
        return batch.loadChain(vm.readFile("test/oft-controls/config.test.json"), name);
    }

    /// @dev Executes every call as the account that signs it, then checks the builder has nothing left
    ///      to emit.
    function _execute(
        string memory phase,
        ChainInputs memory c
    ) internal returns (uint256 count) {
        BatchBase.Call[] memory calls = batch.build(phase, c);
        count = calls.length;
        batch.simulate(calls);
        _assertNothingLeft(phase, c);
    }

    function _assertNothingLeft(
        string memory phase,
        ChainInputs memory c
    ) internal {
        assertEq(batch.build(phase, c).length, 0, string.concat(phase, ": still has calls"));
    }

    /// @dev Runs CutOffChain for `eid` on the live lane of `app`, applies one pause call and checks the
    ///      lane is closed. Runs on a snapshot and rolls it back.
    function _assertCutOff(
        ChainInputs memory c,
        address app,
        uint32 eid
    ) internal {
        uint256 snapshot = vm.snapshot();
        CutOffChain.Plan memory p = new CutOffChain().plan(c, eid);
        assertTrue(p.upgraded);
        assertEq(p.lanes, 1);
        assertEq(p.pause.length, 2, "Hypernative and the Safe");
        assertEq(p.libraries.length, 2);
        vm.prank(p.pause[0].from);
        (bool ok,) = p.pause[0].target.call(p.pause[0].data);
        assertTrue(ok);
        _expectSendRevert(
            app, eid, 1 ether, abi.encodeWithSelector(LanePause.LanePaused.selector, eid)
        );
        vm.revertTo(snapshot);
    }

    /// @dev Both message types on every lane in `eids` pay for RECEIVE_GAS on the destination.
    function _assertReceiveGas(
        address app,
        uint32[] memory eids
    ) internal view {
        bytes memory option =
            abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), uint128(RECEIVE_GAS));
        for (uint256 i = 0; i < eids.length; i++) {
            if (eids[i] == SCROLL_EID) continue; // nothing on Scroll changes
            assertEq(IOptions(app).enforcedOptions(eids[i], 1), option, "send option");
            assertEq(IOptions(app).enforcedOptions(eids[i], 2), option, "compose option");
        }
    }

    /// @dev Upgrade alone, without the rate-limit configs from the same batch, stops `eid`: an
    ///      unconfigured LayerZero 4.0.27 id has 0 available. Runs on a snapshot and rolls it back.
    function _assertUpgradeAloneBlocks(
        ChainInputs memory c,
        address app,
        uint32 eid
    ) internal {
        BatchBase.Call[] memory calls = batch.build("upgrade", c);
        assertEq(calls[0].note, "upgradeToAndCall");
        uint256 snapshot = vm.snapshot();
        vm.prank(c.safe);
        (bool ok,) = calls[0].target.call(calls[0].data);
        assertTrue(ok, "upgrade call failed");
        bytes memory closed =
            abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 0, 1 ether);
        _expectSendRevert(app, eid, 1 ether, closed);
        _expectReceiveRevert(app, eid, user, 1 ether, closed);
        vm.revertTo(snapshot);
    }

    /// @dev quoteSend and send, then a verified inbound packet, on every lane in `eids`. Sends to
    ///      Scroll already revert at the live executor (Executor_EidNotSupported) before the upgrade,
    ///      so on that lane only the inbound path is exercised and the executor revert is checked.
    function _assertLanesBridge(
        address app,
        uint32[] memory eids
    ) internal {
        for (uint256 i = 0; i < eids.length; i++) {
            if (eids[i] == SCROLL_EID) {
                vm.expectRevert(
                    abi.encodeWithSignature("Executor_EidNotSupported(uint32)", SCROLL_EID)
                );
                IOFT(app).quoteSend(_sendParam(SCROLL_EID, 1 ether), false);
            } else {
                _send(app, eids[i], 1 ether);
            }
            _receive(app, eids[i], user, 1 ether);
        }
    }

    function _assertNamespacesEmpty(
        address proxy
    ) internal view {
        bytes32[4] memory slots =
            [LANE_PAUSE_SLOT, CREDIT_REDIRECT_SLOT, RATE_LIMITER_SLOT, ALLOWLIST_SLOT];
        for (uint256 i = 0; i < slots.length; i++) {
            for (uint256 j = 0; j < 6; j++) {
                assertEq(
                    vm.load(proxy, bytes32(uint256(slots[i]) + j)),
                    bytes32(0),
                    "new namespace slot in use"
                );
            }
        }
    }

    function _loadSlots(
        address proxy
    ) internal view returns (bytes32[] memory out) {
        bytes32[5] memory slots =
            [INITIALIZABLE_SLOT, OWNABLE_SLOT, PAUSABLE_SLOT, ERC20_SLOT, ACCESS_CONTROL_SLOT];
        out = new bytes32[](slots.length * 3);
        for (uint256 i = 0; i < slots.length; i++) {
            for (uint256 j = 0; j < 3; j++) {
                out[i * 3 + j] = vm.load(proxy, bytes32(uint256(slots[i]) + j));
            }
        }
    }

    function _sendParam(
        uint32 dstEid,
        uint256 amount
    ) internal view returns (SendParam memory) {
        return SendParam(dstEid, bytes32(uint256(uint160(user))), amount, amount, "", "", "");
    }

    /// @dev quoteSend and send through the live endpoint and send library.
    function _send(
        address app,
        uint32 dstEid,
        uint256 amount
    ) internal returns (MessagingReceipt memory receipt) {
        SendParam memory param = _sendParam(dstEid, amount);
        MessagingFee memory fee = IOFT(app).quoteSend(param, false);
        assertGt(fee.nativeFee, 0, "quote");
        vm.deal(user, fee.nativeFee);
        vm.prank(user);
        (receipt,) = IOFT(app).send{value: fee.nativeFee}(param, fee, user);
        assertNotEq(receipt.guid, bytes32(0));
    }

    function _expectSendRevert(
        address app,
        uint32 dstEid,
        uint256 amount,
        bytes memory err
    ) internal {
        SendParam memory param = _sendParam(dstEid, amount);
        MessagingFee memory fee = MessagingFee(1 ether, 0);
        vm.deal(user, fee.nativeFee);
        vm.prank(user);
        vm.expectRevert(err);
        IOFT(app).send{value: fee.nativeFee}(param, fee, user);
    }

    /// @dev Verifies an inbound OFT packet as the app's live receive library.
    function _verify(
        address app,
        uint32 srcEid,
        address to,
        uint256 amountLD
    ) internal returns (Origin memory origin, bytes32 guid, bytes memory message) {
        bytes32 sender = IPeers(app).peers(srcEid);
        origin = Origin(srcEid, sender, endpoint.inboundNonce(app, srcEid, sender) + 1);
        guid = keccak256(abi.encode("ethfi-fork", ++guidCounter));
        message = abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amountLD / SD_UNIT));
        (address lib,) = endpoint.getReceiveLibrary(app, srcEid);
        vm.prank(lib);
        endpoint.verify(origin, app, keccak256(abi.encodePacked(guid, message)));
    }

    function _receive(
        address app,
        uint32 srcEid,
        address to,
        uint256 amountLD
    ) internal {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, srcEid, to, amountLD);
        executor.deliver{gas: 2_000_000}(endpoint, origin, app, guid, message, RECEIVE_GAS);
    }

    function _expectReceiveRevert(
        address app,
        uint32 srcEid,
        address to,
        uint256 amountLD,
        bytes memory err
    ) internal {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, srcEid, to, amountLD);
        vm.expectRevert(err);
        executor.deliver{gas: 2_000_000}(endpoint, origin, app, guid, message, RECEIVE_GAS);
    }
}

interface IPeers {
    function peers(
        uint32 eid
    ) external view returns (bytes32);
}

interface IOptions {
    function enforcedOptions(
        uint32 eid,
        uint16 msgType
    ) external view returns (bytes memory);
}

/// @dev Delivers as the LayerZero executor does: `lzReceive` gets a fixed amount of gas.
contract ExecutorMock {
    function deliver(
        ILayerZeroEndpointV2 endpoint,
        Origin calldata origin,
        address app,
        bytes32 guid,
        bytes calldata message,
        uint256 gasLimit
    ) external {
        endpoint.lzReceive{gas: gasLimit}(origin, app, guid, message, "");
    }
}
