// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    EnforcedOptionParam
} from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppOptionsType3.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {console} from "forge-std/console.sol";
import {GnosisHelpers} from "script/utils/GnosisHelpers.sol";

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
    function owner() external view returns (address);
}

/// @notice What every part of the batch builders shares: the list of calls, simulation, live reads and
///         the Safe Transaction Builder output.
abstract contract BatchBase is GnosisHelpers {
    using OptionsBuilder for bytes;

    struct Call {
        address from;
        address target;
        bytes data;
        string note;
    }

    /// @dev Gas a source chain pays for `lzReceive`. The most expensive delivery measured by
    ///      test/oft-controls/DeliveryGas.t.sol stays under 80% of it.
    uint128 internal constant RECEIVE_GAS = 280_000;

    bytes32 internal constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    bytes32 internal constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    Call[] internal calls;

    /// @notice Executes every call on the current fork as the account that will sign it.
    function simulate(
        Call[] memory out
    ) public {
        for (uint256 i = 0; i < out.length; i++) {
            vm.prank(out[i].from);
            (bool ok, bytes memory ret) = out[i].target.call(out[i].data);
            if (!ok) {
                console.log("Simulation failed: %s, from %s", out[i].note, out[i].from);
                assembly ("memory-safe") {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    /// @dev Sets the lzReceive gas for both message types on each lane that has less than RECEIVE_GAS.
    function _raiseReceiveGas(
        address from,
        address app,
        uint32[] memory eids
    ) internal {
        EnforcedOptionParam[] memory params = new EnforcedOptionParam[](eids.length * 2);
        bytes memory target = OptionsBuilder.newOptions().addExecutorLzReceiveOption(RECEIVE_GAS, 0);
        uint256 n;
        for (uint256 i = 0; i < eids.length; i++) {
            for (uint16 msgType = 1; msgType <= 2; msgType++) {
                if (_receiveGas(app, eids[i], msgType) >= RECEIVE_GAS) continue;
                params[n++] = EnforcedOptionParam(eids[i], msgType, target);
            }
        }
        if (n == 0) return;
        assembly ("memory-safe") {
            mstore(params, n)
        }
        _push(
            from,
            app,
            abi.encodeWithSignature("setEnforcedOptions((uint32,uint16,bytes)[])", params),
            "setEnforcedOptions: raise lzReceive gas"
        );
    }

    /// @dev Reads the gas from a type 3 option that holds exactly one lzReceive entry without native
    ///      value. An empty option is 0. Any other shape reverts, so nothing is overwritten unseen.
    function _receiveGas(
        address app,
        uint32 eid,
        uint16 msgType
    ) internal view returns (uint128 gasLimit) {
        bytes memory live = IControlsApp(app).enforcedOptions(eid, msgType);
        if (live.length == 0) return 0;
        require(live.length == 22, _note("unexpected enforced option on lane", eid));
        assembly ("memory-safe") {
            gasLimit := and(mload(add(live, 22)), 0xffffffffffffffffffffffffffffffff)
        }
        bytes memory expected = OptionsBuilder.newOptions().addExecutorLzReceiveOption(gasLimit, 0);
        require(
            keccak256(live) == keccak256(expected), _note("unexpected enforced option on lane", eid)
        );
    }

    /// @dev Code of 23 bytes is an EIP-7702 delegation, so the holder is still an externally owned key.
    function _isContract(
        address who
    ) internal view returns (bool) {
        return who.code.length != 0 && who.code.length != 23;
    }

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

    function _peerOf(
        address app
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(app)));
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
        address from,
        address target,
        bytes memory data,
        string memory note
    ) internal {
        calls.push(Call(from, target, data, note));
    }

    /// @dev Copies the calls out of storage and prints them.
    function _takeCalls() internal view returns (Call[] memory out) {
        out = calls;
        for (uint256 i = 0; i < out.length; i++) {
            console.log("  %s: %s", vm.toString(i + 1), out[i].note);
        }
    }

    function _outputDir() internal view returns (string memory) {
        return vm.envOr("OFT_CONTROLS_OUT", string("output/oft-controls"));
    }

    function _removeIfPresent(
        string memory file
    ) internal {
        if (vm.isFile(file)) vm.removeFile(file);
    }

    /// @dev Writes the calls `signer` sends as one Safe Transaction Builder file, if there are any.
    function _write(
        string memory file,
        uint256 chainId,
        address signer,
        Call[] memory out
    ) internal {
        uint256 n;
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].from == signer) n++;
        }
        if (n == 0) return;
        string memory json = _getGnosisHeader(vm.toString(chainId), addressToHex(signer));
        uint256 written;
        for (uint256 i = 0; i < out.length; i++) {
            if (out[i].from != signer) continue;
            written++;
            json = string.concat(
                json,
                _getGnosisTransaction(
                    addressToHex(out[i].target), iToHex(out[i].data), "0", written == n
                )
            );
        }
        vm.writeFile(file, json);
        console.log("Wrote %s (%s calls, signer %s)", file, vm.toString(n), signer);
    }
}
