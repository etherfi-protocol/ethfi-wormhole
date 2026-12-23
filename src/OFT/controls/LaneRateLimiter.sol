// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Time-based by design: the timed pause and the rate-limit windows run on block.timestamp.
// forge-lint: disable-start(block-timestamp)
// The ERC-7201 storage getters use assembly, which the linter reads as an external call.
// forge-lint: disable-start(reentrancy-events)
/// @title LaneRateLimiter
/// @notice Per-lane inbound and outbound rate limits with guardian floors, plus an optional
///         aggregate inbound limit.
/// @dev Same linear-decay math as the weETH PairwiseRateLimiter, with these differences:
/// - All state lives in one ERC-7201 namespace, because the ETHFI contracts are already deployed
///   behind UUPS proxies and have no free sequential slots to give.
/// - A lane with `window == 0` has no limit. Every lane starts that way, so an upgrade does not
///   stop bridging before the owner sets limits. A lane with a window and `limit == 0` is closed.
/// - Setters take one lane at a time to keep the contracts under the 24,576 byte code size limit. A
///   Safe batch sets several lanes in one transaction.
abstract contract LaneRateLimiter {
    struct RateLimit {
        uint256 amountInFlight;
        uint256 lastUpdated;
        uint256 limit;
        uint256 window;
        /// @dev Lowest limit the guardian can set. Zero means the guardian cannot lower this limit.
        uint256 floor;
    }

    /// @custom:storage-location erc7201:etherfi.storage.OFTControls.RateLimits
    struct RateLimitStorage {
        mapping(uint32 eid => mapping(bool inbound => RateLimit limit)) lanes;
        RateLimit aggregateInbound;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.OFTControls.RateLimits")) - 1)) &
    // ~bytes32(uint256(0xff))
    bytes32 private constant RATE_LIMIT_STORAGE_LOCATION =
        0x050146f76a65e640358d681290bebb001f0fa140a4f9bd93460672f0f8858200;

    event RateLimitSet(uint32 indexed eid, bool indexed inbound, uint256 limit, uint256 window);
    event RateLimitFloorSet(uint32 indexed eid, bool indexed inbound, uint256 floor);
    event AggregateInboundRateLimitSet(uint256 limit, uint256 window);

    error OutboundRateLimitExceeded();
    error InboundRateLimitExceeded();
    error AggregateInboundRateLimitExceeded();
    error InvalidRateLimit();

    function rateLimit(
        uint32 eid,
        bool inbound
    ) external view returns (RateLimit memory) {
        return _getRateLimitStorage().lanes[eid][inbound];
    }

    /// @return amountInFlight The decayed amount in the current window.
    /// @return available What can move now; `type(uint256).max` when the lane has no limit.
    function availableRateLimit(
        uint32 eid,
        bool inbound
    ) external view returns (uint256 amountInFlight, uint256 available) {
        return _available(_getRateLimitStorage().lanes[eid][inbound]);
    }

    /// @dev `window == 0` with `limit == 0` removes the lane's limit. The floor is kept.
    function _setRateLimit(
        uint32 eid,
        bool inbound,
        uint256 limit,
        uint256 window
    ) internal {
        if (window == 0 && limit != 0) revert InvalidRateLimit();
        _write(_getRateLimitStorage().lanes[eid][inbound], limit, window);
        emit RateLimitSet(eid, inbound, limit, window);
    }

    /// @dev A nonzero floor needs a limited lane and must not exceed the current limit.
    function _setRateLimitFloor(
        uint32 eid,
        bool inbound,
        uint256 floor
    ) internal {
        RateLimit storage rl = _getRateLimitStorage().lanes[eid][inbound];
        if (floor != 0 && (rl.window == 0 || floor > rl.limit)) revert InvalidRateLimit();
        rl.floor = floor;
        emit RateLimitFloorSet(eid, inbound, floor);
    }

    /// @dev Lowers a lane's limit without touching its window. The new limit must be below the
    ///      current one and at or above a nonzero floor, so the lane is never closed this way.
    function _lowerRateLimit(
        uint32 eid,
        bool inbound,
        uint256 newLimit
    ) internal {
        RateLimit storage rl = _getRateLimitStorage().lanes[eid][inbound];
        if (rl.window == 0 || rl.floor == 0 || newLimit < rl.floor || newLimit >= rl.limit) {
            revert InvalidRateLimit();
        }
        _write(rl, newLimit, rl.window);
        emit RateLimitSet(eid, inbound, newLimit, rl.window);
    }

    function _setAggregateInboundRateLimit(
        uint256 limit,
        uint256 window
    ) internal {
        if (window == 0 && limit != 0) revert InvalidRateLimit();
        _write(_getRateLimitStorage().aggregateInbound, limit, window);
        emit AggregateInboundRateLimitSet(limit, window);
    }

    function _aggregateInboundRateLimit() internal view returns (RateLimit storage) {
        return _getRateLimitStorage().aggregateInbound;
    }

    function _checkAndUpdateOutboundRateLimit(
        uint32 dstEid,
        uint256 amount
    ) internal {
        if (!_consume(_getRateLimitStorage().lanes[dstEid][false], amount)) {
            revert OutboundRateLimitExceeded();
        }
    }

    function _checkAndUpdateInboundRateLimit(
        uint32 srcEid,
        uint256 amount
    ) internal {
        if (!_consume(_getRateLimitStorage().lanes[srcEid][true], amount)) {
            revert InboundRateLimitExceeded();
        }
    }

    function _checkAndUpdateAggregateInboundRateLimit(
        uint256 amount
    ) internal {
        if (!_consume(_getRateLimitStorage().aggregateInbound, amount)) {
            revert AggregateInboundRateLimitExceeded();
        }
    }

    function _available(
        RateLimit storage rl
    ) internal view returns (uint256 inFlight, uint256 available) {
        if (rl.window == 0) return (0, type(uint256).max);
        uint256 elapsed = block.timestamp - rl.lastUpdated;
        if (elapsed >= rl.window) return (0, rl.limit);
        uint256 decay = (rl.limit * elapsed) / rl.window;
        inFlight = rl.amountInFlight <= decay ? 0 : rl.amountInFlight - decay;
        available = rl.limit <= inFlight ? 0 : rl.limit - inFlight;
    }

    /// @dev Checkpoints the old decay before writing, so a new limit does not apply backwards in
    ///      time.
    function _write(
        RateLimit storage rl,
        uint256 limit,
        uint256 window
    ) private {
        _consume(rl, 0);
        rl.limit = limit;
        rl.window = window;
    }

    /// @dev Takes `amount` from the limit if it fits and returns false, changing nothing, if it
    ///      does not.
    function _consume(
        RateLimit storage rl,
        uint256 amount
    ) private returns (bool) {
        if (rl.window == 0) return true;
        (uint256 inFlight, uint256 available) = _available(rl);
        if (amount > available) return false;
        rl.amountInFlight = inFlight + amount;
        rl.lastUpdated = block.timestamp;
        return true;
    }

    function _getRateLimitStorage() private pure returns (RateLimitStorage storage $) {
        assembly ("memory-safe") {
            $.slot := RATE_LIMIT_STORAGE_LOCATION
        }
    }
}
// forge-lint: disable-end(reentrancy-events)
// forge-lint: disable-end(block-timestamp)
