// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {ChainInputs, LaneLimit} from "script/oft-controls/ControlsConfig.sol";
import {LaneReads} from "script/oft-controls/LaneReads.sol";
import {ForkBase, IDelegates} from "test/oft-controls/fork/ForkBase.sol";

/// @notice Ethereum lockbox: Safe upgrade, state carry-over, every control against the live
///         endpoint, and the freeze and switch phases of the L2 adapter migration.
contract EthereumForkTest is ForkBase {
    address internal constant ETHFI = 0xFe0c30065B384F05761f15d0CC899D4F9F9Cc0eB;
    EtherfiOFTAdapterUpgradeable internal lockbox = EtherfiOFTAdapterUpgradeable(OFT_ADDRESS);
    address internal newArb = makeAddr("newArbitrumAdapter");
    address internal newBase = makeAddr("newBaseAdapter");

    function test_fork_ethereum_upgradeKeepsStateAndControlsWork() public {
        if (!_fork("MAINNET_RPC_URL", ETH_EID)) return;
        ChainInputs memory c = _upgrade();
        _exercisePauses(c);
        _exerciseAllowlistAndLimits(c);
        _exerciseChannelOps(c);
        _assertCutOff(c, OFT_ADDRESS, ARB_EID);
        // F11: the guardian, which is the Safe, revokes a pauser with the standard revokeRole.
        bytes32 pauserRole = lockbox.PAUSER_ROLE();
        vm.prank(c.safe);
        lockbox.revokeRole(pauserRole, HYPERNATIVE);
        assertFalse(lockbox.hasRole(pauserRole, HYPERNATIVE));
    }

    function test_fork_ethereum_migrationFreezeAndSwitch() public {
        if (!_fork("MAINNET_RPC_URL", ETH_EID)) return;
        ChainInputs memory c = _config("ethereum");
        (c.implementation,) = deployer.deploy(c);
        c.newAdapters[0] = newArb;
        c.newAdapters[1] = newBase;
        vm.expectRevert(bytes("the upgrade phase still has calls to execute"));
        batch.build("freeze", c);
        _execute("upgrade", c);
        vm.expectRevert(bytes("lane still sends, run the freeze phase first: 30110"));
        batch.build("switch", c);

        assertEq(_execute("freeze", c), 2);
        bytes memory closed = abi.encodeWithSelector(Errors.LZ_NotImplemented.selector);
        _fundUser(10 ether);
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 1 ether, closed);
        _expectSendRevert(OFT_ADDRESS, BASE_EID, 1 ether, closed);
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 0, closed); // an empty message does not pass either
        _send(OFT_ADDRESS, OP_EID, 1 ether);
        _assertNothingLeft("upgrade", c); // a repeat does not reopen the frozen lanes
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 1 ether, closed);

        // A message from the old adapter that is verified but not executed holds the switch back.
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(OFT_ADDRESS, ARB_EID, user, 1 ether);
        vm.expectRevert(bytes("messages are verified but not executed from 30110"));
        batch.build("switch", c);
        endpoint.lzReceive(origin, OFT_ADDRESS, guid, message, "");

        assertEq(_execute("switch", c), 4);
        assertEq(lockbox.peers(ARB_EID), bytes32(uint256(uint160(newArb))));
        assertEq(lockbox.peers(BASE_EID), bytes32(uint256(uint160(newBase))));
        _assertNothingLeft("upgrade", c);
        _assertNothingLeft("freeze", c); // a repeat does not close the switched lanes
        _send(OFT_ADDRESS, ARB_EID, 1 ether);
        _send(OFT_ADDRESS, BASE_EID, 1 ether);
        _receive(OFT_ADDRESS, ARB_EID, user, 1 ether);
    }

    function _upgrade() private returns (ChainInputs memory c) {
        c = _config("ethereum");
        bytes32 before = _snapshot();
        bytes32[] memory slots = _loadSlots(OFT_ADDRESS);
        _assertNamespacesEmpty(OFT_ADDRESS);
        (address impl,) = deployer.deploy(c);
        c.implementation = impl;
        _fundUser(10 ether);
        _assertUpgradeAloneBlocks(c, OFT_ADDRESS, ARB_EID);
        _assertMissingLimitRejected(c);
        assertGt(_execute("upgrade", c), 0);
        assertEq(address(uint160(uint256(vm.load(OFT_ADDRESS, IMPLEMENTATION_SLOT)))), impl);
        assertEq(_snapshot(), before, "state changed across the upgrade");
        bytes32[] memory after_ = _loadSlots(OFT_ADDRESS);
        assertEq(uint256(after_[0]), 2, "initialized version");
        for (uint256 i = 1; i < slots.length; i++) {
            assertEq(after_[i], slots[i], "OpenZeppelin slot changed");
        }
        assertEq(uint256(lockbox.allowlistMode()), uint256(IAllowlist.AllowlistMode.Blacklist));
        assertEq(lockbox.creditRedirectConfig().escrow, c.safe);
        assertTrue(lockbox.hasRole(lockbox.GUARDIAN_ROLE(), c.safe));
        assertEq(lockbox.getRoleAdmin(lockbox.PAUSER_ROLE()), lockbox.GUARDIAN_ROLE());
        assertTrue(lockbox.hasRole(lockbox.PAUSER_ROLE(), c.safe), "second pauser");
        uint32[] memory lanes = LaneReads.livePeers(OFT_ADDRESS);
        _assertReceiveGas(OFT_ADDRESS, lanes);
        assertEq(lanes.length, 4, "Arbitrum, Optimism, Base and Scroll");
        _assertLanesBridge(OFT_ADDRESS, lanes); // right after the upgrade batch
        assertEq(lockbox.rateLimits(AGGREGATE_INBOUND_ID).inboundLimit, 150_000 ether);
    }

    function _exercisePauses(
        ChainInputs memory c
    ) private {
        _fundUser(10 ether);
        _send(OFT_ADDRESS, ARB_EID, 1 ether);
        vm.prank(HYPERNATIVE); // the live PAUSER
        lockbox.pauseBridge();
        bytes memory paused = abi.encodeWithSignature("EnforcedPause()");
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 1 ether, paused);
        _expectReceiveRevert(OFT_ADDRESS, BASE_EID, user, 1 ether, paused);
        vm.prank(c.safe); // the live UNPAUSER
        lockbox.unpauseBridge();

        vm.prank(HYPERNATIVE);
        lockbox.setLanePaused(ARB_EID, true);
        bytes memory lane = abi.encodeWithSelector(LanePause.LanePaused.selector, ARB_EID);
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 1 ether, lane);
        _expectReceiveRevert(OFT_ADDRESS, ARB_EID, user, 1 ether, lane);
        _send(OFT_ADDRESS, OP_EID, 1 ether);
        vm.prank(c.safe);
        lockbox.setLanePaused(ARB_EID, false);
        _send(OFT_ADDRESS, ARB_EID, 1 ether);
    }

    function _exerciseAllowlistAndLimits(
        ChainInputs memory c
    ) private {
        uint256 escrowBefore = IERC20Metadata(ETHFI).balanceOf(c.safe);
        address blocked = makeAddr("blocked");
        vm.prank(c.safe);
        lockbox.setBlacklisted(_params(blocked));
        _receive(OFT_ADDRESS, ARB_EID, blocked, 3 ether);
        assertEq(
            IERC20Metadata(ETHFI).balanceOf(c.safe), escrowBefore + 3 ether, "credit not escrowed"
        );
        assertEq(IERC20Metadata(ETHFI).balanceOf(blocked), 0);

        // F7: per-lane limit through the live endpoint.
        _fundUser(200_000 ether);
        (, uint256 outAvailable,,) = lockbox.getRateLimitUsages(ARB_EID);
        _expectSendRevert(
            OFT_ADDRESS, ARB_EID, 100_001 ether, _rateLimitExceeded(outAvailable, 100_001 ether)
        );

        // F10: the aggregate id caps what all lanes together unlock.
        _receive(OFT_ADDRESS, ARB_EID, user, 90_000 ether);
        _receive(OFT_ADDRESS, BASE_EID, user, 59_000 ether);
        (,,, uint256 inAvailable) = lockbox.getRateLimitUsages(AGGREGATE_INBOUND_ID);
        assertLt(inAvailable, 2_000 ether);
        _expectReceiveRevert(
            OFT_ADDRESS, BASE_EID, user, 2_000 ether, _rateLimitExceeded(inAvailable, 2_000 ether)
        );
    }

    struct Packet {
        Origin origin;
        bytes32 guid;
        bytes message;
        bytes32 hash;
    }

    /// @dev Builds packet state with the live receive library: p0..p3 verified, p1 executed, so p0
    ///      can be burnt; p2 cleared; p3 nilified.
    function _exerciseChannelOps(
        ChainInputs memory c
    ) private {
        bytes32 peer = lockbox.peers(ARB_EID);
        Packet[] memory p = new Packet[](4);
        for (uint256 i = 0; i < 4; i++) {
            (p[i].origin, p[i].guid, p[i].message) = _verify(OFT_ADDRESS, ARB_EID, user, 1 ether);
            p[i].hash = keccak256(abi.encodePacked(p[i].guid, p[i].message));
        }
        endpoint.lzReceive(p[1].origin, OFT_ADDRESS, p[1].guid, p[1].message, "");

        vm.expectRevert(_unauthorized(HYPERNATIVE, lockbox.MESSAGE_OPERATOR_ROLE()));
        vm.prank(HYPERNATIVE);
        lockbox.burn(ARB_EID, peer, p[0].origin.nonce, p[0].hash);
        vm.startPrank(c.safe);
        lockbox.burn(ARB_EID, peer, p[0].origin.nonce, p[0].hash);
        lockbox.clear(p[2].origin, p[2].guid, p[2].message);
        vm.stopPrank();
        assertEq(
            endpoint.inboundPayloadHash(OFT_ADDRESS, ARB_EID, peer, p[0].origin.nonce), bytes32(0)
        );
        assertEq(
            endpoint.inboundPayloadHash(OFT_ADDRESS, ARB_EID, peer, p[2].origin.nonce), bytes32(0)
        );

        vm.prank(c.safe);
        lockbox.nilify(ARB_EID, peer, p[3].origin.nonce, p[3].hash);
        assertEq(
            endpoint.inboundPayloadHash(OFT_ADDRESS, ARB_EID, peer, p[3].origin.nonce),
            bytes32(type(uint256).max)
        );
        vm.expectRevert();
        endpoint.lzReceive(p[3].origin, OFT_ADDRESS, p[3].guid, p[3].message, "");
    }

    function _snapshot() private view returns (bytes32) {
        IERC20Metadata token = IERC20Metadata(ETHFI);
        bytes32 tokenState = keccak256(
            abi.encode(
                token.name(),
                token.symbol(),
                token.decimals(),
                token.totalSupply(),
                token.balanceOf(OFT_ADDRESS)
            )
        );
        return keccak256(abi.encode(tokenState, _appState(), _roleState()));
    }

    function _appState() private view returns (bytes32) {
        return keccak256(
            abi.encode(
                lockbox.owner(),
                IDelegates(ENDPOINT).delegates(OFT_ADDRESS),
                [
                    lockbox.peers(ARB_EID),
                    lockbox.peers(OP_EID),
                    lockbox.peers(BASE_EID),
                    lockbox.peers(SCROLL_EID)
                ],
                lockbox.enforcedOptions(SCROLL_EID, 1),
                lockbox.enforcedOptions(SCROLL_EID, 2),
                lockbox.paused()
            )
        );
    }

    function _roleState() private view returns (bytes32) {
        address safe = 0x2aCA71020De61bb532008049e1Bd41E451aE8AdC;
        return keccak256(
            abi.encode(
                lockbox.hasRole(bytes32(0), safe),
                lockbox.hasRole(keccak256("PAUSER_ROLE"), HYPERNATIVE),
                lockbox.hasRole(keccak256("UNPAUSER_ROLE"), safe)
            )
        );
    }

    /// @dev The builder refuses to emit an upgrade batch while a live lane has no rate-limit entry.
    function _assertMissingLimitRejected(
        ChainInputs memory c
    ) private {
        LaneLimit[] memory full = c.rateLimits;
        LaneLimit[] memory partial_ = new LaneLimit[](full.length - 1);
        uint256 n;
        for (uint256 i = 0; i < full.length; i++) {
            if (full[i].id != SCROLL_EID) partial_[n++] = full[i];
        }
        c.rateLimits = partial_;
        vm.expectRevert(bytes("config.json has no rate limit on ethereum for id 30214"));
        batch.build("upgrade", c);
        c.rateLimits = full;
    }

    function _rateLimitExceeded(
        uint256 available,
        uint256 requested
    ) private pure returns (bytes memory) {
        return abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, available, requested);
    }

    function _fundUser(
        uint256 amount
    ) private {
        deal(ETHFI, user, amount);
        vm.prank(user);
        IERC20Metadata(ETHFI).approve(OFT_ADDRESS, type(uint256).max);
    }

    function _params(
        address who
    ) private pure returns (IAllowlist.SetAllowlistParam[] memory p) {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(who, true);
    }

    function _unauthorized(
        address account,
        bytes32 role
    ) private pure returns (bytes memory) {
        return
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)", account, role
            );
    }

    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
}
