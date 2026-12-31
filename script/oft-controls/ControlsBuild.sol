// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {EtherfiMintBurnOFTAdapter} from "src/OFT/EtherfiMintBurnOFTAdapter.sol";
import {EtherfiOFTAdapterUpgradeable} from "src/OFT/EtherfiOFTAdapterUpgradeable.sol";
import {OFTUpgradeable} from "src/OFT/OFTUpgradeable.sol";
import {EthfiL2Token} from "src/token/EthfiL2Token.sol";
import {ChainInputs, ControlsConfig} from "script/oft-controls/ControlsConfig.sol";

interface IOFTContext {
    function endpoint() external view returns (address);
    function token() external view returns (address);
}

/// @notice Creation code of what the rollout deploys on each chain, with constructor arguments read
///         from the live contracts, and the check that a deployed contract is that build.
abstract contract ControlsBuild is ControlsConfig {
    function _implementationCode(
        ChainInputs memory c
    ) internal view returns (bytes memory) {
        if (c.token != address(0)) return type(EthfiL2Token).creationCode;
        address endpoint = IOFTContext(c.oapp).endpoint();
        if (c.eid == OPTIMISM_EID) {
            return abi.encodePacked(type(OFTUpgradeable).creationCode, abi.encode(endpoint));
        }
        return abi.encodePacked(
            type(EtherfiOFTAdapterUpgradeable).creationCode,
            abi.encode(IOFTContext(c.oapp).token(), endpoint)
        );
    }

    function _adapterCode(
        ChainInputs memory c
    ) internal view returns (bytes memory) {
        require(IOFTContext(c.oldAdapter).token() == c.token, "old adapter serves another token");
        return abi.encodePacked(
            type(EtherfiMintBurnOFTAdapter).creationCode,
            abi.encode(c.token, c.token, IOFTContext(c.oldAdapter).endpoint(), c.safe)
        );
    }

    /// @dev Runs the local creation code at the deployed address and compares the code hashes. It has
    ///      to run at that address because a UUPS implementation stores its own address in its code.
    ///      The state is rolled back.
    function _requireLocalBuild(
        address deployed,
        bytes memory creationCode,
        string memory what
    ) internal {
        bytes32 live = deployed.codehash;
        require(deployed.code.length != 0, string.concat(what, ": no code at the config address"));
        uint256 snapshot = vm.snapshot();
        vm.etch(deployed, creationCode);
        (bool ok, bytes memory runtime) = deployed.call("");
        vm.revertTo(snapshot);
        require(ok, string.concat(what, ": the local build does not deploy"));
        require(
            keccak256(runtime) == live,
            string.concat(what, ": code differs from the local build of this commit and profile")
        );
    }
}
