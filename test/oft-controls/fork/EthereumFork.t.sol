// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {LaneRateLimiter} from "src/OFT/controls/LaneRateLimiter.sol";
import {PausableUntil} from "src/OFT/controls/PausableUntil.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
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
        _exercisePathwayBlock(c);
        vm.prank(c.safe);
        lockbox.revokePauser(HYPERNATIVE);
        assertFalse(lockbox.hasRole(lockbox.PAUSER_ROLE(), HYPERNATIVE));
    }

    function test_fork_ethereum_migrationFreezeAndSwitch() public {
        if (!_fork("MAINNET_RPC_URL", ETH_EID)) return;
        ChainInputs memory c = _upgrade();
        c.newAdapters[0] = newArb;
        c.newAdapters[1] = newBase;
        assertGt(_executeAsSafe("freeze", c), 0);
        bytes memory closed =
            abi.encodeWithSelector(LaneRateLimiter.OutboundRateLimitExceeded.selector);
        _fundUser(10 ether);
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 1 ether, closed);
        _expectSendRevert(OFT_ADDRESS, BASE_EID, 1 ether, closed);
        _send(OFT_ADDRESS, OP_EID, 1 ether);
        // in-flight messages from the old adapter still land
        _receive(OFT_ADDRESS, ARB_EID, user, 1 ether);

        assertGt(_executeAsSafe("switch", c), 0);
        assertEq(lockbox.peers(ARB_EID), bytes32(uint256(uint160(newArb))));
        assertEq(lockbox.peers(BASE_EID), bytes32(uint256(uint160(newBase))));
        assertEq(lockbox.rateLimit(ARB_EID, false).limit, 100_000 ether);
        assertEq(lockbox.rateLimit(BASE_EID, false).window, 4 hours);
        _send(OFT_ADDRESS, ARB_EID, 1 ether);
    }

    function _upgrade() private returns (ChainInputs memory c) {
        c = _config("ethereum");
        bytes32 before = _snapshot();
        bytes32[] memory slots = _loadSlots(OFT_ADDRESS);
        _assertNamespacesEmpty(OFT_ADDRESS);
        (address impl,) = deployer.deploy(c);
        _decide(c, impl);
        c.rateLimits = _limits([ARB_EID, BASE_EID], 100_000 ether, 10_000 ether);
        c.hasAggregate = true;
        c.aggregateLimit = 150_000 ether;
        c.aggregateWindow = 4 hours;
        assertGt(_executeAsSafe("upgrade", c), 0);
        assertEq(address(uint160(uint256(vm.load(OFT_ADDRESS, IMPLEMENTATION_SLOT)))), impl);
        assertEq(_snapshot(), before, "state changed across the upgrade");
        bytes32[] memory after_ = _loadSlots(OFT_ADDRESS);
        for (uint256 i = 0; i < slots.length; i++) {
            assertEq(after_[i], slots[i], "OpenZeppelin slot changed");
        }
        assertEq(uint256(lockbox.allowlistMode()), uint256(IAllowlist.AllowlistMode.Blacklist));
        assertEq(lockbox.escrow(), c.safe);
        assertEq(lockbox.pauseUntilDuration(), 8 hours);
        assertTrue(lockbox.hasRole(lockbox.GUARDIAN_ROLE(), HYPERNATIVE));
        assertEq(lockbox.aggregateInboundRateLimit().limit, 150_000 ether);
    }

    function _exercisePauses(
        ChainInputs memory c
    ) private {
        _fundUser(10 ether);
        _send(OFT_ADDRESS, ARB_EID, 1 ether);
        vm.prank(HYPERNATIVE);
        lockbox.pauseBridgeUntil();
        bytes memory paused = abi.encodeWithSelector(
            PausableUntil.ContractPausedUntil.selector, lockbox.pausedUntil()
        );
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 1 ether, paused);
        _expectReceiveRevert(OFT_ADDRESS, BASE_EID, user, 1 ether, paused);
        vm.warp(lockbox.pausedUntil() + 1);
        _send(OFT_ADDRESS, ARB_EID, 1 ether);

        vm.prank(HYPERNATIVE);
        lockbox.setLanePaused(ARB_EID, true);
        bytes memory lane = abi.encodeWithSelector(OFTControls.LanePaused.selector, ARB_EID);
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 1 ether, lane);
        _expectReceiveRevert(OFT_ADDRESS, ARB_EID, user, 1 ether, lane);
        _send(OFT_ADDRESS, OP_EID, 1 ether);
        vm.prank(c.safe);
        lockbox.setLanePaused(ARB_EID, false);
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

        _fundUser(200_000 ether);
        bytes memory over =
            abi.encodeWithSelector(LaneRateLimiter.OutboundRateLimitExceeded.selector);
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 100_001 ether, over);
        vm.prank(HYPERNATIVE);
        lockbox.lowerRateLimit(ARB_EID, false, 10_000 ether);
        // earlier sends are still in flight
        _expectSendRevert(OFT_ADDRESS, ARB_EID, 10_000 ether, over);
        vm.expectRevert(LaneRateLimiter.InvalidRateLimit.selector);
        vm.prank(HYPERNATIVE);
        lockbox.lowerRateLimit(ARB_EID, false, 9_999 ether);

        _receive(OFT_ADDRESS, ARB_EID, user, 90_000 ether);
        _receive(OFT_ADDRESS, BASE_EID, user, 59_000 ether);
        _expectReceiveRevert(
            OFT_ADDRESS,
            BASE_EID,
            user,
            2_000 ether,
            abi.encodeWithSelector(LaneRateLimiter.AggregateInboundRateLimitExceeded.selector)
        );
    }

    struct Packet {
        Origin origin;
        bytes32 guid;
        bytes message;
        bytes32 hash;
    }

    /// @dev Builds packet state with the live receive library: p0..p3 verified, p1 executed, so p0
    ///      can be burnt; p2 cleared; p3 nilified; the next nonce skipped.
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

        vm.prank(HYPERNATIVE);
        lockbox.nilify(ARB_EID, peer, p[3].origin.nonce, p[3].hash);
        assertEq(
            endpoint.inboundPayloadHash(OFT_ADDRESS, ARB_EID, peer, p[3].origin.nonce),
            bytes32(type(uint256).max)
        );
        vm.expectRevert();
        endpoint.lzReceive(p[3].origin, OFT_ADDRESS, p[3].guid, p[3].message, "");

        uint64 next = endpoint.inboundNonce(OFT_ADDRESS, ARB_EID, peer) + 1;
        vm.prank(c.safe);
        lockbox.skip(ARB_EID, peer, next);
        assertEq(endpoint.lazyInboundNonce(OFT_ADDRESS, ARB_EID, peer), next);
    }

    function _exercisePathwayBlock(
        ChainInputs memory c
    ) private {
        address sendLib = endpoint.getSendLibrary(OFT_ADDRESS, ARB_EID);
        (address recvLib,) = endpoint.getReceiveLibrary(OFT_ADDRESS, ARB_EID);
        address blocked = _blockedLibrary();
        vm.startPrank(HYPERNATIVE);
        lockbox.blockPathway(ARB_EID, false);
        lockbox.blockPathway(ARB_EID, true);
        vm.stopPrank();
        assertEq(endpoint.getSendLibrary(OFT_ADDRESS, ARB_EID), blocked);
        assertFalse(endpoint.isValidReceiveLibrary(OFT_ADDRESS, ARB_EID, recvLib));
        vm.expectRevert();
        lockbox.quoteSend(_sendParam(ARB_EID, 1 ether), false);

        vm.startPrank(c.safe); // the Safe is the delegate and restores the pinned libraries
        endpoint.setSendLibrary(OFT_ADDRESS, ARB_EID, sendLib);
        endpoint.setReceiveLibrary(OFT_ADDRESS, ARB_EID, recvLib, 0);
        vm.stopPrank();
        _send(OFT_ADDRESS, ARB_EID, 1 ether);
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
                lockbox.enforcedOptions(ARB_EID, 1),
                lockbox.enforcedOptions(OP_EID, 2),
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

    function _blockedLibrary() private view returns (address) {
        (, bytes memory ret) = ENDPOINT.staticcall(abi.encodeWithSignature("blockedLibrary()"));
        return abi.decode(ret, (address));
    }

    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
}
