// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/// @title KycRegistry
/// @notice The issuing institution's record of which addresses it has onboarded
///         (KYC for people, KYB for companies) and until when. Deposit tokens
///         consult it on every transfer, so only onboarded accounts can hold them.
/// @dev An entry is valid while `expiresAt` is in the future. Revoking deletes it.
contract KycRegistry is AccessControl {
    bytes32 public constant REGISTRAR_ROLE = keccak256("REGISTRAR_ROLE");

    struct Entry {
        uint64 expiresAt;
        bytes2 jurisdiction;
    }

    mapping(address account => Entry) private _entries;

    event Registered(address indexed account, uint64 expiresAt, bytes2 jurisdiction);
    event Revoked(address indexed account);

    error ZeroAddress();
    error ExpiryNotInFuture();

    constructor(address admin) {
        if (admin == address(0)) revert ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /// @notice Onboard an account, or renew or change its entry.
    function register(address account, uint64 expiresAt, bytes2 jurisdiction) external onlyRole(REGISTRAR_ROLE) {
        if (account == address(0)) revert ZeroAddress();
        // Onboarding lasts months; a validator can only shift block time by seconds.
        // forge-lint: disable-next-line(block-timestamp)
        if (expiresAt <= block.timestamp) revert ExpiryNotInFuture();
        _entries[account] = Entry(expiresAt, jurisdiction);
        emit Registered(account, expiresAt, jurisdiction);
    }

    /// @notice Offboard an account at once.
    function revoke(address account) external onlyRole(REGISTRAR_ROLE) {
        delete _entries[account];
        emit Revoked(account);
    }

    /// @notice True while the account's onboarding is current.
    function isAllowed(address account) public view returns (bool) {
        // forge-lint: disable-next-line(block-timestamp)
        return _entries[account].expiresAt > block.timestamp;
    }

    function entryOf(address account) external view returns (Entry memory) {
        return _entries[account];
    }
}
