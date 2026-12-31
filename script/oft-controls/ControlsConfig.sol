// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Script} from "forge-std/Script.sol";

/// @notice Who gets each control role on one chain. Every role except GUARDIAN can have more than one
///         holder. GUARDIAN signs the PAUSER_ROLE grants, so it is one address.
struct RoleHolders {
    address guardian;
    address[] pauser;
    address[] unpauser;
    address[] blacklister;
    address[] whitelister;
    address[] messageOperator;
    address[] nilifier;
}

/// @notice One LayerZero rate-limit id (a peer EID, or the lockbox aggregate id), in wei and seconds.
struct LaneLimit {
    uint256 id;
    uint96 outboundLimit;
    uint96 inboundLimit;
    uint32 outboundWindow;
    uint32 inboundWindow;
}

/// @notice Everything the scripts need for one chain. An empty string in config.json reads as zero,
///         and the phase that needs the value refuses to build.
struct ChainInputs {
    string name;
    uint256 chainId;
    uint32 eid;
    /// @dev Name of the environment variable that holds the RPC URL.
    string rpcVar;
    address safe;
    /// @dev Ethereum lockbox or Optimism OFT. Zero on Arbitrum, Base and Scroll.
    address oapp;
    /// @dev EthfiL2Token proxy on Arbitrum, Base and Scroll.
    address token;
    /// @dev The live, non-upgradeable mint-burn adapter on Arbitrum, Base and Scroll.
    address oldAdapter;
    /// @dev The replacement mint-burn adapter on Arbitrum and Base, from DeployControls.
    address newAdapter;
    /// @dev New implementation for the lockbox, the OFT or the L2 token, from DeployControls.
    address implementation;
    address escrow;
    /// @dev 0 = not set or Open, 1 = Blacklist, 2 = Whitelist.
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

/// @notice Reads and checks script/oft-controls/config.json.
abstract contract ControlsConfig is Script {
    using SafeCast for uint256;

    uint32 internal constant ETHEREUM_EID = 30101;
    uint32 internal constant ARBITRUM_EID = 30110;
    uint32 internal constant OPTIMISM_EID = 30111;
    uint32 internal constant BASE_EID = 30184;
    uint32 internal constant SCROLL_EID = 30214;
    uint256 internal constant AGGREGATE_INBOUND_ID = 1 << 32;

    string internal constant DEFAULT_CONFIG = "script/oft-controls/config.json";

    /// @notice Public so fork tests start from the committed config.
    function loadChain(
        string memory json,
        string memory name
    ) public view returns (ChainInputs memory) {
        return _loadChainWithLimits(json, name);
    }

    /// @notice A source chain must not send more than the destination accepts in one window: a message
    ///         above the inbound limit would wait until the destination Safe raises it. Scroll has no
    ///         controls, so checkScrollSupply covers its lanes.
    function checkLanePairs(
        string memory json
    ) public view {
        string[4] memory names = ["ethereum", "optimism", "arbitrum", "base"];
        ChainInputs[4] memory chains;
        for (uint256 i = 0; i < names.length; i++) {
            chains[i] = _loadChainWithLimits(json, names[i]);
        }
        for (uint256 s = 0; s < names.length; s++) {
            for (uint256 d = 0; d < names.length; d++) {
                if (s == d) continue;
                require(
                    _limitOf(chains[s], chains[d].eid).outboundLimit
                        <= _limitOf(chains[d], chains[s].eid).inboundLimit,
                    string.concat(
                        "outbound limit ",
                        names[s],
                        " -> ",
                        names[d],
                        " is above the inbound limit on ",
                        names[d]
                    )
                );
            }
        }
    }

    /// @notice Scroll has no outbound limit, so the largest message it can send is its whole supply.
    function checkScrollSupply(
        string memory json,
        uint256 supply
    ) public view {
        string[2] memory names = ["ethereum", "optimism"];
        for (uint256 i = 0; i < names.length; i++) {
            require(
                supply <= _limitOf(_loadChainWithLimits(json, names[i]), SCROLL_EID).inboundLimit,
                string.concat("inbound limit from Scroll is below its supply on ", names[i])
            );
        }
    }

    function _loadChainWithLimits(
        string memory json,
        string memory name
    ) internal view returns (ChainInputs memory c) {
        c = _loadChain(json, name);
        c.rateLimits = _rateLimits(json, string.concat(".chains.", name, ".rateLimits"));
    }

    /// @dev Leaves `rateLimits` empty, so scripts that do not use them run before they are decided.
    function _loadChain(
        string memory json,
        string memory name
    ) internal view returns (ChainInputs memory c) {
        string memory p = string.concat(".chains.", name);
        c.name = name;
        c.chainId = vm.parseJsonUint(json, string.concat(p, ".chainId"));
        c.eid = vm.parseJsonUint(json, string.concat(p, ".eid")).toUint32();
        c.rpcVar = _string(json, string.concat(p, ".rpcVar"));
        c.safe = _address(json, string.concat(p, ".safe"));
        c.oapp = _address(json, string.concat(p, ".oapp"));
        c.token = _address(json, string.concat(p, ".token"));
        c.oldAdapter = _address(json, string.concat(p, ".oldAdapter"));
        c.implementation = _address(json, string.concat(p, ".implementation"));
        c.escrow = _address(json, string.concat(p, ".escrow"));
        c.allowlistMode = _mode(_string(json, string.concat(p, ".allowlistMode")));
        c.roles = _roles(json, string.concat(p, ".roles"));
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

    function _limitOf(
        ChainInputs memory c,
        uint256 id
    ) internal pure returns (LaneLimit memory) {
        for (uint256 i = 0; i < c.rateLimits.length; i++) {
            if (c.rateLimits[i].id == id) return c.rateLimits[i];
        }
        revert(
            string.concat("config.json has no rate limit on ", c.name, " for id ", vm.toString(id))
        );
    }

    function _mode(
        string memory mode
    ) private pure returns (uint8) {
        bytes32 h = keccak256(bytes(mode));
        if (h == keccak256("") || h == keccak256("Open")) return 0;
        if (h == keccak256("Blacklist")) return 1;
        if (h == keccak256("Whitelist")) return 2;
        revert("allowlistMode must be Open, Blacklist or Whitelist");
    }

    function _roles(
        string memory json,
        string memory p
    ) private view returns (RoleHolders memory r) {
        r.guardian = _address(json, string.concat(p, ".guardian"));
        r.pauser = _addresses(json, string.concat(p, ".pauser"));
        r.unpauser = _addresses(json, string.concat(p, ".unpauser"));
        r.blacklister = _addresses(json, string.concat(p, ".blacklister"));
        r.whitelister = _addresses(json, string.concat(p, ".whitelister"));
        r.messageOperator = _addresses(json, string.concat(p, ".messageOperator"));
        r.nilifier = _addresses(json, string.concat(p, ".nilifier"));
    }

    /// @dev Every field of every entry is required. A value that does not fit its type reverts.
    function _rateLimits(
        string memory json,
        string memory p
    ) private view returns (LaneLimit[] memory out) {
        out = new LaneLimit[](_count(json, p));
        for (uint256 i = 0; i < out.length; i++) {
            string memory e = string.concat(p, "[", vm.toString(i), "]");
            out[i] = LaneLimit({
                id: _limitField(json, e, ".id"),
                outboundLimit: _limitField(json, e, ".outboundLimit").toUint96(),
                inboundLimit: _limitField(json, e, ".inboundLimit").toUint96(),
                outboundWindow: _limitField(json, e, ".outboundWindow").toUint32(),
                inboundWindow: _limitField(json, e, ".inboundWindow").toUint32()
            });
        }
    }

    function _limitField(
        string memory json,
        string memory entry,
        string memory field
    ) private view returns (uint256) {
        string memory value = _string(json, string.concat(entry, field));
        require(
            bytes(value).length != 0, string.concat("config.json: empty rate limit ", entry, field)
        );
        return vm.parseUint(value);
    }

    function _eids(
        string memory json,
        string memory p
    ) private view returns (uint32[] memory out) {
        if (!vm.keyExistsJson(json, p)) return out;
        uint256[] memory raw = vm.parseJsonUintArray(json, p);
        out = new uint32[](raw.length);
        for (uint256 i = 0; i < raw.length; i++) {
            out[i] = raw[i].toUint32();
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

    function _addresses(
        string memory json,
        string memory key
    ) private view returns (address[] memory out) {
        if (vm.keyExistsJson(json, key)) return vm.parseJsonAddressArray(json, key);
    }
}
