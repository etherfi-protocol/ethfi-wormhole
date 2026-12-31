// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {OFTUpgradeable} from "src/OFT/OFTUpgradeable.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {ForkBase, IDelegates} from "test/oft-controls/fork/ForkBase.sol";

/// @notice Optimism native OFT: Safe upgrade with initializeV2, state carry-over, bridge allowlist,
///         lane controls and the migration phases against the live endpoint. The allowlist applies to
///         bridging only: transfers on Optimism are not checked.
contract OptimismForkTest is ForkBase {
    OFTUpgradeable internal oft = OFTUpgradeable(OFT_ADDRESS);

    function test_fork_optimism_upgradeKeepsStateAndControlsWork() public {
        if (!_fork("OP_RPC", OP_EID)) return;
        ChainInputs memory c = _config("optimism");
        bytes32 before = _snapshot(c.safe);
        bytes32[] memory slots = _loadSlots(OFT_ADDRESS);
        _assertNamespacesEmpty(OFT_ADDRESS);
        (address impl,) = deployer.deploy(c);
        _decide(c, impl);
        c.rateLimits = _limits(OP_EID, 100_000 ether);
        deal(OFT_ADDRESS, user, 1_000 ether);
        _assertUpgradeAloneBlocks(c, OFT_ADDRESS, ETH_EID);
        assertGt(_executeAsSafe("upgrade", c), 0);
        assertEq(_snapshot(c.safe), before, "state changed across the upgrade");
        uint32[] memory lanes = _peeredEids(OFT_ADDRESS);
        assertEq(lanes.length, 4, "Ethereum, Arbitrum, Base and Scroll");
        _assertLanesBridge(OFT_ADDRESS, lanes); // right after the upgrade batch

        bytes32[] memory after_ = _loadSlots(OFT_ADDRESS);
        assertEq(after_[1], slots[1], "Ownable slot changed");
        assertEq(after_[9], slots[9], "ERC20 slot changed");
        assertEq(uint256(after_[0]), 2, "initialized version");
        assertTrue(oft.hasRole(bytes32(0), c.safe));
        assertTrue(oft.hasRole(oft.PAUSER_ROLE(), HYPERNATIVE)); // granted by the guardian bundle
        assertEq(oft.getRoleAdmin(oft.PAUSER_ROLE()), oft.GUARDIAN_ROLE());

        uint256 balance = oft.balanceOf(user);
        _send(OFT_ADDRESS, ETH_EID, 10 ether);
        _receive(OFT_ADDRESS, ETH_EID, user, 5 ether);
        assertEq(oft.balanceOf(user), balance - 5 ether);
        _exerciseControls(c);
    }

    function test_fork_optimism_migrationFreezeAndSwitch() public {
        if (!_fork("OP_RPC", OP_EID)) return;
        ChainInputs memory c = _config("optimism");
        (address impl,) = deployer.deploy(c);
        _decide(c, impl);
        c.rateLimits = _limits(OP_EID, 100_000 ether);
        _executeAsSafe("upgrade", c);
        c.newAdapters[0] = makeAddr("newArbitrumAdapter");
        c.newAdapters[1] = makeAddr("newBaseAdapter");
        assertGt(_executeAsSafe("freeze", c), 0);
        deal(OFT_ADDRESS, user, 10 ether);
        _expectSendRevert(
            OFT_ADDRESS,
            BASE_EID,
            1 ether,
            abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 0, 1 ether)
        );
        _receive(OFT_ADDRESS, BASE_EID, user, 1 ether);
        assertGt(_executeAsSafe("switch", c), 0);
        assertEq(oft.peers(BASE_EID), bytes32(uint256(uint160(c.newAdapters[1]))));
        assertEq(oft.rateLimits(BASE_EID).outboundLimit, 100_000 ether, "limit not restored");
        _send(OFT_ADDRESS, BASE_EID, 1 ether);
    }

    function _exerciseControls(
        ChainInputs memory c
    ) private {
        address blocked = makeAddr("blocked");
        deal(OFT_ADDRESS, blocked, 50 ether);
        vm.prank(c.safe);
        oft.setBlacklisted(_params(blocked));
        _expectSendRevertFrom(
            blocked,
            ARB_EID,
            abi.encodeWithSelector(
                IAllowlist.NotAllowlisted.selector, blocked, IAllowlist.AllowlistMode.Blacklist
            )
        );
        uint256 safeBefore = oft.balanceOf(c.safe);
        _receive(OFT_ADDRESS, ETH_EID, blocked, 2 ether);
        assertEq(oft.balanceOf(c.safe), safeBefore + 2 ether, "credit not escrowed");

        vm.prank(HYPERNATIVE);
        oft.setLanePaused(ARB_EID, true);
        _expectSendRevert(
            OFT_ADDRESS,
            ARB_EID,
            1 ether,
            abi.encodeWithSelector(LanePause.LanePaused.selector, ARB_EID)
        );
        vm.prank(c.safe);
        oft.setLanePaused(ARB_EID, false);

        // F11: the guardian revokes the pauser with the standard revokeRole.
        bytes32 pauserRole = oft.PAUSER_ROLE();
        vm.prank(HYPERNATIVE);
        oft.revokeRole(pauserRole, HYPERNATIVE);
        assertFalse(oft.hasRole(pauserRole, HYPERNATIVE));
    }

    function _expectSendRevertFrom(
        address from,
        uint32 dstEid,
        bytes memory err
    ) private {
        address saved = user;
        user = from;
        _expectSendRevert(OFT_ADDRESS, dstEid, 1 ether, err);
        user = saved;
    }

    function _snapshot(
        address safe
    ) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    abi.encode(
                        oft.name(),
                        oft.symbol(),
                        oft.decimals(),
                        oft.totalSupply(),
                        oft.balanceOf(safe)
                    )
                ),
                oft.owner(),
                IDelegates(ENDPOINT).delegates(OFT_ADDRESS),
                [
                    oft.peers(ETH_EID),
                    oft.peers(ARB_EID),
                    oft.peers(BASE_EID),
                    oft.peers(SCROLL_EID)
                ],
                oft.enforcedOptions(ETH_EID, 1),
                oft.enforcedOptions(BASE_EID, 2)
            )
        );
    }

    function _params(
        address who
    ) private pure returns (IAllowlist.SetAllowlistParam[] memory p) {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(who, true);
    }
}
