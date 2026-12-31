// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/console.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {OFTUpgradeable} from "src/OFT/OFTUpgradeable.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {IOFTContext} from "script/oft-controls/ControlsBuild.sol";
import {ChainInputs, ControlsConfig} from "script/oft-controls/ControlsConfig.sol";

/// @notice Deploys what the OFT controls rollout needs on one chain:
/// - Ethereum: a new EtherfiOFTAdapterUpgradeable implementation for the lockbox.
/// - Optimism: a new OFTUpgradeable implementation.
/// - Arbitrum and Base: a new EthfiL2Token implementation and a new EtherfiMintBurnOFTAdapter whose
///   owner, delegate and DEFAULT_ADMIN_ROLE holder is the chain Safe. Constructor arguments come
///   from the live contracts. Build with FOUNDRY_PROFILE=oft-controls so the bytecode matches the
///   size check.
///
///   FOUNDRY_PROFILE=oft-controls TARGET_CHAIN=arbitrum forge script \
///     script/oft-controls/DeployControls.s.sol --rpc-url <rpc>
///
/// Writes output/oft-controls/<chain>-deployments.json. Copy the addresses into config.json. The batch
/// builder compares both with a local build, so build the batches with the same profile and commit.
contract DeployControls is ControlsConfig {
    function run() external {
        string memory json = vm.readFile(vm.envOr("OFT_CONTROLS_CONFIG", DEFAULT_CONFIG));
        ChainInputs memory c = _loadChain(json, vm.envString("TARGET_CHAIN"));
        require(block.chainid == c.chainId, "RPC chain id does not match TARGET_CHAIN");
        vm.startBroadcast();
        (address implementation, address adapter) = deploy(c);
        vm.stopBroadcast();
        string memory key = "deployments";
        vm.serializeAddress(key, "implementation", implementation);
        string memory out = vm.serializeAddress(key, "newAdapter", adapter);
        vm.createDir("output/oft-controls", true);
        vm.writeJson(out, string.concat("output/oft-controls/", c.name, "-deployments.json"));
    }

    /// @notice Deploys from live constructor arguments. Public so fork tests use the same code.
    function deploy(
        ChainInputs memory c
    ) public returns (address implementation, address adapter) {
        if (c.token != address(0)) {
            address endpoint = IOFTContext(c.oldAdapter).endpoint();
            require(
                IOFTContext(c.oldAdapter).token() == c.token, "old adapter serves another token"
            );
            implementation = address(new EthfiL2Token());
            adapter = address(
                new EtherfiMintBurnOFTAdapter(c.token, IMintableBurnable(c.token), endpoint, c.safe)
            );
            console.log("EthfiL2Token implementation", implementation);
            console.log("EtherfiMintBurnOFTAdapter", adapter);
        } else if (c.eid == OPTIMISM_EID) {
            implementation = address(new OFTUpgradeable(IOFTContext(c.oapp).endpoint()));
            console.log("OFTUpgradeable implementation", implementation);
        } else {
            address token = IOFTContext(c.oapp).token();
            implementation =
                address(new EtherfiOFTAdapterUpgradeable(token, IOFTContext(c.oapp).endpoint()));
            console.log("EtherfiOFTAdapterUpgradeable implementation", implementation);
        }
    }
}
