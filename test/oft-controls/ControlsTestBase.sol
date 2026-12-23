// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {
    EndpointV2Mock
} from "@layerzerolabs/test-devtools-evm-foundry/contracts/mocks/EndpointV2Mock.sol";
import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IOFT, SendParam, MessagingFee} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {TestMessageLib} from "test/oft-controls/mocks/TestMessageLib.sol";

/// @notice LayerZero's OpenZeppelin 5 copy of EndpointV2 with a flat-fee test library as the
///         default library, plus helpers that send and deliver OFT messages through it.
abstract contract ControlsTestBase is Test {
    uint32 internal constant LOCAL_EID = 1;
    uint32 internal constant REMOTE_EID = 2;
    uint32 internal constant OTHER_EID = 3;
    uint256 internal constant SD_UNIT = 1e12; // 18 local decimals, 6 shared decimals

    EndpointV2Mock internal endpoint;
    TestMessageLib internal msgLib;

    address internal owner = makeAddr("owner");
    address internal pauser = makeAddr("pauser");
    address internal unpauser = makeAddr("unpauser");
    address internal guardian = makeAddr("guardian");
    address internal operator = makeAddr("operator");
    address internal nilifier = makeAddr("nilifier");
    address internal blacklister = makeAddr("blacklister");
    address internal whitelister = makeAddr("whitelister");
    address internal escrowAddr = makeAddr("escrow");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal stranger = makeAddr("stranger");

    bytes32 internal remotePeer = bytes32(uint256(uint160(makeAddr("remotePeer"))));
    bytes32 internal otherPeer = bytes32(uint256(uint160(makeAddr("otherPeer"))));

    uint256 private guidCounter;

    function _deployEndpoint() internal {
        // A realistic clock: PausableUntil's cooldown blocks a first pause in the first day after
        // timestamp 0.
        vm.warp(1_766_000_000);
        endpoint = new EndpointV2Mock(LOCAL_EID, address(this));
        msgLib = new TestMessageLib();
        endpoint.registerLibrary(address(msgLib));
        uint32[2] memory eids = [REMOTE_EID, OTHER_EID];
        for (uint256 i = 0; i < eids.length; i++) {
            endpoint.setDefaultSendLibrary(eids[i], address(msgLib));
            endpoint.setDefaultReceiveLibrary(eids[i], address(msgLib), 0);
        }
    }

    function _proxy(
        address impl,
        bytes memory init
    ) internal returns (address) {
        return address(new ERC1967Proxy(impl, init));
    }

    /// @dev Grants every control role to its holder. `app` must expose OpenZeppelin AccessControl.
    function _grantControlRoles(
        address app
    ) internal {
        OFTControls c = OFTControls(app);
        vm.startPrank(owner);
        _grant(app, c.PAUSER_ROLE(), pauser);
        _grant(app, c.UNPAUSER_ROLE(), unpauser);
        _grant(app, c.PAUSER_UNTIL_ROLE(), guardian);
        _grant(app, c.GUARDIAN_ROLE(), guardian);
        _grant(app, c.MESSAGE_OPERATOR_ROLE(), operator);
        _grant(app, c.NILIFIER_ROLE(), nilifier);
        vm.stopPrank();
    }

    function _grant(
        address app,
        bytes32 role,
        address holder
    ) internal {
        (bool ok,) = app.call(abi.encodeWithSignature("grantRole(bytes32,address)", role, holder));
        require(ok, "grantRole failed");
    }

    function _sendParam(
        uint32 dstEid,
        uint256 amount
    ) internal view returns (SendParam memory) {
        return SendParam(dstEid, bytes32(uint256(uint160(bob))), amount, amount, "", "", "");
    }

    /// @dev Sends `amount` from `from` to `dstEid`. The caller sets up approvals and balances.
    function _send(
        address app,
        address from,
        uint32 dstEid,
        uint256 amount
    ) internal {
        SendParam memory param = _sendParam(dstEid, amount);
        MessagingFee memory fee = IOFT(app).quoteSend(param, false);
        vm.deal(from, fee.nativeFee);
        vm.prank(from);
        IOFT(app).send{value: fee.nativeFee}(param, fee, from);
    }

    /// @dev Calls send and expects it to revert with `revertData`.
    function _expectSendRevert(
        address app,
        address from,
        uint32 dstEid,
        uint256 amount,
        bytes memory revertData
    ) internal {
        SendParam memory param = _sendParam(dstEid, amount);
        MessagingFee memory fee = MessagingFee(msgLib.NATIVE_FEE(), 0);
        vm.deal(from, fee.nativeFee);
        vm.prank(from);
        vm.expectRevert(revertData);
        IOFT(app).send{value: fee.nativeFee}(param, fee, from);
    }

    /// @dev Verifies an OFT packet as the receive library and returns what lzReceive needs.
    function _verify(
        address app,
        uint32 srcEid,
        bytes32 sender,
        address to,
        uint256 amountLD
    ) internal returns (Origin memory origin, bytes32 guid, bytes memory message) {
        uint64 nonce = endpoint.inboundNonce(app, srcEid, sender) + 1;
        origin = Origin(srcEid, sender, nonce);
        guid = keccak256(abi.encode(++guidCounter));
        message = abi.encodePacked(bytes32(uint256(uint160(to))), uint64(amountLD / SD_UNIT));
        vm.prank(address(msgLib));
        endpoint.verify(origin, app, keccak256(abi.encodePacked(guid, message)));
    }

    /// @dev Verifies and executes an inbound OFT packet through the endpoint.
    function _receive(
        address app,
        uint32 srcEid,
        bytes32 sender,
        address to,
        uint256 amountLD
    ) internal {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, srcEid, sender, to, amountLD);
        endpoint.lzReceive(origin, app, guid, message, "");
    }

    /// @dev Verifies an inbound packet and expects its execution to revert with `revertData`.
    function _expectReceiveRevert(
        address app,
        uint32 srcEid,
        bytes32 sender,
        address to,
        uint256 amountLD,
        bytes memory revertData
    ) internal {
        (Origin memory origin, bytes32 guid, bytes memory message) =
            _verify(app, srcEid, sender, to, amountLD);
        vm.expectRevert(revertData);
        endpoint.lzReceive(origin, app, guid, message, "");
    }

    function _unauthorized(
        address account,
        bytes32 role
    ) internal pure returns (bytes memory) {
        return
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)", account, role
            );
    }

    function _ownableUnauthorized(
        address account
    ) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", account);
    }

    function _allowlistParams(
        address user,
        bool enabled
    ) internal pure returns (IAllowlist.SetAllowlistParam[] memory params) {
        params = new IAllowlist.SetAllowlistParam[](1);
        params[0] = IAllowlist.SetAllowlistParam(user, enabled);
    }
}
