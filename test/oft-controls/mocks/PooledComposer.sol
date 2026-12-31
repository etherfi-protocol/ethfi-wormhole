// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {OFTComposeMsgCodec} from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice Composer that pays the amount named in the compose message out of its own balance.
contract PooledComposer {
    IERC20 private immutable token;

    constructor(
        IERC20 _token
    ) {
        token = _token;
    }

    function lzCompose(
        address,
        bytes32,
        bytes calldata message,
        address,
        bytes calldata
    ) external payable {
        address to = abi.decode(OFTComposeMsgCodec.composeMsg(message), (address));
        token.transfer(to, OFTComposeMsgCodec.amountLD(message));
    }
}
