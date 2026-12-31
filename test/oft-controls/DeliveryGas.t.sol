// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ILayerZeroEndpointV2,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {IAllowlist} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IAllowlist.sol";
import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {OFTUpgradeable} from "src/OFT/OFTUpgradeable.sol";
import {OFTControls} from "src/OFT/controls/OFTControls.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {ControlsTestBase} from "test/oft-controls/ControlsTestBase.sol";

contract GasCaller {
    function call(
        address target,
        bytes calldata data,
        uint256 gasLimit
    ) external returns (bool ok) {
        (ok,) = target.call{gas: gasLimit}(data);
    }
}

/// @notice Smallest gas that `endpoint.lzReceive` needs with rate limits and Blacklist mode on. The
///         enforced option the upgrade batch sets must leave at least 20% spare in the worst case.
/// @dev Isolation makes every top-level call its own transaction, so each receive starts from cold
///      storage. The lockbox test uses the L2 token because both ETHFI tokens keep vote checkpoints.
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract DeliveryGasTest is ControlsTestBase {
    uint256 internal constant MAX_USE = 224_000; // 80% of the 280,000 the batch enforces

    EthfiL2Token internal token;
    GasCaller internal caller = new GasCaller();
    address internal voter = makeAddr("voter");
    uint256 private id;
    uint256 private clock = 1_766_000_000;

    function setUp() public {
        _deployEndpoint();
        token = EthfiL2Token(
            _proxy(
                address(new EthfiL2Token()),
                abi.encodeCall(EthfiL2Token.initialize, ("ether.fi", "ETHFI", owner))
            )
        );
        token.initializeV2();
        token.initializeV3();
        vm.prank(owner);
        token.setMinter(address(this));
        token.mint(makeAddr("holder"), 1000 ether); // a live token has supply
    }

    function test_gas_mintBurnAdapter() public {
        address app = address(
            new EtherfiMintBurnOFTAdapter(
                address(token), IMintableBurnable(address(token)), address(endpoint), owner
            )
        );
        vm.prank(owner);
        token.setMinter(app);
        _controls(app);
        _measure("mint-burn adapter", app, true);
    }

    function test_gas_lockbox() public {
        address app = _proxy(
            address(new EtherfiOFTAdapterUpgradeable(address(token), address(endpoint))),
            abi.encodeCall(EtherfiOFTAdapterUpgradeable.initialize, (owner))
        );
        EtherfiOFTAdapterUpgradeable(app).initializeV2();
        token.mint(app, 1000 ether);
        _controls(app);
        _setLimit(app, 1 << 32, 0, 1e6 ether, 4 hours);
        _measure("lockbox", app, true);
    }

    function test_gas_optimism() public {
        address app = _proxy(
            address(new OFTUpgradeable(address(endpoint))),
            abi.encodeCall(OFTUpgradeable.initialize, ("ether.fi", "ETHFI", owner))
        );
        OFTUpgradeable(app).initializeV2();
        _controls(app);
        _measure("optimism", app, false);
    }

    function _controls(
        address app
    ) private {
        vm.prank(owner);
        EtherfiMintBurnOFTAdapter(app).setPeer(REMOTE_EID, remotePeer);
        _grantControlRoles(app);
        _setLimit(app, REMOTE_EID, 1e6 ether, 1e6 ether, 4 hours);
        _setEscrow(app, escrowAddr);
        vm.prank(owner);
        OFTControls(app).setAllowlistMode(IAllowlist.AllowlistMode.Blacklist);
    }

    function _measure(
        string memory name,
        address app,
        bool votes
    ) private {
        bytes memory compose = abi.encodePacked(remotePeer, new bytes(320));
        address blocked = makeAddr("blocked");
        vm.prank(blacklister);
        OFTControls(app).setBlacklisted(_allowlistParams(blocked, true));

        _minGas(
            string.concat(name, ": first message on the lane, redirect to an empty escrow"),
            app,
            blocked,
            ""
        );
        _minGas(string.concat(name, ": new recipient"), app, makeAddr("a"), "");
        _minGas(string.concat(name, ": new recipient, compose"), app, makeAddr("b"), compose);
        if (!votes) return;
        address[2] memory holders = [makeAddr("c"), makeAddr("d")];
        for (uint256 i = 0; i < holders.length; i++) {
            vm.prank(holders[i]);
            token.delegate(holders[i]);
        }
        _minGas(string.concat(name, ": new recipient with votes"), app, holders[0], "");
        _minGas(
            string.concat(name, ": new recipient with votes, compose"), app, holders[1], compose
        );
    }

    /// @dev Binary search for the smallest gas limit that delivers, to within 200 gas.
    function _minGas(
        string memory label,
        address app,
        address to,
        bytes memory compose
    ) private {
        clock += 10 minutes;
        vm.warp(clock);
        vm.roll(clock / 12);
        Origin memory origin =
            Origin(REMOTE_EID, remotePeer, endpoint.inboundNonce(app, REMOTE_EID, remotePeer) + 1);
        bytes32 guid = keccak256(abi.encode("gas", ++id));
        bytes memory message =
            abi.encodePacked(bytes32(uint256(uint160(to))), uint64(1 ether / SD_UNIT), compose);
        vm.prank(address(msgLib));
        endpoint.verify(origin, app, keccak256(abi.encodePacked(guid, message)));
        bytes memory data =
            abi.encodeCall(ILayerZeroEndpointV2.lzReceive, (origin, app, guid, message, ""));
        uint256 low = 50_000;
        uint256 high = 1_000_000;
        while (high - low > 200) {
            uint256 mid = (low + high) / 2;
            uint256 snapshot = vm.snapshot();
            bool ok = caller.call(address(endpoint), data, mid);
            vm.revertTo(snapshot);
            if (ok) high = mid;
            else low = mid;
        }
        emit log_named_uint(label, high);
        assertLt(high, MAX_USE, label);
        assertTrue(caller.call(address(endpoint), data, high));
    }
}
