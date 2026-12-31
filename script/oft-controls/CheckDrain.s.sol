// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Script, console} from "forge-std/Script.sol";
import {IPeers, LaneReads} from "script/oft-controls/LaneReads.sol";

/// @notice Read-only gate between the freeze and switch phases. For every pathway into or out of the
///         old Arbitrum and Base adapters it checks that the source can no longer send and that every
///         message ever sent has executed on the destination. It reverts otherwise. Every ETHFI OApp
///         in scope sits at the same address on every chain, Scroll included.
///
///   forge script script/oft-controls/CheckDrain.s.sol
///
/// Reads MAINNET_RPC_URL, OP_RPC, ARBITRUM_RPC, BASE_RPC and SCROLL_RPC_URL. All five are required.
/// Sends nothing. The switch phase of UpgradeBatch runs it too.
contract CheckDrain is Script {
    address internal constant APP = 0xe0080d2F853ecDdbd81A643dC10DA075Df26fD3f;
    ILayerZeroEndpointV2 internal constant ENDPOINT =
        ILayerZeroEndpointV2(0x1a44076050125825900e736c501f859c50fE728c);
    uint32 internal constant ARBITRUM_EID = 30110;
    uint32 internal constant BASE_EID = 30184;

    struct ChainFork {
        string name;
        uint32 eid;
        uint256 fork;
    }

    function run() external {
        ChainFork[5] memory chains = _chains();
        uint256 open;
        uint256 pending;
        for (uint256 s = 0; s < chains.length; s++) {
            for (uint256 d = 0; d < chains.length; d++) {
                if (s == d || !_inScope(chains[s].eid, chains[d].eid)) continue;
                (bool canSend, uint256 waiting) = _check(chains[s], chains[d]);
                if (canSend) open++;
                pending += waiting;
            }
        }
        require(open == 0, "some sources can still send: finish the scroll and freeze phases");
        require(pending == 0, "messages still in flight: do not run the switch phase yet");
        console.log("All pathways into and out of the old Arbitrum and Base adapters are drained");
    }

    /// @dev A message is pending from the moment it is sent until it executes: not verified yet
    ///      (above the verified nonce), or verified with its payload hash still stored.
    function _check(
        ChainFork memory src,
        ChainFork memory dst
    ) private returns (bool canSend, uint256 pending) {
        bytes32 app = bytes32(uint256(uint160(APP)));
        vm.selectFork(src.fork);
        uint64 sent = ENDPOINT.outboundNonce(APP, dst.eid, app);
        // After the switch Ethereum and Optimism send to the new adapters, which is another pathway.
        canSend =
            IPeers(APP).peers(dst.eid) == app && !LaneReads.sendBlocked(ENDPOINT, APP, dst.eid);
        vm.selectFork(dst.fork);
        uint64 verified = ENDPOINT.inboundNonce(APP, src.eid, app);
        pending = sent > verified ? sent - verified : 0;
        pending += LaneReads.verifiedPending(ENDPOINT, APP, src.eid, app);
        console.log(
            string.concat(
                src.name,
                " -> ",
                dst.name,
                canSend ? ": OPEN" : ": closed",
                ", sent ",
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
    ) private pure returns (bool) {
        return src == ARBITRUM_EID || src == BASE_EID || dst == ARBITRUM_EID || dst == BASE_EID;
    }

    function _chains() private returns (ChainFork[5] memory chains) {
        chains[0] = _chain("ethereum", 30101, "MAINNET_RPC_URL");
        chains[1] = _chain("optimism", 30111, "OP_RPC");
        chains[2] = _chain("arbitrum", ARBITRUM_EID, "ARBITRUM_RPC");
        chains[3] = _chain("base", BASE_EID, "BASE_RPC");
        chains[4] = _chain("scroll", 30214, "SCROLL_RPC_URL");
    }

    /// @dev Reverts when the RPC variable is unset or points at another chain.
    function _chain(
        string memory name,
        uint32 eid,
        string memory rpcVar
    ) private returns (ChainFork memory) {
        uint256 fork = vm.createSelectFork(vm.envString(rpcVar));
        require(ENDPOINT.eid() == eid, string.concat(rpcVar, " is not an RPC for ", name));
        return ChainFork(name, eid, fork);
    }
}
