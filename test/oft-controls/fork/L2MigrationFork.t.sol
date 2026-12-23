// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {IPause} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IPause.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {ForkBase, IDelegates} from "test/oft-controls/fork/ForkBase.sol";

/// @notice Arbitrum and Base: Safe upgrade of EthfiL2Token, deploy and configure the replacement
///         mint-burn adapter from the old adapter's live lane config, freeze the old adapter,
///         switch the minter, then send and receive through the new adapter on the live endpoint.
contract L2MigrationForkTest is ForkBase {
    EthfiL2Token internal token;
    EtherfiMintBurnOFTAdapter internal fresh;
    address internal otherNewAdapter = makeAddr("otherL2NewAdapter");

    function test_fork_arbitrum_tokenUpgradeAndAdapterMigration() public {
        if (!_fork("ARBITRUM_RPC", ARB_EID)) return;
        _run("arbitrum", BASE_EID);
    }

    function test_fork_base_tokenUpgradeAndAdapterMigration() public {
        if (!_fork("BASE_RPC", BASE_EID)) return;
        _run("base", ARB_EID);
    }

    function _run(
        string memory name,
        uint32 otherL2
    ) private {
        ChainInputs memory c = _config(name);
        token = EthfiL2Token(c.token);
        assertEq(token.minter(), c.oldAdapter);
        assertEq(
            vm.load(c.oldAdapter, IMPLEMENTATION_SLOT), bytes32(0), "old adapter is not a proxy"
        );
        bytes32 before = _tokenSnapshot(c);
        bytes32[] memory slots = _loadSlots(c.token);
        _assertNamespacesEmpty(c.token);

        (address impl, address adapter) = deployer.deploy(c);
        fresh = EtherfiMintBurnOFTAdapter(adapter);
        _decide(c, impl);
        c.newAdapter = adapter;
        c.newAdapters[c.eid == ARB_EID ? 0 : 1] = adapter;
        c.newAdapters[c.eid == ARB_EID ? 1 : 0] = otherNewAdapter;
        c.rateLimits = _limits(c.eid, 100_000 ether);

        assertGt(_executeAsSafe("upgrade", c), 0);
        assertEq(_tokenSnapshot(c), before, "token state changed across the upgrade");
        bytes32[] memory after_ = _loadSlots(c.token);
        assertEq(uint256(after_[0]), 3, "initialized version");
        for (uint256 i = 1; i < slots.length; i++) {
            assertEq(after_[i], slots[i], "OpenZeppelin slot changed");
        }
        _assertLanesCopied(c, otherL2);
        assertEq(token.minter(), c.oldAdapter, "minter moved before the switch");

        _freezeAndSwitch(c);
        _exerciseNewAdapter(c);
    }

    function _freezeAndSwitch(
        ChainInputs memory c
    ) private {
        vm.expectRevert(bytes("old adapter still sends: run the freeze phase first"));
        batch.build("switch", c);
        assertGt(_executeAsSafe("freeze", c), 0);
        vm.expectRevert(Errors.LZ_NotImplemented.selector);
        EtherfiMintBurnOFTAdapter(c.oldAdapter).quoteSend(_sendParam(ETH_EID, 1 ether), false);
        // in-flight messages still land before the switch
        _receive(c.oldAdapter, ETH_EID, user, 2 ether);
        assertEq(token.balanceOf(user), 2 ether);

        assertEq(_executeAsSafe("switch", c), 1);
        assertEq(token.minter(), address(fresh));
        _expectReceiveRevert(
            c.oldAdapter,
            ETH_EID,
            user,
            1 ether,
            abi.encodeWithSelector(EthfiL2Token.CallerNotMinter.selector, c.oldAdapter)
        );
    }

    function _exerciseNewAdapter(
        ChainInputs memory c
    ) private {
        uint32[] memory lanes = _peeredEids(address(fresh));
        assertEq(lanes.length, 3, "Ethereum, Optimism and the other L2");
        _assertLanesBridge(address(fresh), lanes); // every configured lane works after the switch
        uint256 supply = token.totalSupply();
        _send(address(fresh), ETH_EID, 1 ether);
        assertEq(token.totalSupply(), supply - 1 ether, "send did not burn");
        _receive(address(fresh), OP_EID, user, 3 ether);
        assertEq(token.balanceOf(user), 4 ether);

        // F12: the token's existing pause (live PAUSER and UNPAUSER) stops bridge mints and burns.
        vm.prank(HYPERNATIVE);
        token.pause();
        bytes memory paused = abi.encodeWithSignature("EnforcedPause()");
        _expectReceiveRevert(address(fresh), ETH_EID, user, 1 ether, paused);
        _expectSendRevert(address(fresh), ETH_EID, 1 ether, paused);
        vm.prank(c.safe);
        token.unpause();

        // Global pause on the adapter (LayerZero PauseBaseUpgradeable), PAUSER from the guardian bundle.
        vm.prank(HYPERNATIVE);
        fresh.pause();
        _expectSendRevert(
            address(fresh), ETH_EID, 1 ether, abi.encodeWithSelector(IPause.Paused.selector)
        );
        vm.prank(c.safe);
        fresh.unpause();
        _send(address(fresh), ETH_EID, 1 ether);

        // F4 on the adapter: a bridged credit to a blacklisted address goes to the escrow (the Safe).
        address blocked = makeAddr("blocked");
        uint256 escrowBefore = token.balanceOf(c.safe);
        vm.prank(c.safe);
        fresh.setBlacklisted(_params(blocked));
        _receive(address(fresh), ETH_EID, blocked, 2 ether);
        assertEq(token.balanceOf(c.safe), escrowBefore + 2 ether);
        assertEq(token.balanceOf(blocked), 0);

        // F11 on the token and the adapter: the guardian revokes pausers with revokeRole.
        bytes32 pauserRole = token.PAUSER_ROLE();
        assertEq(token.getRoleAdmin(pauserRole), token.GUARDIAN_ROLE());
        vm.startPrank(HYPERNATIVE);
        token.revokeRole(pauserRole, HYPERNATIVE);
        fresh.revokeRole(pauserRole, HYPERNATIVE);
        vm.stopPrank();
        assertFalse(token.hasRole(pauserRole, HYPERNATIVE));
        assertFalse(fresh.hasRole(pauserRole, HYPERNATIVE));
    }

    function _assertLanesCopied(
        ChainInputs memory c,
        uint32 otherL2
    ) private view {
        assertEq(fresh.owner(), c.safe);
        assertEq(IDelegates(ENDPOINT).delegates(address(fresh)), c.safe);
        assertEq(fresh.peers(otherL2), bytes32(uint256(uint160(otherNewAdapter))));
        assertEq(fresh.peers(SCROLL_EID), bytes32(0), "Scroll lane is not copied");
        uint32[3] memory eids = [ETH_EID, OP_EID, otherL2];
        for (uint256 i = 0; i < eids.length; i++) {
            uint32 eid = eids[i];
            if (eid != otherL2) {
                assertEq(fresh.peers(eid), EtherfiMintBurnOFTAdapter(c.oldAdapter).peers(eid));
            }
            address sendLib = endpoint.getSendLibrary(c.oldAdapter, eid);
            assertEq(endpoint.getSendLibrary(address(fresh), eid), sendLib);
            assertFalse(endpoint.isDefaultSendLibrary(address(fresh), eid));
            (address recvLib,) = endpoint.getReceiveLibrary(c.oldAdapter, eid);
            (address freshRecv, bool isDefault) = endpoint.getReceiveLibrary(address(fresh), eid);
            assertEq(freshRecv, recvLib);
            assertFalse(isDefault);
            assertEq(
                _uln(sendLib, address(fresh), eid), _uln(sendLib, c.oldAdapter, eid), "send ULN"
            );
            assertEq(
                _uln(recvLib, address(fresh), eid), _uln(recvLib, c.oldAdapter, eid), "receive ULN"
            );
            assertEq(
                endpoint.getConfig(address(fresh), sendLib, eid, 1),
                endpoint.getConfig(c.oldAdapter, sendLib, eid, 1)
            );
            for (uint16 t = 1; t <= 2; t++) {
                assertEq(
                    fresh.enforcedOptions(eid, t),
                    EtherfiMintBurnOFTAdapter(c.oldAdapter).enforcedOptions(eid, t)
                );
            }
        }
    }

    function _uln(
        address lib,
        address app,
        uint32 eid
    ) private view returns (bytes memory) {
        (bool ok, bytes memory ret) =
            lib.staticcall(abi.encodeWithSignature("getAppUlnConfig(address,uint32)", app, eid));
        require(ok, "getAppUlnConfig failed");
        return ret;
    }

    function _tokenSnapshot(
        ChainInputs memory c
    ) private view returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256(
                    abi.encode(token.name(), token.symbol(), token.decimals(), token.totalSupply())
                ),
                token.balanceOf(c.safe),
                token.owner(),
                token.minter(),
                token.paused(),
                token.hasRole(bytes32(0), c.safe),
                token.hasRole(keccak256("PAUSER_ROLE"), HYPERNATIVE),
                token.hasRole(keccak256("UNPAUSER_ROLE"), c.safe)
            )
        );
    }

    function _params(
        address who
    ) private pure returns (IAllowlist.SetAllowlistParam[] memory p) {
        p = new IAllowlist.SetAllowlistParam[](1);
        p[0] = IAllowlist.SetAllowlistParam(who, true);
    }

    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
}
