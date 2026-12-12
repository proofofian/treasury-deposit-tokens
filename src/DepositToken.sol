// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {KycRegistry} from "./KycRegistry.sol";

/// @title DepositToken
/// @notice A tokenized deposit: each unit is a claim on a deposit at the issuing
///         bank, so it stays the bank's liability, like the balance in a core
///         banking account. The bank mints when it debits a core account and
///         the holder redeems to move value back.
/// @dev Controls a bank would expect:
///      - Only accounts current in the bank's KycRegistry can send or receive.
///      - Minting is limited per minter by an allowance, so a settlement
///        network or bridge can mint only up to the exposure the bank grants.
///      - Every mint carries a core-ledger reference that can be used once,
///        so the same debit cannot be tokenized twice.
///      - Compliance can freeze an account; operations can pause everything.
///      - Redemption does not require current KYC, so a lapsed customer can
///        still take their money out, but a frozen account cannot.
contract DepositToken is ERC20, AccessControl, Pausable {
    bytes32 public constant MINTER_ADMIN_ROLE = keccak256("MINTER_ADMIN_ROLE");
    bytes32 public constant BURNER_ROLE = keccak256("BURNER_ROLE");
    bytes32 public constant COMPLIANCE_ROLE = keccak256("COMPLIANCE_ROLE");
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");

    KycRegistry public immutable kyc;

    mapping(address minter => uint256) public minterAllowance;
    mapping(bytes32 ref => bool) public mintRefUsed;
    mapping(address account => bool) public frozen;

    event MinterConfigured(address indexed minter, uint256 allowance);
    event Minted(address indexed minter, address indexed to, uint256 amount, bytes32 indexed ref);
    event Redeemed(address indexed holder, uint256 amount, bytes32 indexed ref);
    event BurnedFrom(address indexed burner, address indexed from, uint256 amount, bytes32 indexed ref);
    event Frozen(address indexed account);
    event Unfrozen(address indexed account);

    error ZeroAddress();
    error ZeroAmount();
    error MintAllowanceExceeded(address minter, uint256 allowance, uint256 amount);
    error MintRefAlreadyUsed(bytes32 ref);
    error NotOnboarded(address account);
    error AccountFrozen(address account);

    constructor(string memory name_, string memory symbol_, KycRegistry kyc_, address admin)
        ERC20(name_, symbol_)
    {
        if (address(kyc_) == address(0) || admin == address(0)) revert ZeroAddress();
        kyc = kyc_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /// @notice Cents, like the core ledger.
    function decimals() public pure override returns (uint8) {
        return 2;
    }

    // ---------------------------------------------------------------- minting

    /// @notice Set how much `minter` may still mint. Zero removes the minter.
    function configureMinter(address minter, uint256 allowance) external onlyRole(MINTER_ADMIN_ROLE) {
        if (minter == address(0)) revert ZeroAddress();
        minterAllowance[minter] = allowance;
        emit MinterConfigured(minter, allowance);
    }

    /// @notice Issue tokens against a debit on the core ledger identified by `ref`.
    function mint(address to, uint256 amount, bytes32 ref) external {
        if (amount == 0) revert ZeroAmount();
        uint256 allowance = minterAllowance[msg.sender];
        if (amount > allowance) revert MintAllowanceExceeded(msg.sender, allowance, amount);
        if (mintRefUsed[ref]) revert MintRefAlreadyUsed(ref);
        minterAllowance[msg.sender] = allowance - amount;
        mintRefUsed[ref] = true;
        _mint(to, amount);
        emit Minted(msg.sender, to, amount, ref);
    }

    // ---------------------------------------------------------------- burning

    /// @notice Return tokens to the bank; the bank credits the holder's core account.
    /// @param ref The holder's reference for the core-ledger credit.
    function redeem(uint256 amount, bytes32 ref) external {
        if (amount == 0) revert ZeroAmount();
        _burn(msg.sender, amount);
        emit Redeemed(msg.sender, amount, ref);
    }

    /// @notice Burn from an account that approved the caller, for settlement.
    /// @dev Needs both BURNER_ROLE and an ERC-20 allowance from `from`.
    function burnFrom(address from, uint256 amount, bytes32 ref) external onlyRole(BURNER_ROLE) {
        if (amount == 0) revert ZeroAmount();
        _spendAllowance(from, msg.sender, amount);
        _burn(from, amount);
        emit BurnedFrom(msg.sender, from, amount, ref);
    }

    // ------------------------------------------------------------- compliance

    function freeze(address account) external onlyRole(COMPLIANCE_ROLE) {
        frozen[account] = true;
        emit Frozen(account);
    }

    function unfreeze(address account) external onlyRole(COMPLIANCE_ROLE) {
        frozen[account] = false;
        emit Unfrozen(account);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(PAUSER_ROLE) {
        _unpause();
    }

    // ------------------------------------------------------------------ hooks

    /// @dev One place for every movement: mint (from = 0), burn (to = 0) and transfer.
    function _update(address from, address to, uint256 value) internal override {
        _requireNotPaused();
        if (from != address(0)) {
            if (frozen[from]) revert AccountFrozen(from);
            // Burns skip the KYC check so a lapsed customer can still redeem.
            if (to != address(0) && !kyc.isAllowed(from)) revert NotOnboarded(from);
        }
        if (to != address(0)) {
            if (frozen[to]) revert AccountFrozen(to);
            if (!kyc.isAllowed(to)) revert NotOnboarded(to);
        }
        super._update(from, to, value);
    }
}
