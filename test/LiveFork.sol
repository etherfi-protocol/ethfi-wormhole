// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {NttConstants} from "utils/constants.sol";

/// @dev Cheatcode that the pinned forge-std does not declare
interface IVmRpc {
    function rpc(
        string calldata url,
        string calldata method,
        string calldata params
    ) external returns (bytes memory);
}

/// @notice Forks each ETHFI chain a few blocks behind its head. The RPC comes from the chain's env
///         var, or from a public endpoint when the env var is not set.
abstract contract LiveFork is Test, NttConstants {
    address internal constant LZ_ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;

    /// @dev Public endpoints balance over nodes, and some do not have the newest block yet.
    uint256 private constant HEAD_DISTANCE = 10;

    function _forkMainnet() internal {
        _fork("MAINNET_RPC_URL", "https://eth-mainnet.public.blastapi.io", 1);
    }

    function _forkArbitrum() internal {
        _fork("ARBITRUM_RPC", "https://arb1.arbitrum.io/rpc", 42161);
    }

    function _forkBase() internal {
        _fork("BASE_RPC", "https://mainnet.base.org", 8453);
    }

    function _forkOptimism() internal {
        _fork("OP_RPC", "https://mainnet.optimism.io", 10);
    }

    function _forkScroll() internal {
        _fork("SCROLL_RPC_URL", "https://rpc.scroll.io", 534352);
    }

    function _fork(
        string memory rpcVar,
        string memory publicRpc,
        uint256 chainId
    ) private {
        string memory rpc = vm.envOr(rpcVar, publicRpc);
        bytes memory number = IVmRpc(address(vm)).rpc(rpc, "eth_blockNumber", "[]");
        uint256 head;
        for (uint256 i = 0; i < number.length; i++) {
            head = (head << 8) | uint8(number[i]);
        }
        vm.createSelectFork(rpc, head - HEAD_DISTANCE);
        assertEq(block.chainid, chainId, "wrong chain");
    }
}
