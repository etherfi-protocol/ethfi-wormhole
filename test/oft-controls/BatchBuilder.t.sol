// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {BatchBase} from "script/oft-controls/BatchBase.sol";
import {ChainInputs} from "script/oft-controls/ControlsConfig.sol";
import {ERC20Mock} from "test/mocks/ERC20Mock.sol";
import {BuilderTestBase} from "test/oft-controls/BuilderTestBase.sol";

/// @notice The batch builder on the Ethereum side: which configs it refuses, what it writes, and how
///         repeated phases behave.
contract BatchBuilderEthereumTest is BuilderTestBase {
    string internal constant DIR = "cache/oft-controls-test";

    function setUp() public {
        _setUpEthereum();
    }

    // implementation

    function test_implementation_mustMatchLocalBuild() public {
        string memory differs =
            "implementation: code differs from the local build of this commit and profile";
        address other = address(new ERC20Mock("other", "OTHER"));
        // Same contract, other constructor argument.
        c.implementation = address(new EtherfiOFTAdapterUpgradeable(other, address(endpoint)));
        _expectNoBuild("upgrade", differs);
        c.implementation = address(new EthfiL2Token());
        _expectNoBuild("upgrade", differs);
        c.implementation = makeAddr("empty");
        _expectNoBuild("upgrade", "implementation: no code at the config address");
        c.implementation = address(0);
        _expectNoBuild("upgrade", "config: implementation not set");
    }

    // roles

    function test_roles_everyListNeedsAHolder() public {
        address[] memory none = new address[](0);
        c.roles.pauser = none;
        _expectNoBuild("upgrade", "config: no holder for pauser");
        c.roles.pauser = [address(0)];
        _expectNoBuild("upgrade", "config: zero address holder for pauser");
        c.roles.pauser = [pauser];
        c.roles.unpauser = none;
        _expectNoBuild("upgrade", "config: no holder for unpauser");
        c.roles.unpauser = [safe];
        c.roles.nilifier = none;
        _expectNoBuild("upgrade", "config: no holder for nilifier");
    }

    function test_roles_everyListedHolderIsGranted() public {
        c.roles.nilifier = [safe, nilifier];
        _execute("upgrade");
        EtherfiOFTAdapterUpgradeable app = EtherfiOFTAdapterUpgradeable(c.oapp);
        assertTrue(app.hasRole(app.PAUSER_ROLE(), pauser));
        assertTrue(app.hasRole(app.PAUSER_ROLE(), safe));
        assertTrue(app.hasRole(app.NILIFIER_ROLE(), safe));
        assertTrue(app.hasRole(app.NILIFIER_ROLE(), nilifier), "an EOA may be a nilifier");
    }

    function test_roles_messageOperatorMustBeAContract() public {
        c.roles.messageOperator = [safe, operator];
        _expectNoBuild("upgrade", "config: messageOperator must be a contract");
        // An EIP-7702 delegation gives a key 23 bytes of code. It is still a key.
        vm.etch(operator, abi.encodePacked(hex"ef0100", safe));
        _expectNoBuild("upgrade", "config: messageOperator must be a contract");
    }

    function test_roles_guardianIsNotAPauserOrNilifier() public {
        c.roles.guardian = guardian;
        c.roles.pauser = [pauser, guardian];
        _expectNoBuild("upgrade", "config: guardian is also a pauser");
        c.roles.pauser = [pauser];
        c.roles.nilifier = [guardian];
        _expectNoBuild("upgrade", "config: guardian is also a nilifier");
        c.roles.nilifier = [nilifier];
        batch.build("upgrade", c);
    }

    // escrow and mode

    function test_escrow_mustBeAnotherContract() public {
        c.escrow = address(0);
        _expectNoBuild("upgrade", "config: escrow not set");
        c.escrow = escrowAddr;
        _expectNoBuild("upgrade", "config: escrow has no code on this chain");
        c.escrow = c.oapp;
        _expectNoBuild("upgrade", "config: escrow is an ETHFI contract");
    }

    function test_mode_onlyBlacklistBuilds() public {
        c.allowlistMode = 0;
        _expectNoBuild("upgrade", "config: allowlistMode not set");
        c.allowlistMode = 2;
        _expectNoBuild("upgrade", "config: Whitelist mode needs a whitelist, use Blacklist");
    }

    function test_upgrade_startsInBlacklistModeWithAnEmptyList() public {
        _execute("upgrade");
        EtherfiOFTAdapterUpgradeable app = EtherfiOFTAdapterUpgradeable(c.oapp);
        assertEq(uint256(app.allowlistMode()), 1);
        assertEq(app.creditRedirectConfig().escrow, safe);
        assertTrue(app.isAllowlisted(alice));
        assertTrue(app.isAllowlisted(bob));
    }

    // limits

    function test_limits_everyLiveLaneNeedsAnEntry() public {
        vm.prank(safe);
        EtherfiOFTAdapterUpgradeable(c.oapp).setPeer(30332, remotePeer); // a lane config.json lacks
        _expectNoBuild("upgrade", "config.json has no rate limit on ethereum for id 30332");
    }

    function test_limits_noExtraOrRepeatedEntry() public {
        c.rateLimits.push(c.rateLimits[0]);
        _expectNoBuild("upgrade", "config.json repeats an id or names an unknown lane");
        c.rateLimits[5].id = 30332;
        _expectNoBuild("upgrade", "config.json repeats an id or names an unknown lane");
    }

    function test_limits_windowIsOneSecondToThirtyDays() public {
        string memory reason = "rate limit window must be 1 second to 30 days for id 30110";
        uint32[3] memory bad = [uint32(0), 30 days + 1, type(uint32).max];
        for (uint256 i = 0; i < bad.length; i++) {
            c.rateLimits[0].outboundWindow = bad[i];
            _expectNoBuild("upgrade", reason);
            c.rateLimits[0].outboundWindow = 30 days;
            c.rateLimits[0].inboundWindow = bad[i];
            _expectNoBuild("upgrade", reason);
            c.rateLimits[0].inboundWindow = 1;
        }
        batch.build("upgrade", c);
        c.rateLimits[4].inboundWindow = 0;
        _expectNoBuild("upgrade", "rate limit window must be 1 second to 30 days for id 4294967296");
    }

    function test_limits_aggregateCoversTheLargestLane() public {
        c.rateLimits[2].inboundLimit = 150 ether + 1;
        _expectNoBuild("upgrade", "aggregate inbound limit is below a lane inbound limit");
        c.rateLimits[2].inboundLimit = 150 ether;
        batch.build("upgrade", c);
        c.rateLimits[4].outboundLimit = 1;
        _expectNoBuild(
            "upgrade", "aggregate id has no outbound direction: set both outbound fields to 0"
        );
    }

    // phases

    function test_phases_repeatsUndoNothing() public {
        _expectNoBuild("freeze", "the upgrade phase still has calls to execute");
        _expectNoBuild("switch", "the upgrade phase still has calls to execute");
        _execute("upgrade");
        _expectNoBuild("switch", "lane still sends, run the freeze phase first: 30110");
        assertEq(_execute("freeze").length, 2);
        _assertNothingLeft("upgrade");
        _expectClosed(ARB_EID);
        _expectClosed(BASE_EID);

        assertEq(_execute("switch").length, 4);
        _assertNothingLeft("freeze");
        _assertNothingLeft("upgrade");
        assertEq(endpoint.getSendLibrary(c.oapp, ARB_EID), address(msgLib));
        assertFalse(endpoint.isDefaultSendLibrary(c.oapp, ARB_EID), "the pinned library is back");
        assertEq(
            EtherfiOFTAdapterUpgradeable(c.oapp).peers(ARB_EID), bytes32(uint256(uint160(newArb)))
        );
    }

    function test_freeze_needsBothNewAdapters() public {
        _execute("upgrade");
        c.newAdapters[1] = address(0);
        _expectNoBuild("freeze", "config: newAdapter not set for chain 30184");
    }

    function test_freeze_refusesALibraryTheSwitchCouldNotRestore() public {
        _execute("upgrade");
        vm.prank(safe);
        endpoint.setSendLibrary(c.oapp, BASE_EID, address(0)); // back to the LayerZero default
        _expectNoBuild("freeze", "the switch could not restore the send library of lane 30184");
    }

    // output

    function test_run_removesOldFilesWhenTheBuildFails() public {
        string memory base = string.concat(DIR, "/run/missing-upgrade");
        vm.createDir(string.concat(DIR, "/run"), true);
        vm.writeFile(string.concat(base, ".json"), "old");
        vm.writeFile(string.concat(base, "-guardian.json"), "old");
        vm.setEnv("OFT_CONTROLS_OUT", string.concat(DIR, "/run"));
        vm.setEnv("PHASE", "upgrade");
        vm.setEnv("TARGET_CHAIN", "missing");
        vm.setEnv("OFT_CONTROLS_CONFIG", "test/oft-controls/config.test.json");
        vm.expectRevert(); // config.json has no such chain
        batch.run();
        assertFalse(vm.isFile(string.concat(base, ".json")));
        assertFalse(vm.isFile(string.concat(base, "-guardian.json")));
    }

    function test_write_splitsCallsBySigner() public {
        vm.createDir(string.concat(DIR, "/split"), true);
        string memory base = string.concat(DIR, "/split/ethereum-upgrade");
        batch.clearBundles(base);
        c.roles.guardian = guardian;
        vm.etch(guardian, hex"00");
        BatchBase.Call[] memory calls = batch.build("upgrade", c);
        batch.writeBundles(base, c, calls);

        string memory mine = vm.readFile(string.concat(base, ".json"));
        string memory theirs = vm.readFile(string.concat(base, "-guardian.json"));
        uint256 guardianCalls;
        for (uint256 i = 0; i < calls.length; i++) {
            bool isGuardian = calls[i].from == guardian;
            uint256 index = isGuardian ? guardianCalls++ : i - guardianCalls;
            string memory item = string.concat(".transactions[", vm.toString(index), "]");
            string memory json = isGuardian ? theirs : mine;
            assertEq(vm.parseJsonAddress(json, string.concat(item, ".to")), calls[i].target);
            assertEq(vm.parseJsonBytes(json, string.concat(item, ".data")), calls[i].data);
        }
        assertEq(guardianCalls, 2, "one PAUSER_ROLE grant per pauser");
        batch.clearBundles(base);
        assertFalse(vm.isFile(string.concat(base, ".json")));
    }

    function _expectClosed(
        uint32 eid
    ) private {
        _expectSendRevert(
            c.oapp, alice, eid, 0, abi.encodeWithSelector(Errors.LZ_NotImplemented.selector)
        );
    }
}

/// @notice The batch builder on an L2: the new adapter's checks and the order of the migration.
contract BatchBuilderL2Test is BuilderTestBase {
    function setUp() public {
        _setUpArbitrum();
    }

    function test_newAdapter_mustMatchLocalBuild() public {
        c.newAdapters[0] = address(
            new EtherfiMintBurnOFTAdapter(
                c.token,
                EtherfiMintBurnOFTAdapter(c.oldAdapter).minterBurner(),
                address(endpoint),
                alice
            )
        );
        c.newAdapter = c.newAdapters[0];
        _expectNoBuild("upgrade", "newAdapter: owner is not the Safe");
        c.newAdapters[0] = address(new EthfiL2Token());
        c.newAdapter = c.newAdapters[0];
        _expectNoBuild(
            "upgrade", "newAdapter: code differs from the local build of this commit and profile"
        );
    }

    function test_escrow_isNotTheTokenOrAnAdapter() public {
        address[3] memory bad = [c.token, c.oldAdapter, c.newAdapter];
        for (uint256 i = 0; i < bad.length; i++) {
            c.escrow = bad[i];
            _expectNoBuild("upgrade", "config: escrow is an ETHFI contract");
        }
    }

    function test_lanes_everyLiveLaneExceptScrollIsListed() public {
        c.lanes = [ETH_EID, BASE_EID];
        _expectNoBuild("upgrade", "live lane is missing from lanes in config.json: 30111");
    }

    function test_phases_repeatsUndoNothing() public {
        _expectNoBuild("freeze", "the upgrade phase still has calls to execute");
        _execute("upgrade");
        _expectNoBuild("switch", "lane still sends, run the freeze phase first: 30101");
        assertEq(_execute("freeze").length, 4, "every lane, Scroll included");
        _assertNothingLeft("upgrade");
        assertEq(_execute("switch").length, 1);
        _assertNothingLeft("upgrade");
        _assertNothingLeft("freeze");
        assertEq(EthfiL2Token(c.token).minter(), c.newAdapter);
    }

    function test_switch_refusesAnAdapterThatIsNotReady() public {
        _execute("upgrade");
        _execute("freeze");
        EtherfiMintBurnOFTAdapter adapter = EtherfiMintBurnOFTAdapter(c.newAdapter);
        string memory reason = "the upgrade phase still has calls to execute";
        uint256 ready = vm.snapshot();

        vm.prank(safe);
        adapter.setPeer(OP_EID, bytes32(0));
        _expectNoBuild("switch", reason);
        vm.revertTo(ready);
        vm.prank(safe);
        endpoint.setReceiveLibrary(c.newAdapter, OP_EID, address(0), 0);
        _expectNoBuild("switch", reason);
        vm.revertTo(ready);
        vm.prank(safe);
        endpoint.setSendLibrary(c.newAdapter, OP_EID, address(0));
        _expectNoBuild(
            "switch", "old adapter is frozen and newAdapter has no send library for lane 30111"
        );
        vm.revertTo(ready);
        _setLimit(c.newAdapter, OP_EID, 1 ether, 1 ether, 1 hours);
        _expectNoBuild("switch", reason);
        vm.revertTo(ready);
        bytes32 role = adapter.PAUSER_ROLE();
        vm.prank(safe);
        adapter.revokeRole(role, safe);
        _expectNoBuild("switch", reason);
        vm.revertTo(ready);
        assertEq(batch.build("switch", c).length, 1);
    }

    /// @dev Messages execute in any order, so one can wait far below the newest nonce.
    function test_switch_findsAnOldUndeliveredMessage() public {
        _execute("upgrade");
        _execute("freeze");
        Origin memory old;
        bytes32 oldGuid;
        bytes memory oldMessage;
        for (uint256 i = 1; i <= 80; i++) {
            (Origin memory origin, bytes32 guid, bytes memory message) =
                _verify(c.oldAdapter, ETH_EID, _oldPeer(ETH_EID), bob, 0);
            if (i == 3) {
                (old, oldGuid, oldMessage) = (origin, guid, message);
                continue;
            }
            vm.prank(safe);
            endpoint.clear(c.oldAdapter, origin, guid, message);
        }
        assertEq(endpoint.lazyInboundNonce(c.oldAdapter, ETH_EID, _oldPeer(ETH_EID)), 80);
        _expectNoBuild("switch", "messages are verified but not executed from 30101");
        vm.prank(safe);
        endpoint.clear(c.oldAdapter, old, oldGuid, oldMessage);
        assertEq(batch.build("switch", c).length, 1);
    }
}

/// @notice The checks on config.json itself.
contract ControlsConfigTest is BuilderTestBase {
    string[4] private names = ["ethereum", "optimism", "arbitrum", "base"];
    uint32[4] private eids = [ETH_EID, OP_EID, ARB_EID, BASE_EID];

    function setUp() public {
        _setUpEthereum();
    }

    function test_lanePairs_outboundIsNotAboveTheOtherSideInbound() public {
        batch.checkLanePairs(_json("100", "100", "3600", "3600"));
        batch.checkLanePairs(_json("99", "100", "3600", "3600"));
        vm.expectRevert(
            bytes("outbound limit ethereum -> optimism is above the inbound limit on optimism")
        );
        batch.checkLanePairs(_json("101", "100", "3600", "3600"));
    }

    function test_numbers_areNeverCutOrDefaulted() public {
        vm.expectRevert(
            abi.encodeWithSignature("SafeCastOverflowedUintDowncast(uint8,uint256)", 32, 1 << 32)
        );
        batch.loadChain(_json("1", "1", "4294967296", "1"), "ethereum");
        vm.expectRevert(
            abi.encodeWithSignature("SafeCastOverflowedUintDowncast(uint8,uint256)", 96, 1 << 96)
        );
        batch.loadChain(_json("79228162514264337593543950336", "1", "1", "1"), "ethereum");
        vm.expectRevert(
            bytes("config.json: empty rate limit .chains.ethereum.rateLimits[0].inboundLimit")
        );
        batch.loadChain(_json("1", "", "1", "1"), "ethereum");
    }

    function test_scrollSupply_fitsTheInboundLimits() public {
        string memory json = vm.readFile("script/oft-controls/config.json");
        batch.checkScrollSupply(json, 25_000 ether);
        vm.expectRevert(bytes("inbound limit from Scroll is below its supply on ethereum"));
        batch.checkScrollSupply(json, 25_000 ether + 1);
    }

    /// @dev The limits in config.json pass every check of the builder.
    function test_committedConfig_limitsBuild() public {
        string memory json = vm.readFile("script/oft-controls/config.json");
        batch.checkLanePairs(json);
        ChainInputs memory committed = batch.loadChain(json, "ethereum");
        delete c.rateLimits;
        for (uint256 i = 0; i < committed.rateLimits.length; i++) {
            c.rateLimits.push(committed.rateLimits[i]);
        }
        _execute("upgrade");
        EtherfiOFTAdapterUpgradeable app = EtherfiOFTAdapterUpgradeable(c.oapp);
        assertEq(app.rateLimits(OP_EID).inboundLimit, 1_500_000 ether);
        assertEq(app.rateLimits(OP_EID).outboundLimit, 2_500_000 ether);
        assertEq(app.rateLimits(AGGREGATE_ID).inboundLimit, 1_750_000 ether);
    }

    function test_committedConfig_hasTheAgreedRoles() public view {
        string memory json = vm.readFile("script/oft-controls/config.json");
        for (uint256 i = 0; i < names.length; i++) {
            string memory p = string.concat(".chains.", names[i]);
            address chainSafe = vm.parseJsonAddress(json, string.concat(p, ".safe"));
            address[] memory pausers =
                vm.parseJsonAddressArray(json, string.concat(p, ".roles.pauser"));
            assertEq(pausers.length, 2);
            assertEq(pausers[1], chainSafe);
            assertEq(vm.parseJsonAddress(json, string.concat(p, ".roles.guardian")), chainSafe);
            assertEq(vm.parseJsonAddress(json, string.concat(p, ".escrow")), chainSafe);
            assertEq(vm.parseJsonString(json, string.concat(p, ".allowlistMode")), "Blacklist");
        }
    }

    /// @dev The four chains with the same limit on every lane.
    function _json(
        string memory outbound,
        string memory inbound,
        string memory outboundWindow,
        string memory inboundWindow
    ) private view returns (string memory json) {
        for (uint256 i = 0; i < names.length; i++) {
            string memory limits;
            for (uint256 j = 0; j < names.length; j++) {
                if (i == j) continue;
                limits = string.concat(
                    limits,
                    bytes(limits).length == 0 ? "" : ",",
                    '{"id":"',
                    vm.toString(eids[j]),
                    '","outboundLimit":"',
                    outbound,
                    '","inboundLimit":"',
                    inbound,
                    '","outboundWindow":"',
                    outboundWindow
                );
                limits = string.concat(limits, '","inboundWindow":"', inboundWindow, '"}');
            }
            json = string.concat(json, i == 0 ? "" : ",", '"', names[i], '":{"chainId":1,"eid":');
            json = string.concat(json, vm.toString(eids[i]), ',"rateLimits":[', limits, "]}");
        }
        json = string.concat('{"chains":{', json, "}}");
    }
}
