// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/console.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {GnosisHelpers} from "script/utils/GnosisHelpers.sol";
import {ControlsConfig} from "script/oft-controls/ControlsConfig.sol";

interface IControlsApp {
    function peers(
        uint32 eid
    ) external view returns (bytes32);
    function enforcedOptions(
        uint32 eid,
        uint16 msgType
    ) external view returns (bytes memory);
    function endpoint() external view returns (ILayerZeroEndpointV2);
    function minter() external view returns (address);
}

/// @notice What every part of the batch builder shares: the list of calls, live reads and the Safe
///         Transaction Builder output.
abstract contract BatchBase is ControlsConfig, GnosisHelpers {
    struct Call {
        address target;
        bytes data;
        string note;
        bool asGuardian;
    }

    bytes32 internal constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 internal constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    Call[] internal calls;

    function _hasRole(
        address app,
        bytes32 role,
        address holder
    ) internal view returns (bool) {
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("hasRole(bytes32,address)", role, holder));
        return ok && ret.length == 32 && abi.decode(ret, (bool));
    }

    function _readUint(
        address app,
        bytes memory data
    ) internal view returns (uint256) {
        (bool ok, bytes memory ret) = app.staticcall(data);
        return ok && ret.length == 32 ? abi.decode(ret, (uint256)) : 0;
    }

    function _blockedLibrary(
        ILayerZeroEndpointV2 ep
    ) internal view returns (address) {
        (bool ok, bytes memory ret) =
            address(ep).staticcall(abi.encodeWithSignature("blockedLibrary()"));
        require(ok && ret.length == 32, "endpoint has no blockedLibrary()");
        return abi.decode(ret, (address));
    }

    function _note(
        string memory what,
        uint256 id
    ) internal pure returns (string memory) {
        return string.concat(what, " ", vm.toString(id));
    }

    // ---------------------------------------------------------------------------------------------
    // output
    // ---------------------------------------------------------------------------------------------

    function _push(
        address target,
        bytes memory data,
        string memory note
    ) internal {
        calls.push(Call(target, data, note, false));
    }

    function _write(
        string memory file,
        uint256 chainId,
        address signer,
        Call[] memory out,
        bool asGuardian
    ) internal {
        uint256 n;
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].asGuardian == asGuardian) n++;
        }
        if (n == 0) return;
        require(signer != address(0), "guardian not set for the guardian bundle");
        string memory json = _getGnosisHeader(vm.toString(chainId), addressToHex(signer));
        uint256 written;
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].asGuardian != asGuardian) continue;
            written++;
            json = string.concat(
                json,
                _getGnosisTransaction(
                    addressToHex(out[i].target), iToHex(out[i].data), "0", written == n
                )
            );
        }
        vm.writeFile(file, json);
        console.log("Wrote %s (%s calls, signer %s)", file, n, signer);
    }
}
