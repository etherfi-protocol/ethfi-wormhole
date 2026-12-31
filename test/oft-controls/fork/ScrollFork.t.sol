// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {LaneReads} from "script/oft-controls/LaneReads.sol";
import {ForkBase} from "test/oft-controls/fork/ForkBase.sol";

/// @notice Scroll: the batch that closes the live adapter's lanes to Arbitrum and Base.
/// @dev Not isolated: Scroll's block gas limit is too low to deploy the builder in one transaction.
/// forge-config: default.isolate = false
/// forge-config: ci.isolate = false
contract ScrollForkTest is ForkBase {
    function test_fork_scroll_blocksSendsToArbitrumAndBase() public {
        if (!_fork("SCROLL_RPC_URL", SCROLL_EID)) return;
        ChainInputs memory c = _config("scroll");
        assertEq(_execute("scroll", c), 3);
        assertTrue(LaneReads.sendBlocked(endpoint, c.oldAdapter, ARB_EID));
        assertTrue(LaneReads.sendBlocked(endpoint, c.oldAdapter, BASE_EID));
        assertFalse(LaneReads.sendBlocked(endpoint, c.oldAdapter, ETH_EID));
        assertFalse(LaneReads.sendBlocked(endpoint, c.oldAdapter, OP_EID));
        uint32[] memory open = new uint32[](2);
        (open[0], open[1]) = (ETH_EID, OP_EID);
        _assertReceiveGas(c.oldAdapter, open);

        vm.expectRevert(bytes("Scroll has only the scroll phase, and only Scroll has it"));
        batch.build("freeze", c);
    }
}
