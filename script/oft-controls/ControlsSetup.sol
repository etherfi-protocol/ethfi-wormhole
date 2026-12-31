// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {console} from "forge-std/console.sol";
import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {
    RateLimiterUtils
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/libs/RateLimiterUtils.sol";
import {BatchBase} from "script/oft-controls/BatchBase.sol";
import {ChainInputs, LaneLimit, RoleHolders} from "script/oft-controls/ControlsConfig.sol";

/// @notice Calls that turn on the OFT controls of one contract: proxy upgrade, roles, escrow, rate
///         limits and allowlist mode. Each call is emitted only when it changes live state.
abstract contract ControlsSetup is BatchBase {
    uint256 internal constant AGGREGATE_INBOUND_ID = 1 << 32;
    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function _upgradeProxy(
        address proxy,
        address impl,
        bytes memory init
    ) internal {
        if (impl == address(0)) {
            console.log("SKIP upgrade of %s: implementation not set", proxy);
            return;
        }
        require(impl.code.length != 0, "no code at implementation: run DeployControls first");
        if (address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) == impl) return;
        _push(
            proxy,
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", impl, init),
            "upgradeToAndCall"
        );
    }

    /// @dev The reinitializer that makes GUARDIAN_ROLE the admin of PAUSER_ROLE, unless it already is.
    function _guardianInit(
        address app,
        string memory signature
    ) internal view returns (bytes memory) {
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("getRoleAdmin(bytes32)", PAUSER_ROLE));
        if (ok && ret.length == 32 && abi.decode(ret, (bytes32)) == GUARDIAN_ROLE) return "";
        return abi.encodeWithSignature(signature);
    }

    /// @dev PAUSER_ROLE grants go to the guardian bundle: GUARDIAN_ROLE administers PAUSER_ROLE.
    function _grantRoles(
        address app,
        RoleHolders memory r,
        bool oapp
    ) internal {
        _grant(app, "GUARDIAN_ROLE", r.guardian, false);
        _grant(app, "UNPAUSER_ROLE", r.unpauser, false);
        if (oapp) {
            _grant(app, "BLACKLISTER_ROLE", r.blacklister, false);
            _grant(app, "WHITELISTER_ROLE", r.whitelister, false);
            _grant(app, "MESSAGE_OPERATOR_ROLE", r.messageOperator, false);
            _grant(app, "NILIFIER_ROLE", r.nilifier, false);
        }
        _grant(app, "PAUSER_ROLE", r.pauser, true);
    }

    function _grant(
        address app,
        string memory role,
        address holder,
        bool asGuardian
    ) internal {
        if (holder == address(0)) {
            console.log("SKIP %s on %s: holder not set", role, app);
            return;
        }
        bytes32 id = keccak256(bytes(role));
        if (_hasRole(app, id, holder)) return;
        calls.push(
            Call(
                app,
                abi.encodeWithSignature("grantRole(bytes32,address)", id, holder),
                string.concat("grant ", role, asGuardian ? " (guardian bundle)" : ""),
                asGuardian
            )
        );
    }

    function _escrow(
        address app,
        address escrow
    ) internal {
        if (escrow == address(0)) {
            console.log("SKIP setCreditRedirectConfig on %s: escrow not set", app);
            return;
        }
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("creditRedirectConfig()"));
        if (ok && ret.length == 64) {
            (address allowlist, address current) = abi.decode(ret, (address, address));
            if (allowlist == app && current == escrow) return;
        }
        _push(
            app,
            abi.encodeWithSignature("setCreditRedirectConfig((address,address))", app, escrow),
            "setCreditRedirectConfig"
        );
    }

    /// @dev Reverts unless every id the app will use has a config entry. LayerZero 4.0.27 closes an
    ///      id with no config, so a missing entry would stop that lane at the upgrade.
    function _requireLimits(
        ChainInputs memory c,
        address app,
        uint32[] memory eids
    ) internal pure {
        for (uint256 i = 0; i < eids.length; i++) {
            _configLimit(c, eids[i]);
        }
        if (app == c.oapp && c.eid == ETHEREUM_EID) _configLimit(c, AGGREGATE_INBOUND_ID);
    }

    function _rateLimits(
        address app,
        LaneLimit[] memory limits
    ) internal {
        for (uint256 i = 0; i < limits.length; i++) {
            IRateLimiter.RateLimitConfig memory target = _config(limits[i]);
            if (_matches(app, limits[i].id, target)) continue;
            _pushLimits(app, limits[i].id, target, _note("setRateLimitConfigs", limits[i].id));
        }
    }

    function _pushLimits(
        address app,
        uint256 id,
        IRateLimiter.RateLimitConfig memory config,
        string memory note
    ) internal {
        IRateLimiter.SetRateLimitConfigParam[] memory params =
            new IRateLimiter.SetRateLimitConfigParam[](1);
        params[0] = IRateLimiter.SetRateLimitConfigParam(id, config);
        _push(app, abi.encodeCall(IRateLimiter.setRateLimitConfigs, (params)), note);
    }

    /// @dev A zero window turns that direction off (no limit).
    function _config(
        LaneLimit memory l
    ) internal pure returns (IRateLimiter.RateLimitConfig memory) {
        return IRateLimiter.RateLimitConfig({
            active: true,
            outboundEnabled: l.outboundWindow != 0,
            inboundEnabled: l.inboundWindow != 0,
            netAccountingEnabled: false,
            addressExemptionEnabled: false,
            outboundLimit: l.outboundLimit,
            inboundLimit: l.inboundLimit,
            outboundWindow: l.outboundWindow,
            inboundWindow: l.inboundWindow
        });
    }

    /// @dev Reads before the upgrade fail and return false, so the call is emitted.
    function _matches(
        address app,
        uint256 id,
        IRateLimiter.RateLimitConfig memory target
    ) internal view returns (bool) {
        (bool ok, bytes memory ret) = app.staticcall(abi.encodeCall(IRateLimiter.rateLimits, (id)));
        if (!ok || ret.length != 256) return false;
        IRateLimiter.RateLimit memory live = abi.decode(ret, (IRateLimiter.RateLimit));
        uint24 bitmap = RateLimiterUtils.encodeConfigBitmap(
            target.active,
            target.outboundEnabled,
            target.inboundEnabled,
            target.netAccountingEnabled,
            target.addressExemptionEnabled
        );
        return live.configBitmap == bitmap && live.outboundLimit == target.outboundLimit
            && live.inboundLimit == target.inboundLimit
            && live.outboundWindow == target.outboundWindow
            && live.inboundWindow == target.inboundWindow;
    }

    function _configLimit(
        ChainInputs memory c,
        uint256 id
    ) internal pure returns (LaneLimit memory) {
        for (uint256 i = 0; i < c.rateLimits.length; i++) {
            if (c.rateLimits[i].id == id) return c.rateLimits[i];
        }
        revert(string.concat("config.json has no rate limit for id ", vm.toString(id)));
    }

    function _allowlistMode(
        address app,
        uint8 mode
    ) internal {
        if (mode == 0) {
            console.log("SKIP setAllowlistMode on %s: not set", app);
            return;
        }
        require(mode <= 2, "allowlistMode must be 1 (Blacklist) or 2 (Whitelist)");
        if (_readUint(app, abi.encodeWithSignature("allowlistMode()")) == mode) return;
        _push(app, abi.encodeWithSignature("setAllowlistMode(uint8)", mode), "setAllowlistMode");
    }
}
