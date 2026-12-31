// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {NttConstants} from "utils/constants.sol";

/// @notice Forks each ETHFI chain at its latest block. The RPC comes from the chain's env var, or
///         from a public endpoint when the env var is not set.
abstract contract LiveFork is Test, NttConstants {
    address internal constant LZ_ENDPOINT = 0x1a44076050125825900e736c501f859c50fE728c;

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
        vm.createSelectFork(vm.envOr(rpcVar, publicRpc));
        assertEq(block.chainid, chainId, "wrong chain");
    }
}
