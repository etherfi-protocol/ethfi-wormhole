// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    ILayerZeroEndpointV2
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

interface IPeers {
    function peers(
        uint32 eid
    ) external view returns (bytes32);
}

interface IBlockedLibrary {
    function blockedLibrary() external view returns (address);
}

/// @notice Live reads of LayerZero lanes, shared by the scripts in this folder.
library LaneReads {
    /// @dev LayerZero mainnet endpoint ids start at 30101. The highest one in use in December 2026 is
    ///      below 30500, so this range covers every chain an ETHFI contract can peer today.
    uint32 internal constant FIRST_EID = 30101;
    uint32 internal constant LAST_EID = 30600;

    /// @notice Every EID the app has a peer for.
    function livePeers(
        address app
    ) internal view returns (uint32[] memory out) {
        uint32[] memory tmp = new uint32[](LAST_EID - FIRST_EID + 1);
        uint256 n;
        for (uint32 eid = FIRST_EID; eid <= LAST_EID; eid++) {
            if (IPeers(app).peers(eid) != bytes32(0)) tmp[n++] = eid;
        }
        out = new uint32[](n);
        for (uint256 i = 0; i < n; i++) {
            out[i] = tmp[i];
        }
    }

    /// @notice True when the app itself points the lane's send library at the endpoint's
    ///         BlockedMessageLib, which reverts every send, zero-amount sends included.
    function sendBlocked(
        ILayerZeroEndpointV2 endpoint,
        address app,
        uint32 eid
    ) internal view returns (bool) {
        return !endpoint.isDefaultSendLibrary(app, eid)
            && endpoint.getSendLibrary(app, eid) == blockedLibrary(endpoint);
    }

    /// @notice Same as `sendBlocked` for the receive library, which stops new verifications.
    function receiveBlocked(
        ILayerZeroEndpointV2 endpoint,
        address app,
        uint32 eid
    ) internal view returns (bool) {
        (address lib, bool isDefault) = endpoint.getReceiveLibrary(app, eid);
        return !isDefault && lib == blockedLibrary(endpoint);
    }

    /// @notice The previous receive library while its grace period is open, else zero. The endpoint
    ///         still accepts verifications from it, whatever the current receive library is.
    function graceLibrary(
        ILayerZeroEndpointV2 endpoint,
        address app,
        uint32 eid
    ) internal view returns (address) {
        (address lib, uint256 expiry) = endpoint.receiveLibraryTimeout(app, eid);
        return expiry > block.number ? lib : address(0);
    }

    function blockedLibrary(
        ILayerZeroEndpointV2 endpoint
    ) internal view returns (address) {
        return IBlockedLibrary(address(endpoint)).blockedLibrary();
    }

    /// @notice Counts the messages of one pathway that are verified but not executed.
    /// @dev Messages can execute out of order, so an old one can wait below the lazy nonce. The
    ///      endpoint deletes a payload hash only when the message executes or is removed, so reading
    ///      every nonce from 1 to the last verified one finds them all.
    function verifiedPending(
        ILayerZeroEndpointV2 endpoint,
        address app,
        uint32 srcEid,
        bytes32 sender
    ) internal view returns (uint256 pending) {
        uint64 verified = endpoint.inboundNonce(app, srcEid, sender);
        for (uint64 nonce = 1; nonce <= verified; nonce++) {
            if (endpoint.inboundPayloadHash(app, srcEid, sender, nonce) != bytes32(0)) pending++;
        }
    }
}
