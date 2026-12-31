// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    SetConfigParam
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {
    EnforcedOptionParam
} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppOptionsType3.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {BatchBase} from "script/oft-controls/BatchBase.sol";
import {ChainInputs, LaneLimit} from "script/oft-controls/ControlsConfig.sol";
import {UpgradeBatch} from "script/oft-controls/UpgradeBatch.s.sol";
import {ERC20Mock} from "test/mocks/ERC20Mock.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";
import {TestMessageLib} from "test/oft-controls/mocks/TestMessageLib.sol";

/// @notice Local copies of the Ethereum and the Arbitrum side with the lanes, pinned libraries and
///         gas options the live contracts have, for tests of the scripts without an RPC.
abstract contract BuilderTestBase is ControlsTestBase {
    uint32 internal constant ETH_EID = 30101;
    uint32 internal constant ARB_EID = 30110;
    uint32 internal constant OP_EID = 30111;
    uint32 internal constant BASE_EID = 30184;
    uint32 internal constant SCROLL_EID = 30214;
    uint256 internal constant AGGREGATE_ID = 1 << 32;
    uint32 internal constant WINDOW = 4 hours;

    UpgradeBatch internal batch;
    ChainInputs internal c;
    address internal safe = makeAddr("safe");
    address internal newArb = makeAddr("newArbitrumAdapter");
    address internal newBase = makeAddr("newBaseAdapter");

    function _setUpEthereum() internal {
        uint32[] memory eids = _list(ARB_EID, OP_EID, BASE_EID, SCROLL_EID);
        _start(ETH_EID, eids);
        ERC20Mock token = new ERC20Mock("ether.fi governance token", "ETHFI");
        address app = _proxy(
            address(new EtherfiOFTAdapterUpgradeable(address(token), address(endpoint))),
            abi.encodeCall(EtherfiOFTAdapterUpgradeable.initialize, (safe))
        );
        vm.prank(safe);
        EtherfiOFTAdapterUpgradeable(app).setDelegate(safe);
        _liveLanes(app, eids);
        c.name = "ethereum";
        c.chainId = 1;
        c.oapp = app;
        c.implementation =
            address(new EtherfiOFTAdapterUpgradeable(address(token), address(endpoint)));
        c.newAdapters = [newArb, newBase];
        for (uint256 i = 0; i < eids.length; i++) {
            c.rateLimits.push(LaneLimit(eids[i], 100 ether, 100 ether, WINDOW, WINDOW));
        }
        c.rateLimits.push(LaneLimit(AGGREGATE_ID, 0, 150 ether, 0, WINDOW));
    }

    function _setUpArbitrum() internal {
        uint32[] memory eids = _list(ETH_EID, OP_EID, BASE_EID, SCROLL_EID);
        _start(ARB_EID, eids);
        EthfiL2Token token = EthfiL2Token(
            _proxy(
                address(new EthfiL2Token()),
                abi.encodeCall(EthfiL2Token.initialize, ("ether.fi", "ETHFI", safe))
            )
        );
        token.initializeV2();
        address old = _adapter(address(token));
        vm.startPrank(safe);
        token.setMinter(old);
        token.grantRole(token.PAUSER_ROLE(), pauser);
        vm.stopPrank();
        _liveLanes(old, eids);
        c.name = "arbitrum";
        c.chainId = 42161;
        c.token = address(token);
        c.oldAdapter = old;
        c.newAdapter = _adapter(address(token));
        c.newAdapters = [c.newAdapter, newBase];
        c.implementation = address(new EthfiL2Token());
        c.lanes = [ETH_EID, OP_EID, BASE_EID];
        for (uint256 i = 0; i < c.lanes.length; i++) {
            c.rateLimits.push(LaneLimit(c.lanes[i], 100 ether, 100 ether, WINDOW, WINDOW));
        }
    }

    function _start(
        uint32 localEid,
        uint32[] memory eids
    ) private {
        vm.etch(safe, hex"00"); // the Safe is a contract
        owner = safe;
        _deployEndpoint(localEid, eids);
        batch = new UpgradeBatch();
        address[] memory safes = new address[](1);
        safes[0] = safe;
        c.eid = localEid;
        c.safe = safe;
        c.escrow = safe;
        c.allowlistMode = 1;
        c.newAdapterEids = [ARB_EID, BASE_EID];
        c.roles.guardian = safe;
        c.roles.pauser = [pauser, safe];
        c.roles.unpauser = safes;
        c.roles.blacklister = safes;
        c.roles.whitelister = safes;
        c.roles.messageOperator = safes;
        c.roles.nilifier = safes;
    }

    /// @dev Peers, pinned libraries, DVN and executor configs, and 170,000 gas for lzReceive.
    function _liveLanes(
        address app,
        uint32[] memory eids
    ) private {
        address[] memory dvns = new address[](1);
        dvns[0] = makeAddr("dvn");
        EnforcedOptionParam[] memory options = new EnforcedOptionParam[](2);
        SetConfigParam[] memory params = new SetConfigParam[](2);
        vm.startPrank(safe);
        for (uint256 i = 0; i < eids.length; i++) {
            EtherfiMintBurnOFTAdapter(app).setPeer(eids[i], _oldPeer(eids[i]));
            endpoint.setSendLibrary(app, eids[i], address(msgLib));
            endpoint.setReceiveLibrary(app, eids[i], address(msgLib), 0);
            params[0] =
                SetConfigParam(eids[i], 1, abi.encode(uint256(10_000), makeAddr("executor")));
            params[1] = SetConfigParam(
                eids[i],
                2,
                abi.encode(TestMessageLib.UlnConfig(15, 1, 0, 0, dvns, new address[](0)))
            );
            endpoint.setConfig(app, address(msgLib), params);
            for (uint16 msgType = 1; msgType <= 2; msgType++) {
                options[msgType - 1] = EnforcedOptionParam(
                    eids[i],
                    msgType,
                    abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), uint128(170_000))
                );
            }
            EtherfiMintBurnOFTAdapter(app).setEnforcedOptions(options);
        }
        vm.stopPrank();
    }

    function _adapter(
        address token
    ) internal returns (address) {
        return address(
            new EtherfiMintBurnOFTAdapter(token, IMintableBurnable(token), address(endpoint), safe)
        );
    }

    function _oldPeer(
        uint32 eid
    ) internal returns (bytes32) {
        return bytes32(uint256(uint160(makeAddr(string.concat("old", vm.toString(eid))))));
    }

    function _list(
        uint32 a,
        uint32 b,
        uint32 d,
        uint32 e
    ) private pure returns (uint32[] memory out) {
        out = new uint32[](4);
        (out[0], out[1], out[2], out[3]) = (a, b, d, e);
    }

    /// @dev Builds a phase, executes it as its signers and checks that a second build is empty.
    function _execute(
        string memory phase
    ) internal returns (BatchBase.Call[] memory out) {
        out = batch.build(phase, c);
        batch.simulate(out);
        _assertNothingLeft(phase);
    }

    function _assertNothingLeft(
        string memory phase
    ) internal {
        assertEq(batch.build(phase, c).length, 0, string.concat(phase, ": still has calls"));
    }

    function _expectNoBuild(
        string memory phase,
        string memory reason
    ) internal {
        vm.expectRevert(bytes(reason));
        batch.build(phase, c);
    }
}
