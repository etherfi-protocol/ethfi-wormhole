// SPDX-License-Identifier: Apache 2
pragma solidity >=0.8.22 <0.9.0;

import {Ownable2StepUpgradeable} from
    "openzeppelin-contracts-upgradeable/contracts/access/Ownable2StepUpgradeable.sol";
import {AccessControlEnumerableUpgradeable} from
    "openzeppelin-contracts-upgradeable/contracts/access/extensions/AccessControlEnumerableUpgradeable.sol";
import {ERC20Upgradeable} from
    "openzeppelin-contracts-upgradeable/contracts/token/ERC20/ERC20Upgradeable.sol";
import {ERC20BurnableUpgradeable} from
    "openzeppelin-contracts-upgradeable/contracts/token/ERC20/extensions/ERC20BurnableUpgradeable.sol";
import {ERC20VotesUpgradeable} from 
    "openzeppelin-contracts-upgradeable/contracts/token/ERC20/extensions/ERC20VotesUpgradeable.sol";
import {UUPSUpgradeable} from
    "openzeppelin-contracts-upgradeable/contracts/proxy/utils/UUPSUpgradeable.sol";
import {PausableUpgradeable} from
    "openzeppelin-contracts-upgradeable/contracts/utils/PausableUpgradeable.sol";
import {IMintableBurnable} from "@layerzerolabs/oft-evm/contracts/interfaces/IMintableBurnable.sol";
import {OFTAllowlist} from "src/OFT/controls/OFTAllowlist.sol";

/// @title EthfiL2Token
/// @notice A UUPS upgradeable token with access controlled minting and burning.
/// @dev Implements IMintableBurnable for LayerZero OFT cross-chain compatibility. The allowlist,
/// escrow and timed pause live here, not in the mint-burn adapter, so they survive an adapter
/// redeploy.
contract EthfiL2Token is
    IMintableBurnable,
    UUPSUpgradeable,
    ERC20Upgradeable,
    ERC20BurnableUpgradeable,
    ERC20VotesUpgradeable,
    Ownable2StepUpgradeable,
    AccessControlEnumerableUpgradeable,
    PausableUpgradeable,
    OFTAllowlist
{
    // =============== Errors & Events ========================================================

    /// @notice Error when the caller is not the minter.
    /// @param caller The caller of the function.
    error CallerNotMinter(address caller);

    /// @notice Error when the minter is the zero address.
    error InvalidMinterZeroAddress();

    /// @notice The minter has been changed.
    /// @param previousMinter The previous minter address.
    /// @param newMinter The new minter address.
    event NewMinter(address previousMinter, address newMinter);

    /// @notice Tokens were moved out of a blacklisted address by the owner.
    event FundsRecovered(address indexed from, address indexed to, uint256 amount);

    /// @notice `from` is not blacklisted, or the allowlist is not in Blacklist mode.
    error CannotRecoverFrom(address from);

    // =============== Public Functions =======================================================

    /// @dev Increases the allowance granted to `_spender` by the caller.
    function increaseAllowance(address _spender, uint256 _increaseAmount) external returns (bool) {
        address owner = msg.sender;
        uint256 currentAllowance = allowance(owner, _spender);
        _approve(owner, _spender,currentAllowance + _increaseAmount);
        return true;
    }

    /// @dev decreases the allowance granted to `_spender` by the caller.
    function decreaseAllowance(address _spender, uint256 _decreaseAmount) external returns (bool) {
        address owner = msg.sender;
        uint256 currentAllowance = allowance(owner, _spender);
        require(currentAllowance >= _decreaseAmount, "ERC20: decreased allowance below zero");
        unchecked {
            _approve(owner, _spender, currentAllowance - _decreaseAmount);
        }
        return true;
    }

    // =============== Storage ==============================================================

    struct MinterStorage {
        address _minter;
    }

    bytes32 private constant MINTER_SLOT = bytes32(uint256(keccak256("ethfi.minter")) - 1);

    // =============== Storage Getters/Setters ==============================================

    function _getMinterStorage() internal pure returns (MinterStorage storage $) {
        uint256 slot = uint256(MINTER_SLOT);
        assembly ("memory-safe") {
            $.slot := slot
        }
    }

    /// @notice A function to set the new minter for the tokens.
    /// @param newMinter The address to add as both a minter and burner.
    function setMinter(address newMinter) external onlyOwner {
        if (newMinter == address(0)) {
            revert InvalidMinterZeroAddress();
        }
        address previousMinter = _getMinterStorage()._minter;
        _getMinterStorage()._minter = newMinter;
        // forge-lint: disable-next-line(reentrancy-events) storage getters use assembly, no external call
        emit NewMinter(previousMinter, newMinter);
    }

    /// @dev Returns the address of the current minter.
    function minter() public view returns (address) {
        MinterStorage storage $ = _getMinterStorage();
        return $._minter;
    }

    /// @dev Throws if called by any account other than the minter.
    modifier onlyMinter() {
        if (minter() != _msgSender()) {
            revert CallerNotMinter(_msgSender());
        }
        _;
    }

    /// @dev An error thrown when a method is not implemented.
    error UnimplementedMethod();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice A one-time configuration method meant to be called immediately upon the deployment of `EthfiL2Token`. It sets
    /// up the token's name, symbol, and owner
    function initialize(
        string memory _name,
        string memory _symbol,
        address _owner
    ) external initializer {
        // OpenZeppelin upgradeable contracts documentation says:
        //
        // "Use with multiple inheritance requires special care. Initializer
        // functions are not linearized by the compiler like constructors.
        // Because of this, each __{ContractName}_init function embeds the
        // linearized calls to all parent initializers. As a consequence,
        // calling two of these init functions can potentially initialize the
        // same contract twice."
        //
        // Note that ERC20 extensions do not linearize calls to ERC20Upgradeable
        // initializer so we call all extension initializers individually.
        __ERC20_init(_name, _symbol);
        __Ownable_init(_owner);

        // These initializers don't do anything, so we won't call them
        // __ERC20Burnable_init();
        // __UUPSUpgradeable_init();
    }

    /// @notice V2 initialization to add AccessControl and Pausable functionality for OFT migration
    /// @dev Must be called via upgradeToAndCall during the upgrade to V2
    /// @dev Grants DEFAULT_ADMIN_ROLE to the current owner
    function initializeV2() external reinitializer(2) {
        __AccessControlEnumerable_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, owner());
    }

    // =============== Pause Functions ========================================================

    /// @notice Pauses the token, preventing transfers
    /// @dev Can only be called by accounts with the PAUSER_ROLE
    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    /// @notice Unpauses the token, allowing transfers
    /// @dev Can only be called by accounts with the UNPAUSER_ROLE
    function unpause() external onlyRole(UNPAUSER_ROLE) {
        _unpause();
    }

    /// @notice A function that will burn tokens held by the `msg.sender`.
    /// @param _from The address from which the tokens will be burned.
    /// @param _amount The amount of tokens to be burned.
    /// @dev Can only be called when neither pause is active, and only for an allowlisted `_from`.
    function burn(address _from, uint256 _amount)
        external
        onlyMinter
        whenNotPaused
        whenNotPausedUntil
        returns (bool)
    {
        _requireAllowlisted(_from);
        _burn(_from, _amount);
        return true;
    }

    /// @notice This method is not implemented and should not be called.
    function burnFrom(address, uint256) public pure override {
        revert UnimplementedMethod();
    }

    /// @notice A function that mints new tokens to a specific account.
    /// @param _to The address where new tokens will be minted.
    /// @param _amount The amount of new tokens that will be minted.
    /// @dev Can only be called when neither pause is active. A blocked `_to` gets nothing: the
    /// tokens are minted to the escrow, so a bridge message to a blocked address still executes.
    function mint(address _to, uint256 _amount)
        external
        onlyMinter
        whenNotPaused
        whenNotPausedUntil
        returns (bool)
    {
        _mint(_redirectCredit(_to, _amount), _amount);
        return true;
    }

    /// @notice Moves tokens out of a blacklisted address. Only works in Blacklist mode.
    function recoverFunds(address _from, address _to, uint256 _amount) external onlyOwner {
        if (allowlistMode() != AllowlistMode.Blacklist || !isBlacklisted(_from)) {
            revert CannotRecoverFrom(_from);
        }
        if (_to == address(0)) revert ERC20InvalidReceiver(address(0));
        ERC20VotesUpgradeable._update(_from, _to, _amount);
        // forge-lint: disable-next-line(reentrancy-events) storage getters use assembly, no external call
        emit FundsRecovered(_from, _to, _amount);
    }

    function _authorizeUpgrade(address /* newImplementation */ ) internal view override onlyOwner {}

    /// @dev Transfers need both sides allowlisted. Mints and burns are checked in mint and burn.
    function _update(address from, address to, uint256 value)
        internal
        override(ERC20Upgradeable, ERC20VotesUpgradeable)
    {
        if (from != address(0) && to != address(0)) {
            _requireAllowlisted(from);
            _requireAllowlisted(to);
        }
        super._update(from, to, value);
    }

    function _checkControlOwner() internal view override {
        _checkOwner();
    }

    function _checkControlRole(bytes32 role) internal view override {
        _checkRole(role);
    }

    function _revokeControlRole(bytes32 role, address account) internal override {
        _revokeRole(role, account);
    }
}
