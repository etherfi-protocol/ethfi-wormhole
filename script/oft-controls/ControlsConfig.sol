// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";

/// @notice Who gets each control role on one chain. A zero address means "not decided": the batch
///         skips it.
struct RoleHolders {
    address pauser;
    address unpauser;
    address blacklister;
    address whitelister;
    address messageOperator;
    address nilifier;
    address guardian;
}

/// @notice One LayerZero rate-limit id (a peer EID, or the lockbox aggregate id). A zero window turns
///         that direction off, so it has no limit. An id with no entry has no config and is closed.
struct LaneLimit {
    uint256 id;
    uint96 outboundLimit;
    uint96 inboundLimit;
    uint32 outboundWindow;
    uint32 inboundWindow;
}

/// @notice Everything the batch builder needs for one chain. Addresses that are zero are skipped.
struct ChainInputs {
    string name;
    uint256 chainId;
    uint32 eid;
    address safe;
    /// @dev Ethereum lockbox or Optimism OFT. Zero on Arbitrum and Base.
    address oapp;
    /// @dev EthfiL2Token proxy on Arbitrum and Base.
    address token;
    /// @dev The live, non-upgradeable mint-burn adapter on Arbitrum and Base.
    address oldAdapter;
    /// @dev The replacement mint-burn adapter on Arbitrum and Base, from DeployControls.
    address newAdapter;
    /// @dev New implementation for the lockbox, the OFT or the L2 token, from DeployControls.
    address implementation;
    address escrow;
    /// @dev 0 = leave as is, 1 = Blacklist, 2 = Whitelist. Open is the default after the upgrade.
    uint8 allowlistMode;
    RoleHolders roles;
    LaneLimit[] rateLimits;
    /// @dev Lanes the new L2 adapter serves. Peers for these come from the old adapter, except
    ///      Arbitrum and Base, which point at the other chain's new adapter.
    uint32[] lanes;
    /// @dev New adapter addresses keyed by EID, for peer updates on every chain.
    uint32[] newAdapterEids;
    address[] newAdapters;
}

/// @notice Reads script/oft-controls/config.json. Empty strings stay zero, so undecided values are
///         skipped.
abstract contract ControlsConfig is Script {
    uint32 internal constant ETHEREUM_EID = 30101;
    uint32 internal constant ARBITRUM_EID = 30110;
    uint32 internal constant OPTIMISM_EID = 30111;
    uint32 internal constant BASE_EID = 30184;

    string internal constant DEFAULT_CONFIG = "script/oft-controls/config.json";

    /// @notice Public so fork tests start from the committed config and fill in only the undecided
    ///         values.
    function loadChain(
        string memory json,
        string memory name
    ) public view returns (ChainInputs memory) {
        return _loadChain(json, name);
    }

    function _loadChain(
        string memory json,
        string memory name
    ) internal view returns (ChainInputs memory c) {
        string memory p = string.concat(".chains.", name);
        c.name = name;
        c.chainId = vm.parseJsonUint(json, string.concat(p, ".chainId"));
        c.eid = uint32(vm.parseJsonUint(json, string.concat(p, ".eid")));
        c.safe = _address(json, string.concat(p, ".safe"));
        c.oapp = _address(json, string.concat(p, ".oapp"));
        c.token = _address(json, string.concat(p, ".token"));
        c.oldAdapter = _address(json, string.concat(p, ".oldAdapter"));
        c.implementation = _address(json, string.concat(p, ".implementation"));
        c.escrow = _address(json, string.concat(p, ".escrow"));
        c.allowlistMode = uint8(_uint(json, string.concat(p, ".allowlistMode")));
        c.roles = _roles(json, string.concat(p, ".roles"));
        c.rateLimits = _rateLimits(json, string.concat(p, ".rateLimits"));
        c.lanes = _eids(json, string.concat(p, ".lanes"));
        (c.newAdapterEids, c.newAdapters) = _newAdapters(json);
        c.newAdapter = _newAdapterFor(c, c.eid);
    }

    function _newAdapterFor(
        ChainInputs memory c,
        uint32 eid
    ) internal pure returns (address) {
        for (uint256 i = 0; i < c.newAdapterEids.length; i++) {
            if (c.newAdapterEids[i] == eid) return c.newAdapters[i];
        }
        return address(0);
    }

    function _roles(
        string memory json,
        string memory p
    ) private view returns (RoleHolders memory r) {
        r.pauser = _address(json, string.concat(p, ".pauser"));
        r.unpauser = _address(json, string.concat(p, ".unpauser"));
        r.blacklister = _address(json, string.concat(p, ".blacklister"));
        r.whitelister = _address(json, string.concat(p, ".whitelister"));
        r.messageOperator = _address(json, string.concat(p, ".messageOperator"));
        r.nilifier = _address(json, string.concat(p, ".nilifier"));
        r.guardian = _address(json, string.concat(p, ".guardian"));
    }

    /// @dev Every field is required; a half-filled entry is dropped and its lane stays unconfigured,
    ///      which the upgrade phase rejects.
    function _rateLimits(
        string memory json,
        string memory p
    ) private view returns (LaneLimit[] memory out) {
        uint256 n = _count(json, p);
        LaneLimit[] memory tmp = new LaneLimit[](n);
        uint256 kept;
        for (uint256 i = 0; i < n; i++) {
            string memory e = string.concat(p, "[", vm.toString(i), "]");
            if (!_complete(json, e)) continue;
            tmp[kept++] = LaneLimit({
                id: vm.parseUint(_string(json, string.concat(e, ".id"))),
                outboundLimit: uint96(_uint(json, string.concat(e, ".outboundLimit"))),
                inboundLimit: uint96(_uint(json, string.concat(e, ".inboundLimit"))),
                outboundWindow: uint32(_uint(json, string.concat(e, ".outboundWindow"))),
                inboundWindow: uint32(_uint(json, string.concat(e, ".inboundWindow")))
            });
        }
        out = new LaneLimit[](kept);
        for (uint256 i = 0; i < kept; i++) {
            out[i] = tmp[i];
        }
    }

    function _complete(
        string memory json,
        string memory e
    ) private view returns (bool) {
        string[5] memory keys =
            [".id", ".outboundLimit", ".inboundLimit", ".outboundWindow", ".inboundWindow"];
        for (uint256 i = 0; i < keys.length; i++) {
            if (bytes(_string(json, string.concat(e, keys[i]))).length == 0) return false;
        }
        return true;
    }

    function _eids(
        string memory json,
        string memory p
    ) private view returns (uint32[] memory out) {
        if (!vm.keyExistsJson(json, p)) return out;
        uint256[] memory raw = vm.parseJsonUintArray(json, p);
        out = new uint32[](raw.length);
        for (uint256 i = 0; i < raw.length; i++) {
            out[i] = uint32(raw[i]);
        }
    }

    function _newAdapters(
        string memory json
    ) private view returns (uint32[] memory eids, address[] memory addrs) {
        eids = new uint32[](2);
        addrs = new address[](2);
        eids[0] = ARBITRUM_EID;
        eids[1] = BASE_EID;
        addrs[0] = _address(json, ".chains.arbitrum.newAdapter");
        addrs[1] = _address(json, ".chains.base.newAdapter");
    }

    function _count(
        string memory json,
        string memory p
    ) private view returns (uint256 n) {
        while (vm.keyExistsJson(json, string.concat(p, "[", vm.toString(n), "]"))) n++;
    }

    function _string(
        string memory json,
        string memory key
    ) internal view returns (string memory) {
        if (!vm.keyExistsJson(json, key)) return "";
        return vm.parseJsonString(json, key);
    }

    function _address(
        string memory json,
        string memory key
    ) internal view returns (address) {
        string memory s = _string(json, key);
        return bytes(s).length == 0 ? address(0) : vm.parseAddress(s);
    }

    function _uint(
        string memory json,
        string memory key
    ) internal view returns (uint256) {
        string memory s = _string(json, key);
        return bytes(s).length == 0 ? 0 : vm.parseUint(s);
    }
}
