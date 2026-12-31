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
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {
    ICreditRedirect
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {OFTComposeMsgCodec} from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {LanePause} from "src/OFT/controls/LanePause.sol";
import {PooledComposer} from "test/oft-controls/mocks/PooledComposer.sol";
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
        uint32[] memory eids = new uint32[](2);
        (eids[0], eids[1]) = (REMOTE_EID, OTHER_EID);
        _deployEndpoint(LOCAL_EID, eids);
    }

    function _deployEndpoint(
        uint32 localEid,
        uint32[] memory eids
    ) internal {
        // A realistic clock, so the rate-limit windows start from a nonzero time.
        vm.warp(1_766_000_000);
        endpoint = new EndpointV2Mock(localEid, address(this));
        msgLib = new TestMessageLib();
        endpoint.registerLibrary(address(msgLib));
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

    /// @dev Grants every control role. GUARDIAN_ROLE is PAUSER_ROLE's admin, so the guardian grants
    /// PAUSER_ROLE. `app` must expose OpenZeppelin AccessControl.
    function _grantControlRoles(
        address app
    ) internal {
        OFTControls c = OFTControls(app);
        bytes32 pauserRole = c.PAUSER_ROLE();
        vm.startPrank(owner);
        _grant(app, c.GUARDIAN_ROLE(), guardian);
        _grant(app, c.UNPAUSER_ROLE(), unpauser);
        _grant(app, c.MESSAGE_OPERATOR_ROLE(), operator);
        _grant(app, c.NILIFIER_ROLE(), nilifier);
        _grant(app, c.BLACKLISTER_ROLE(), blacklister);
        _grant(app, c.WHITELISTER_ROLE(), whitelister);
        vm.stopPrank();
        vm.prank(guardian);
        _grant(app, pauserRole, pauser);
    }

    /// @dev Sets one lane's limits. A zero window turns both directions off, so the lane has no limit.
    function _setLimit(
        address app,
        uint256 id,
        uint96 outLimit,
        uint96 inLimit,
        uint32 window
    ) internal {
        IRateLimiter.SetRateLimitConfigParam[] memory params =
            new IRateLimiter.SetRateLimitConfigParam[](1);
        params[0] = IRateLimiter.SetRateLimitConfigParam(
            id,
            IRateLimiter.RateLimitConfig({
                active: true,
                outboundEnabled: window != 0,
                inboundEnabled: window != 0,
                netAccountingEnabled: false,
                addressExemptionEnabled: false,
                outboundLimit: outLimit,
                inboundLimit: inLimit,
                outboundWindow: window,
                inboundWindow: window
            })
        );
        vm.prank(owner);
        OFTControls(app).setRateLimitConfigs(params);
    }

    /// @dev Configures a lane with no limit. The upgrade batch must configure every peered lane.
    function _openLane(
        address app,
        uint256 id
    ) internal {
        _setLimit(app, id, 0, 0, 0);
    }

    function _setEscrow(
        address app,
        address escrow
    ) internal {
        vm.prank(owner);
        OFTControls(app).setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(app, escrow));
    }

    function _rateLimitExceeded(
        uint256 available,
        uint256 requested
    ) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, available, requested);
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

    /// @dev A lower limit keeps what half a window already freed at the old rate.
    function _checkLimitChangeSettlesUsage(
        address app
    ) internal {
        _setLimit(app, REMOTE_EID, 100 ether, 100 ether, 1 hours);
        _send(app, alice, REMOTE_EID, 80 ether);
        _receive(app, REMOTE_EID, remotePeer, bob, 80 ether);
        vm.warp(block.timestamp + 30 minutes);
        _setLimit(app, REMOTE_EID, 40 ether, 40 ether, 1 hours);
        (uint256 sent, uint256 canSend, uint256 received, uint256 canReceive) =
            OFTControls(app).getRateLimitUsages(REMOTE_EID);
        assertEq(sent, 30 ether, "80 sent minus 50 freed");
        assertEq(received, 30 ether);
        assertEq(canSend, 10 ether);
        assertEq(canReceive, 10 ether);
    }

    /// @dev Pausing lane 0 stops sends and receipts on every lane, and unpausing it restores them.
    function _checkAllLanesPause(
        address app
    ) internal {
        vm.prank(pauser);
        OFTControls(app).setLanePaused(0, true);
        bytes memory err = abi.encodeWithSelector(LanePause.LanePaused.selector, 0);
        _expectSendRevert(app, alice, REMOTE_EID, 1 ether, err);
        _expectSendRevert(app, alice, OTHER_EID, 1 ether, err);
        _expectReceiveRevert(app, REMOTE_EID, remotePeer, bob, 1 ether, err);
        _expectReceiveRevert(app, OTHER_EID, otherPeer, bob, 1 ether, err);
        vm.prank(unpauser);
        OFTControls(app).setLanePaused(0, false);
        _send(app, alice, REMOTE_EID, 1 ether);
        _receive(app, OTHER_EID, otherPeer, bob, 1 ether);
    }

    /// @dev A composed credit to a blocked composer goes to the escrow. The composer is told it
    ///      received 0, so it pays nothing out of the tokens it already holds.
    function _checkRedirectedCompose(
        address app,
        IERC20 token,
        PooledComposer composer
    ) internal {
        _setEscrow(app, escrowAddr);
        vm.prank(owner);
        OFTControls(app).setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
        vm.prank(blacklister);
        OFTControls(app).setBlacklisted(_allowlistParams(address(composer), true));
        uint256 pool = token.balanceOf(address(composer));
        assertGt(pool, 0, "composer holds a pool");

        bytes memory inner = abi.encodePacked(remotePeer, abi.encode(stranger));
        uint64 nonce = endpoint.inboundNonce(app, REMOTE_EID, remotePeer) + 1;
        Origin memory origin = Origin(REMOTE_EID, remotePeer, nonce);
        bytes32 guid = keccak256("composed");
        bytes memory message = abi.encodePacked(
            bytes32(uint256(uint160(address(composer)))), uint64(40 ether / SD_UNIT), inner
        );
        vm.prank(address(msgLib));
        endpoint.verify(origin, app, keccak256(abi.encodePacked(guid, message)));
        endpoint.lzReceive(origin, app, guid, message, "");
        assertEq(token.balanceOf(escrowAddr), 40 ether, "credit not escrowed");

        endpoint.lzCompose(
            app,
            address(composer),
            guid,
            0,
            OFTComposeMsgCodec.encode(nonce, REMOTE_EID, 0, inner),
            ""
        );
        assertEq(token.balanceOf(address(composer)), pool, "composer pool changed");
        assertEq(token.balanceOf(stranger), 0);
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
