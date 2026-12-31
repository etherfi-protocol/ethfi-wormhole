// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {
    ILayerZeroReceiver
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroReceiver.sol";
import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IOFT, MessagingFee, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {LiveFork} from "test/LiveFork.sol";

/// @notice Receives and sends ETHFI through the live OFT on each chain, on the latest block.
contract OFTIntegrationTest is LiveFork {
    bytes32 internal constant PEER = bytes32(uint256(uint160(OFT)));
    uint32 internal constant MAINNET_EID = 30101;
    uint32 internal constant ARB_EID = 30110;
    uint32 internal constant OP_EID = 30111;
    uint32 internal constant BASE_EID = 30184;
    uint256 internal constant SEND_AMOUNT = 100 ether;

    address internal user = makeAddr("user");

    function test_arbitrum() public {
        _forkArbitrum();
        _testMintAndBurn(ARB_ETHFI);
    }

    function test_base() public {
        _forkBase();
        _testMintAndBurn(BASE_ETHFI);
    }

    function test_scroll() public {
        _forkScroll();
        _receive(MAINNET_EID, SEND_AMOUNT);
        assertEq(IERC20(SCROLL_ETHFI).balanceOf(user), SEND_AMOUNT, "receive did not credit");

        // The LayerZero executor set for this OFT on Scroll no longer quotes any ETHFI lane.
        uint32[4] memory eids = [MAINNET_EID, ARB_EID, OP_EID, BASE_EID];
        for (uint256 i = 0; i < eids.length; i++) {
            vm.expectRevert(abi.encodeWithSignature("Executor_EidNotSupported(uint32)", eids[i]));
            IOFT(OFT).quoteSend(_sendParam(eids[i], SEND_AMOUNT), false);
        }
    }

    function test_optimism() public {
        _forkOptimism();
        _testMintAndBurn(OFT);
    }

    function test_mainnet() public {
        _forkMainnet();
        IERC20 token = IERC20(MAINNET_ETHFI);
        uint256 locked = token.balanceOf(OFT);

        _receive(ARB_EID, SEND_AMOUNT);
        assertEq(token.balanceOf(user), SEND_AMOUNT, "receive did not unlock");
        assertEq(token.balanceOf(OFT), locked - SEND_AMOUNT, "lockbox did not release");

        vm.prank(user);
        token.approve(OFT, SEND_AMOUNT);
        _send(ARB_EID, SEND_AMOUNT);
        assertEq(token.balanceOf(user), 0, "send did not take the tokens");
        assertEq(token.balanceOf(OFT), locked, "lockbox did not lock");
    }

    function _testMintAndBurn(
        address token
    ) private {
        uint256 supply = IERC20(token).totalSupply();

        _receive(MAINNET_EID, SEND_AMOUNT);
        assertEq(IERC20(token).balanceOf(user), SEND_AMOUNT, "receive did not credit");
        assertEq(IERC20(token).totalSupply(), supply + SEND_AMOUNT, "receive did not mint");

        _send(MAINNET_EID, SEND_AMOUNT);
        assertEq(IERC20(token).balanceOf(user), 0, "send did not debit");
        assertEq(IERC20(token).totalSupply(), supply, "send did not burn");
    }

    function _receive(
        uint32 srcEid,
        uint256 amount
    ) private {
        bytes memory message =
            abi.encodePacked(bytes32(uint256(uint160(user))), uint64(amount / 1e12));
        vm.prank(LZ_ENDPOINT);
        ILayerZeroReceiver(OFT)
            .lzReceive(Origin(srcEid, PEER, 1), keccak256("guid"), message, address(0), "");
    }

    function _send(
        uint32 dstEid,
        uint256 amount
    ) private {
        SendParam memory param = _sendParam(dstEid, amount);
        MessagingFee memory fee = IOFT(OFT).quoteSend(param, false);
        vm.deal(user, fee.nativeFee);
        vm.prank(user);
        IOFT(OFT).send{value: fee.nativeFee}(param, fee, user);
    }

    function _sendParam(
        uint32 dstEid,
        uint256 amount
    ) private view returns (SendParam memory) {
        return SendParam(dstEid, bytes32(uint256(uint160(user))), amount, amount, "", "", "");
    }
}
