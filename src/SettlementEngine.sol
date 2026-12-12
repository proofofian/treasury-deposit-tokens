// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {DepositToken} from "./DepositToken.sol";

/// @title SettlementEngine
/// @notice Pays from a customer of one bank to a customer of another in a single
///         transaction, with three legs that succeed or fail together:
///           1. burn the payer's deposit tokens at the sending bank,
///           2. move the same amount of wholesale reserves from the sending
///              bank's reserve account to the receiving bank's, and
///           3. mint the payee's deposit tokens at the receiving bank.
///         If any leg fails (the payer is short, the sending bank lacks
///         reserves, the payee is not onboarded, the receiving bank has paused
///         or capped this engine), nothing moves.
/// @dev Setup each bank grants this engine:
///      - BURNER_ROLE on its deposit token,
///      - a minter allowance on its deposit token (its exposure cap),
///      - an ERC-20 allowance on the wholesale token from its reserve account.
///      The payer approves this engine for the amount on the sending token.
///      Joining takes two steps: the operator proposes a token and reserve
///      account, and that reserve account accepts. Because every reserve account
///      approves this engine, the operator alone must not be able to point a
///      token at someone else's reserves.
contract SettlementEngine is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");

    /// @notice Central-bank money (or a stand-in) that banks settle in.
    IERC20 public immutable wholesale;

    /// @notice Each registered bank's deposit token mapped to its wholesale reserve account.
    mapping(address depositToken => address reserveAccount) public reserveOf;
    /// @notice Proposed by the operator, waiting for the reserve account to accept.
    mapping(address depositToken => address reserveAccount) public proposedReserveOf;
    /// @notice Payment references are tracked per payer, so two companies can
    ///         use the same invoice number without blocking each other.
    mapping(address payer => mapping(bytes32 ref => bool)) public refUsed;

    event BankProposed(address indexed depositToken, address indexed reserveAccount);
    event BankRegistered(address indexed depositToken, address indexed reserveAccount);
    event BankRemoved(address indexed depositToken);
    event InterbankPayment(
        bytes32 indexed ref,
        address indexed payer,
        address fromToken,
        address indexed payee,
        address toToken,
        uint256 amount
    );

    error ZeroAddress();
    error ZeroAmount();
    error UnknownBank(address depositToken);
    error SameBank();
    error RefAlreadyUsed(address payer, bytes32 ref);
    error NotProposedReserve(address depositToken, address caller);

    constructor(IERC20 wholesale_, address admin) {
        if (address(wholesale_) == address(0) || admin == address(0)) revert ZeroAddress();
        wholesale = wholesale_;
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    /// @notice Step 1: the operator proposes a bank's token and reserve account.
    function proposeBank(address depositToken, address reserveAccount) external onlyRole(OPERATOR_ROLE) {
        if (depositToken == address(0) || reserveAccount == address(0)) revert ZeroAddress();
        // BankProposed below records this change.
        // forge-lint: disable-next-line(missing-events-access-control)
        proposedReserveOf[depositToken] = reserveAccount;
        emit BankProposed(depositToken, reserveAccount);
    }

    /// @notice Step 2: the proposed reserve account accepts, and the bank is live.
    function acceptBank(address depositToken) external {
        if (msg.sender != proposedReserveOf[depositToken] || msg.sender == address(0)) {
            revert NotProposedReserve(depositToken, msg.sender);
        }
        // BankRegistered below records this change.
        // forge-lint: disable-next-line(missing-events-access-control)
        delete proposedReserveOf[depositToken];
        reserveOf[depositToken] = msg.sender;
        emit BankRegistered(depositToken, msg.sender);
    }

    function removeBank(address depositToken) external onlyRole(OPERATOR_ROLE) {
        delete reserveOf[depositToken];
        emit BankRemoved(depositToken);
    }

    /// @notice Pay `amount` from the caller's deposit at `fromToken`'s bank to
    ///         `payee`'s deposit at `toToken`'s bank.
    function pay(address fromToken, address toToken, address payee, uint256 amount, bytes32 ref)
        external
        nonReentrant
    {
        if (amount == 0) revert ZeroAmount();
        if (fromToken == toToken) revert SameBank();
        address fromReserve = reserveOf[fromToken];
        address toReserve = reserveOf[toToken];
        if (fromReserve == address(0)) revert UnknownBank(fromToken);
        if (toReserve == address(0)) revert UnknownBank(toToken);
        if (refUsed[msg.sender][ref]) revert RefAlreadyUsed(msg.sender, ref);
        refUsed[msg.sender][ref] = true;

        // The receiving bank's mint reference is derived from this engine, the
        // payer and the payment reference, so it cannot collide with the bank's
        // own core-ledger references or another payer's payments.
        bytes32 mintRef = keccak256(abi.encode(address(this), msg.sender, ref));

        // Emitted before the legs; if any leg fails, the event is reverted too.
        emit InterbankPayment(ref, msg.sender, fromToken, payee, toToken, amount);

        DepositToken(fromToken).burnFrom(msg.sender, amount, ref);
        // Moving reserves out of the sending bank's account is the purpose of this
        // contract. It only happens after an equal burn at that bank, and only for
        // a bank whose reserve account accepted the listing itself.
        // forge-lint: disable-next-line(arbitrary-send-erc20)
        wholesale.safeTransferFrom(fromReserve, toReserve, amount);
        DepositToken(toToken).mint(payee, amount, mintRef);
    }
}
