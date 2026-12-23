// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/// @notice Read-only gate between the freeze and switch phases. For every pathway into or out of
///         the old Arbitrum and Base adapters it compares the source outbound nonce with the
///         destination inbound state, and reverts while any message is unverified or verified but
///         not executed. Every ETHFI OApp in scope sits at the same address on every chain. Scroll
///         is checked when SCROLL_RPC_URL is set, because the Scroll adapter still peers the old
///         adapters.
///
///   forge script script/oft-controls/CheckDrain.s.sol
///
/// Reads MAINNET_RPC_URL, OP_RPC, ARBITRUM_RPC, BASE_RPC and optionally SCROLL_RPC_URL. Sends
/// nothing.
contract CheckDrain is Script {
    address internal constant APP = 0xe0080d2F853ecDdbd81A643dC10DA075Df26fD3f;
    ILayerZeroEndpointV2 internal constant ENDPOINT =
        ILayerZeroEndpointV2(0x1a44076050125825900e736c501f859c50fE728c);
    uint32 internal constant ARBITRUM_EID = 30110;
    uint32 internal constant BASE_EID = 30184;
    /// @dev How far below the lazy nonce to look for packets executed out of order.
    uint64 internal constant LOOKBACK = 50;

    struct ChainFork {
        string name;
        uint32 eid;
        uint256 fork;
    }

    function run() external {
        ChainFork[] memory chains = _chains();
        uint256 pending;
        for (uint256 s = 0; s < chains.length; s++) {
            for (uint256 d = 0; d < chains.length; d++) {
                if (s == d || !_inScope(chains[s].eid, chains[d].eid)) continue;
                pending += _check(chains[s], chains[d]);
            }
        }
        require(pending == 0, "messages still in flight: do not run the switch phase yet");
        console.log("All pathways into and out of the old Arbitrum and Base adapters are drained");
    }

    function _check(
        ChainFork memory src,
        ChainFork memory dst
    ) internal returns (uint256 pending) {
        bytes32 app = bytes32(uint256(uint160(APP)));
        vm.selectFork(src.fork);
        uint64 sent = ENDPOINT.outboundNonce(APP, dst.eid, app);
        vm.selectFork(dst.fork);
        uint64 verified = ENDPOINT.inboundNonce(APP, src.eid, app);
        uint64 lazy = ENDPOINT.lazyInboundNonce(APP, src.eid, app);
        pending = sent > verified ? sent - verified : 0;
        uint64 from = lazy > LOOKBACK ? lazy - LOOKBACK : 1;
        for (uint64 n = from; n <= verified; n++) {
            if (ENDPOINT.inboundPayloadHash(APP, src.eid, app, n) != bytes32(0)) pending++;
        }
        console.log(
            string.concat(
                src.name,
                " -> ",
                dst.name,
                ": sent ",
                vm.toString(sent),
                ", verified ",
                vm.toString(verified),
                ", pending ",
                vm.toString(pending)
            )
        );
    }

    function _inScope(
        uint32 src,
        uint32 dst
    ) internal pure returns (bool) {
        return src == ARBITRUM_EID || src == BASE_EID || dst == ARBITRUM_EID || dst == BASE_EID;
    }

    function _chains() internal returns (ChainFork[] memory chains) {
        bool scroll = bytes(vm.envOr("SCROLL_RPC_URL", string(""))).length != 0;
        chains = new ChainFork[](scroll ? 5 : 4);
        chains[0] = ChainFork("ethereum", 30101, vm.createFork(vm.envString("MAINNET_RPC_URL")));
        chains[1] = ChainFork("optimism", 30111, vm.createFork(vm.envString("OP_RPC")));
        uint256 arbitrum = vm.createFork(vm.envString("ARBITRUM_RPC"));
        chains[2] = ChainFork("arbitrum", ARBITRUM_EID, arbitrum);
        chains[3] = ChainFork("base", BASE_EID, vm.createFork(vm.envString("BASE_RPC")));
        if (scroll) {
            chains[4] = ChainFork("scroll", 30214, vm.createFork(vm.envString("SCROLL_RPC_URL")));
        }
    }
}
