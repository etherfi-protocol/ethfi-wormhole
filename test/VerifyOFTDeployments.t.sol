// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {LiveFork} from "test/LiveFork.sol";

interface IOwnedOFT {
    function owner() external view returns (address);
    function token() external view returns (address);
}

interface IEndpointDelegates {
    function delegates(
        address oapp
    ) external view returns (address);
}

/// @notice Checks that the ETHFI contracts running on each chain are the ones that were reviewed.
/// @dev The live contracts are older than the source in this branch, so the test pins the hash of
///      their runtime code. On 2026-12-30 that code was compared with a default-profile build of
///      commit 9062db91: it is identical apart from immutable values and the compiler metadata.
///      After an upgrade or a new deployment, update the addresses and hashes here.
contract VerifyOFTDeployments is LiveFork {
    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address internal constant MAINNET_IMPL = 0xCc2b11A4Ff737F4A23f55d49eca7D9b03E502b9D;
    address internal constant OP_IMPL = 0x4BfD4Aae08B132976DBde5C95BdEE739384CcfD1;

    // Same code on Ethereum and Optimism: OpenZeppelin ERC1967Proxy.
    bytes32 internal constant PROXY_HASH =
        0x396da758bc40db6b33ba8e0c0eaa8f4cd6d9115b976804befeede2046898cec3;
    bytes32 internal constant MAINNET_IMPL_HASH =
        0x87f227ba254717af776f24d49fbcd815268f10f4eb56198bbb173303d4d8c4f2;
    bytes32 internal constant OP_IMPL_HASH =
        0x8e1f5007e1da6b20508e4ad5d58c22230bdab7faed3047173267797b2888781d;
    // Same code on Arbitrum, Base and Scroll.
    bytes32 internal constant L2_TOKEN_IMPL_HASH =
        0x75be604f7ab2726c5060bb8f266266a698897dc1ac1e64d308ec7390360137b3;
    // The adapter stores its token address in its code, so each chain has its own hash.
    bytes32 internal constant ARB_ADAPTER_HASH =
        0xec8495756d59eb0e77940efbb8ce3aeecab85560643b1eb90d502b836fac66bd;
    bytes32 internal constant BASE_ADAPTER_HASH =
        0x1c8aaf36d151b92fcfb6bcc30ce8454afe26c212860014876eed44f1d6bc5ecf;
    bytes32 internal constant SCROLL_ADAPTER_HASH =
        0x581a393d39ce0c376e451f94e29c8532700aee04db14dc43b79ac2e57baed2ed;

    function test_mainnet() public {
        _forkMainnet();
        _verifyProxy(OFT, MAINNET_IMPL, MAINNET_IMPL_HASH);
        _verifyOFT(MAINNET_ETHFI, MAINNET_CONTRACT_CONTROLLER);
    }

    function test_optimism() public {
        _forkOptimism();
        _verifyProxy(OFT, OP_IMPL, OP_IMPL_HASH);
        _verifyOFT(OFT, OP_CONTRACT_CONTROLLER);
    }

    function test_arbitrum() public {
        _forkArbitrum();
        _verifyL2(ARB_ETHFI, ARB_CONTRACT_CONTROLLER, ARB_ADAPTER_HASH);
    }

    function test_base() public {
        _forkBase();
        _verifyL2(BASE_ETHFI, BASE_CONTRACT_CONTROLLER, BASE_ADAPTER_HASH);
    }

    function test_scroll() public {
        _forkScroll();
        _verifyL2(SCROLL_ETHFI, SCROLL_CONTRACT_CONTROLLER, SCROLL_ADAPTER_HASH);
    }

    function _verifyL2(
        address token,
        address safe,
        bytes32 adapterHash
    ) private view {
        assertEq(OFT.codehash, adapterHash, "adapter code");
        _verifyOFT(token, safe);
        assertEq(_implementation(token), L2_TOKEN_IMPL, "token implementation");
        assertEq(L2_TOKEN_IMPL.codehash, L2_TOKEN_IMPL_HASH, "token implementation code");
        assertEq(EthfiL2Token(token).owner(), safe, "token owner");
        assertEq(EthfiL2Token(token).minter(), OFT, "minter");
    }

    function _verifyProxy(
        address proxy,
        address impl,
        bytes32 implHash
    ) private view {
        assertEq(proxy.codehash, PROXY_HASH, "proxy code");
        assertEq(_implementation(proxy), impl, "implementation");
        assertEq(impl.codehash, implHash, "implementation code");
    }

    function _verifyOFT(
        address token,
        address safe
    ) private view {
        assertEq(IOwnedOFT(OFT).token(), token, "OFT token");
        assertEq(IOwnedOFT(OFT).owner(), safe, "OFT owner");
        assertEq(IEndpointDelegates(LZ_ENDPOINT).delegates(OFT), safe, "LayerZero delegate");
    }

    function _implementation(
        address proxy
    ) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
    }
}
