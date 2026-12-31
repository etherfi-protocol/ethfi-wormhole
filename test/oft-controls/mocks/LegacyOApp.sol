// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IDelegateSetter {
    function setDelegate(
        address delegate
    ) external;
}

/// @notice An OApp without a lane pause, like the live ETHFI contracts before the upgrade.
contract LegacyOApp {
    address public immutable endpoint;
    mapping(uint32 eid => bytes32) public peers;

    constructor(
        address _endpoint,
        address delegate
    ) {
        endpoint = _endpoint;
        IDelegateSetter(_endpoint).setDelegate(delegate);
    }

    function setPeer(
        uint32 eid,
        bytes32 peer
    ) external {
        peers[eid] = peer;
    }
}
