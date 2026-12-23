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
import {ChainInputs, LaneLimit, RoleHolders} from "script/oft-controls/ControlsConfig.sol";
import {DeployControls} from "script/oft-controls/DeployControls.s.sol";
import {UpgradeBatch} from "script/oft-controls/UpgradeBatch.s.sol";

interface IDelegates {
    function delegates(
        address oapp
    ) external view returns (address);
}

/// @notice Shared fork-test plumbing. Each test forks one chain at its latest block, deploys with
/// DeployControls, builds the Safe batch with UpgradeBatch from live state and executes every call
/// as the chain Safe. Tests skip when the chain's RPC env var is not set.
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

    // ERC-7201 slots the new code adds. They must be empty on the live proxies before the upgrade.
    bytes32 internal constant PAUSABLE_UNTIL_SLOT =
        0x297e298dc05105929d8ca10b807082979fcd5337ac991fc8f17dce28e407b000;
    bytes32 internal constant LANE_PAUSE_SLOT =
        0xf5e07c24aa97361d9e28da9bb4acbbff4c757b8632cfb9a116efef5271709000;
    bytes32 internal constant ESCROW_SLOT =
        0xf2658147a7b10195249e4f8aa0b3228ff5a4c05adc743b486607e14ef4c5fb00;
    bytes32 internal constant RATE_LIMIT_SLOT =
        0x050146f76a65e640358d681290bebb001f0fa140a4f9bd93460672f0f8858200;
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
        return true;
    }

    function _config(
        string memory name
    ) internal view returns (ChainInputs memory) {
        return batch.loadChain(vm.readFile("script/oft-controls/config.json"), name);
    }

    /// @dev The decisions the committed config leaves empty, filled with test values.
    function _decide(
        ChainInputs memory c,
        address impl
    ) internal pure {
        c.implementation = impl;
        c.pauseUntilDuration = 8 hours;
        c.escrow = c.safe;
        c.allowlistMode = 1;
        c.roles = RoleHolders({
            pauser: HYPERNATIVE,
            unpauser: c.safe,
            pauserUntil: HYPERNATIVE,
            blacklister: c.safe,
            whitelister: c.safe,
            messageOperator: c.safe,
            nilifier: HYPERNATIVE,
            guardian: HYPERNATIVE
        });
    }

    function _limits(
        uint32[2] memory eids,
        uint256 limit,
        uint256 floor
    ) internal pure returns (LaneLimit[] memory l) {
        l = new LaneLimit[](4);
        for (uint256 i = 0; i < 2; i++) {
            l[2 * i] = LaneLimit(eids[i], false, limit, 4 hours, floor);
            l[2 * i + 1] = LaneLimit(eids[i], true, limit, 4 hours, floor);
        }
    }

    /// @dev Executes every call as the Safe, then checks the builder has nothing left to emit.
    function _executeAsSafe(
        string memory phase,
        ChainInputs memory c
    ) internal returns (uint256 count) {
        UpgradeBatch.Call[] memory calls = batch.build(phase, c);
        count = calls.length;
        for (uint256 i = 0; i < calls.length; i++) {
            vm.prank(c.safe);
            (bool ok, bytes memory ret) = calls[i].target.call(calls[i].data);
            if (!ok) {
                emit log_named_string("failed call", calls[i].note);
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        assertEq(
            batch.build(phase, c).length, 0, string.concat(phase, ": second build is not empty")
        );
    }

    function _assertNamespacesEmpty(
        address proxy
    ) internal view {
        bytes32[5] memory slots =
            [PAUSABLE_UNTIL_SLOT, LANE_PAUSE_SLOT, ESCROW_SLOT, RATE_LIMIT_SLOT, ALLOWLIST_SLOT];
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
        endpoint.lzReceive(origin, app, guid, message, "");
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
        endpoint.lzReceive(origin, app, guid, message, "");
    }
}

interface IPeers {
    function peers(
        uint32 eid
    ) external view returns (bytes32);
}
