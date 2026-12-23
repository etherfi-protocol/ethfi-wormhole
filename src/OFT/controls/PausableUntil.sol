// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Time-based by design: the timed pause and the rate-limit windows run on block.timestamp.
// forge-lint: disable-start(block-timestamp)
// The ERC-7201 storage getters use assembly, which the linter reads as an external call.
// forge-lint: disable-start(reentrancy-events)
/// @title PausableUntil
/// @notice A pause that ends on its own after `pauseUntilDuration`. Same behavior as the weETH OFT
///         controls: the duration is bounded to 8 hours to 3 days, and each pauser waits one day
///         after its pause ends before it can pause again, so a guardian key can stop the bridge
///         but cannot keep it stopped.
abstract contract PausableUntil {
    /// @custom:storage-location erc7201:etherfi.storage.PausableUntil
    struct PausableUntilStorage {
        uint256 pausedUntil;
        uint256 pauseUntilDuration;
        mapping(address pauser => uint256 timestamp) lastPauseTimestamp;
    }

    // keccak256(abi.encode(uint256(keccak256("etherfi.storage.PausableUntil")) - 1)) &
    // ~bytes32(uint256(0xff))
    bytes32 private constant PAUSABLE_UNTIL_STORAGE_LOCATION =
        0x297e298dc05105929d8ca10b807082979fcd5337ac991fc8f17dce28e407b000;

    uint256 public constant MIN_PAUSE_DURATION = 8 hours;
    uint256 public constant MAX_PAUSE_DURATION = 3 days;
    uint256 public constant PAUSER_UNTIL_COOLDOWN = 1 days;

    event PauseUntilDurationSet(uint256 pauseUntilDuration);
    event PausedUntil(uint256 pausedUntil);
    event UnpausedUntil();

    error ContractPausedUntil(uint256 pausedUntil);
    error ContractNotPausedUntil();
    error PauserCooldownStillActive();
    error InvalidPauseUntilDuration();

    modifier whenNotPausedUntil() {
        _requireNotPausedUntil();
        _;
    }

    function pausedUntil() external view returns (uint256) {
        return _getPausableUntilStorage().pausedUntil;
    }

    function pauseUntilDuration() external view returns (uint256) {
        return _getPausableUntilStorage().pauseUntilDuration;
    }

    function lastPauseTimestamp(
        address pauser
    ) external view returns (uint256) {
        return _getPausableUntilStorage().lastPauseTimestamp[pauser];
    }

    function _getPausableUntilStorage() internal pure returns (PausableUntilStorage storage $) {
        assembly ("memory-safe") {
            $.slot := PAUSABLE_UNTIL_STORAGE_LOCATION
        }
    }

    function _requireNotPausedUntil() internal view {
        uint256 until = _getPausableUntilStorage().pausedUntil;
        if (until >= block.timestamp) revert ContractPausedUntil(until);
    }

    function _pauseUntil() internal {
        _requireNotPausedUntil();
        PausableUntilStorage storage $ = _getPausableUntilStorage();
        uint256 duration = $.pauseUntilDuration;
        if ($.lastPauseTimestamp[msg.sender] + duration + PAUSER_UNTIL_COOLDOWN > block.timestamp) {
            revert PauserCooldownStillActive();
        }
        $.pausedUntil = block.timestamp + duration;
        $.lastPauseTimestamp[msg.sender] = block.timestamp;
        emit PausedUntil($.pausedUntil);
    }

    function _unpauseUntil() internal {
        PausableUntilStorage storage $ = _getPausableUntilStorage();
        if ($.pausedUntil < block.timestamp) revert ContractNotPausedUntil();
        $.pausedUntil = 0;
        emit UnpausedUntil();
    }

    function _setPauseUntilDuration(
        uint256 duration
    ) internal {
        if (duration < MIN_PAUSE_DURATION || duration > MAX_PAUSE_DURATION) {
            revert InvalidPauseUntilDuration();
        }
        _getPausableUntilStorage().pauseUntilDuration = duration;
        emit PauseUntilDurationSet(duration);
    }
}
// forge-lint: disable-end(reentrancy-events)
// forge-lint: disable-end(block-timestamp)
