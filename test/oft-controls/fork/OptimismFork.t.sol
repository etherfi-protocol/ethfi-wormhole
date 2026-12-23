// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {OFTUpgradeable} from "src/OFT/OFTUpgradeable.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {LaneRateLimiter} from "src/OFT/controls/LaneRateLimiter.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {ForkBase, IDelegates} from "test/oft-controls/fork/ForkBase.sol";

/// @notice Optimism native OFT: Safe upgrade with initializeV2, state carry-over, token-level
///         allowlist and recoverFunds, lane controls and the migration phases against the live
///         endpoint.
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
        c.rateLimits = _limits([ETH_EID, ARB_EID], 100_000 ether, 10_000 ether);
        assertGt(_executeAsSafe("upgrade", c), 0);

        assertEq(_snapshot(c.safe), before, "state changed across the upgrade");
        bytes32[] memory after_ = _loadSlots(OFT_ADDRESS);
        assertEq(after_[1], slots[1], "Ownable slot changed");
        assertEq(after_[9], slots[9], "ERC20 slot changed");
        assertEq(uint256(after_[0]), 2, "initialized version");
        assertTrue(oft.hasRole(bytes32(0), c.safe));
        assertTrue(oft.hasRole(oft.PAUSER_ROLE(), HYPERNATIVE));

        deal(OFT_ADDRESS, user, 1_000 ether);
        _send(OFT_ADDRESS, ETH_EID, 10 ether);
        _receive(OFT_ADDRESS, ETH_EID, user, 5 ether);
        assertEq(oft.balanceOf(user), 995 ether);
        _exerciseControls(c);
    }

    function test_fork_optimism_migrationFreezeAndSwitch() public {
        if (!_fork("OP_RPC", OP_EID)) return;
        ChainInputs memory c = _config("optimism");
        (address impl,) = deployer.deploy(c);
        _decide(c, impl);
        _executeAsSafe("upgrade", c);
        c.newAdapters[0] = makeAddr("newArbitrumAdapter");
        c.newAdapters[1] = makeAddr("newBaseAdapter");
        assertGt(_executeAsSafe("freeze", c), 0);
        deal(OFT_ADDRESS, user, 10 ether);
        _expectSendRevert(
            OFT_ADDRESS,
            BASE_EID,
            1 ether,
            abi.encodeWithSelector(LaneRateLimiter.OutboundRateLimitExceeded.selector)
        );
        _receive(OFT_ADDRESS, BASE_EID, user, 1 ether);
        assertGt(_executeAsSafe("switch", c), 0);
        assertEq(oft.peers(BASE_EID), bytes32(uint256(uint160(c.newAdapters[1]))));
        assertEq(oft.rateLimit(BASE_EID, false).window, 0, "limit not removed");
        _send(OFT_ADDRESS, BASE_EID, 1 ether);
    }

    function _exerciseControls(
        ChainInputs memory c
    ) private {
        address blocked = makeAddr("blocked");
        deal(OFT_ADDRESS, blocked, 50 ether);
        vm.prank(c.safe);
        oft.setBlacklisted(_params(blocked));
        bytes memory err = abi.encodeWithSelector(
            IAllowlist.NotAllowlisted.selector, blocked, IAllowlist.AllowlistMode.Blacklist
        );
        vm.expectRevert(err);
        vm.prank(blocked);
        oft.transfer(user, 1 ether);
        uint256 safeBefore = oft.balanceOf(c.safe);
        vm.prank(c.safe);
        oft.recoverFunds(blocked, c.safe, 50 ether);
        assertEq(oft.balanceOf(c.safe), safeBefore + 50 ether);

        _receive(OFT_ADDRESS, ETH_EID, blocked, 2 ether);
        assertEq(oft.balanceOf(c.safe), safeBefore + 52 ether, "credit not escrowed");

        uint32 allLanes = oft.ALL_LANES();
        vm.prank(HYPERNATIVE);
        oft.setLanePaused(allLanes, true);
        _expectSendRevert(
            OFT_ADDRESS,
            ARB_EID,
            1 ether,
            abi.encodeWithSelector(OFTControls.LanePaused.selector, ARB_EID)
        );
        vm.prank(c.safe);
        oft.setLanePaused(allLanes, false);

        vm.prank(HYPERNATIVE);
        oft.blockPathway(ARB_EID, false);
        vm.expectRevert();
        oft.quoteSend(_sendParam(ARB_EID, 1 ether), false);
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
