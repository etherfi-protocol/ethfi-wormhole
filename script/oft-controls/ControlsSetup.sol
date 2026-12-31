// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {
    IRateLimiter
} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {
    RateLimiterUtils
} from "@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/libs/RateLimiterUtils.sol";
import {console} from "forge-std/console.sol";
import {BatchBase} from "script/oft-controls/BatchBase.sol";
import {ControlsBuild} from "script/oft-controls/ControlsBuild.sol";
import {ChainInputs, LaneLimit, RoleHolders} from "script/oft-controls/ControlsConfig.sol";

/// @notice Calls that turn on the OFT controls of one contract: proxy upgrade, roles, escrow, rate
///         limits and allowlist mode. Each call is emitted only when it changes live state.
abstract contract ControlsSetup is BatchBase, ControlsBuild {
    uint32 internal constant MAX_WINDOW = 30 days;
    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    // ---------------------------------------------------------------------------------------------
    // config checks
    // ---------------------------------------------------------------------------------------------

    /// @dev Role holders, escrow and allowlist mode of one chain.
    function _requireConfig(
        ChainInputs memory c
    ) internal view {
        RoleHolders memory r = c.roles;
        require(r.guardian != address(0), "config: guardian not set");
        _requireHolders("pauser", r.pauser);
        _requireHolders("unpauser", r.unpauser);
        _requireHolders("blacklister", r.blacklister);
        _requireHolders("whitelister", r.whitelister);
        _requireHolders("messageOperator", r.messageOperator);
        _requireHolders("nilifier", r.nilifier);
        for (uint256 i = 0; i < r.messageOperator.length; i++) {
            require(_isContract(r.messageOperator[i]), "config: messageOperator must be a contract");
        }
        // A guardian can grant PAUSER_ROLE back to itself, so it could not be removed as a pauser.
        // The chain Safe may hold both: it is already the admin of every other role.
        if (r.guardian != c.safe) {
            require(!_contains(r.pauser, r.guardian), "config: guardian is also a pauser");
            require(!_contains(r.nilifier, r.guardian), "config: guardian is also a nilifier");
        }
        require(c.escrow != address(0), "config: escrow not set");
        require(_isContract(c.escrow), "config: escrow has no code on this chain");
        require(
            c.escrow != c.oapp && c.escrow != c.oldAdapter && c.escrow != c.newAdapter
                && c.escrow != c.token,
            "config: escrow is an ETHFI contract"
        );
        require(c.allowlistMode != 0, "config: allowlistMode not set");
        // config.json has no whitelist, so Whitelist mode would stop every send.
        require(c.allowlistMode == 1, "config: Whitelist mode needs a whitelist, use Blacklist");
    }

    function _requireHolders(
        string memory role,
        address[] memory holders
    ) private pure {
        require(holders.length != 0, string.concat("config: no holder for ", role));
        require(
            !_contains(holders, address(0)), string.concat("config: zero address holder for ", role)
        );
    }

    function _contains(
        address[] memory list,
        address who
    ) private pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == who) return true;
        }
        return false;
    }

    /// @dev The config must name exactly the lanes in `eids`, plus the aggregate id on Ethereum. A
    ///      live lane without an entry would close at the upgrade: LayerZero 4.0.27 treats an id with
    ///      no config as closed.
    function _requireLimits(
        ChainInputs memory c,
        uint32[] memory eids
    ) internal pure {
        uint96 largestInbound;
        for (uint256 i = 0; i < eids.length; i++) {
            LaneLimit memory l = _limitOf(c, eids[i]);
            _requireWindow(l.outboundWindow, eids[i]);
            _requireWindow(l.inboundWindow, eids[i]);
            if (l.inboundLimit > largestInbound) largestInbound = l.inboundLimit;
        }
        uint256 expected = eids.length;
        if (c.eid == ETHEREUM_EID) {
            LaneLimit memory total = _limitOf(c, AGGREGATE_INBOUND_ID);
            _requireWindow(total.inboundWindow, AGGREGATE_INBOUND_ID);
            require(
                total.outboundLimit == 0 && total.outboundWindow == 0,
                "aggregate id has no outbound direction: set both outbound fields to 0"
            );
            require(
                total.inboundLimit >= largestInbound,
                "aggregate inbound limit is below a lane inbound limit"
            );
            expected++;
        }
        require(
            c.rateLimits.length == expected, "config.json repeats an id or names an unknown lane"
        );
    }

    function _requireWindow(
        uint32 window,
        uint256 id
    ) private pure {
        require(
            window != 0 && window <= MAX_WINDOW,
            _note("rate limit window must be 1 second to 30 days for id", id)
        );
    }

    // ---------------------------------------------------------------------------------------------
    // calls
    // ---------------------------------------------------------------------------------------------

    function _upgradeProxy(
        ChainInputs memory c,
        address proxy,
        bytes memory init
    ) internal {
        require(c.implementation != address(0), "config: implementation not set");
        _requireLocalBuild(c.implementation, _implementationCode(c), "implementation");
        if (address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT)))) == c.implementation) {
            return;
        }
        _push(
            c.safe,
            proxy,
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", c.implementation, init),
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

    /// @dev Roles, escrow, rate limits and allowlist mode of a contract that inherits OFTControls. The
    ///      escrow comes before the mode because the contract refuses the mode without it.
    function _configureControls(
        ChainInputs memory c,
        address app
    ) internal {
        _grantTokenRoles(c, app);
        _grantAll(c.safe, app, "BLACKLISTER_ROLE", c.roles.blacklister);
        _grantAll(c.safe, app, "WHITELISTER_ROLE", c.roles.whitelister);
        _grantAll(c.safe, app, "MESSAGE_OPERATOR_ROLE", c.roles.messageOperator);
        _grantAll(c.safe, app, "NILIFIER_ROLE", c.roles.nilifier);
        _escrow(c, app);
        _rateLimits(c, app);
        _allowlistMode(c, app);
    }

    /// @dev The roles EthfiL2Token has too. PAUSER_ROLE grants are signed by the guardian, because
    ///      GUARDIAN_ROLE administers PAUSER_ROLE. When the guardian is the Safe they stay in the Safe
    ///      batch, after the GUARDIAN_ROLE grant.
    function _grantTokenRoles(
        ChainInputs memory c,
        address app
    ) internal {
        address[] memory guardian = new address[](1);
        guardian[0] = c.roles.guardian;
        _grantAll(c.safe, app, "GUARDIAN_ROLE", guardian);
        _grantAll(c.safe, app, "UNPAUSER_ROLE", c.roles.unpauser);
        _grantAll(c.roles.guardian, app, "PAUSER_ROLE", c.roles.pauser);
    }

    function _grantAll(
        address from,
        address app,
        string memory role,
        address[] memory holders
    ) private {
        bytes32 id = keccak256(bytes(role));
        for (uint256 i = 0; i < holders.length; i++) {
            if (_hasRole(app, id, holders[i])) continue;
            _push(
                from,
                app,
                abi.encodeWithSignature("grantRole(bytes32,address)", id, holders[i]),
                string.concat("grant ", role, " to ", vm.toString(holders[i]))
            );
        }
    }

    function _escrow(
        ChainInputs memory c,
        address app
    ) private {
        (bool ok, bytes memory ret) =
            app.staticcall(abi.encodeWithSignature("creditRedirectConfig()"));
        if (ok && ret.length == 64) {
            (address allowlist, address current) = abi.decode(ret, (address, address));
            if (allowlist == app && current == c.escrow) return;
        }
        _push(
            c.safe,
            app,
            abi.encodeWithSignature("setCreditRedirectConfig((address,address))", app, c.escrow),
            "setCreditRedirectConfig"
        );
    }

    function _rateLimits(
        ChainInputs memory c,
        address app
    ) private {
        for (uint256 i = 0; i < c.rateLimits.length; i++) {
            uint256 id = c.rateLimits[i].id;
            IRateLimiter.SetRateLimitConfigParam[] memory params =
                new IRateLimiter.SetRateLimitConfigParam[](1);
            params[0] = IRateLimiter.SetRateLimitConfigParam(id, _limitConfig(c.rateLimits[i]));
            if (_matches(app, id, params[0].config)) continue;
            _push(
                c.safe,
                app,
                abi.encodeCall(IRateLimiter.setRateLimitConfigs, (params)),
                _note("setRateLimitConfigs", id)
            );
        }
    }

    /// @dev The outbound direction is off only for the aggregate id, which counts credits.
    function _limitConfig(
        LaneLimit memory l
    ) private pure returns (IRateLimiter.RateLimitConfig memory) {
        return IRateLimiter.RateLimitConfig({
            active: true,
            outboundEnabled: l.id != AGGREGATE_INBOUND_ID,
            inboundEnabled: true,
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
    ) private view returns (bool) {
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

    function _allowlistMode(
        ChainInputs memory c,
        address app
    ) private {
        if (_readUint(app, abi.encodeWithSignature("allowlistMode()")) == c.allowlistMode) return;
        _push(
            c.safe,
            app,
            abi.encodeWithSignature("setAllowlistMode(uint8)", c.allowlistMode),
            "setAllowlistMode"
        );
    }
}
