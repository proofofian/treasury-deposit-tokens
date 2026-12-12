// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {SettlementEngine} from "./SettlementEngine.sol";

/// @title TreasuryAccount
/// @notice A company's operating account, holding tokenized deposits at its bank,
///         with the payment controls a corporate treasury would set:
///         - payments only to approved payees, each recorded with their bank,
///         - a cap on any single payment,
///         - a daily limit that renews at 00:00 UTC (fixed windows, not rolling),
///         - maker-checker: payments above a threshold wait for a second person,
///           who cannot be the one who requested it, within an approval window,
///         - a sweep that moves any balance above a target to a reserve account.
///         Payees at another bank are paid through the SettlementEngine.
/// @dev Limits are checked when a payment executes, so an approval that would
///      push the day over its limit fails even if the request fit when it was made.
///      The per-payment cap and the payee list are checked again at that point too,
///      so tightening the policy also applies to payments already waiting.
contract TreasuryAccount is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant MAKER_ROLE = keccak256("MAKER_ROLE");
    bytes32 public constant CHECKER_ROLE = keccak256("CHECKER_ROLE");

    uint256 public constant APPROVAL_WINDOW = 1 days;

    enum Status {
        None,
        Pending,
        Executed,
        Cancelled
    }

    struct Policy {
        uint256 perPaymentCap;
        uint256 dailyLimit;
        uint256 approvalThreshold;
    }

    struct Payee {
        bool approved;
        address bankToken; // the deposit token of the payee's bank
    }

    struct Payment {
        address payee;
        uint256 amount;
        bytes32 ref;
        address maker;
        uint64 expiresAt;
        Status status;
    }

    IERC20 public immutable token;
    SettlementEngine public immutable engine;

    Policy public policy;
    mapping(address payee => Payee) public payees;
    mapping(uint256 day => uint256) public spentOnDay;
    mapping(bytes32 ref => bool) public refUsed;
    Payment[] private _payments;

    address public sweepReserve;
    uint256 public sweepTarget;

    event PolicySet(uint256 perPaymentCap, uint256 dailyLimit, uint256 approvalThreshold);
    event PayeeSet(address indexed payee, address bankToken, bool approved);
    event PaymentRequested(uint256 indexed id, address indexed payee, uint256 amount, bytes32 ref, address maker);
    event PaymentExecuted(uint256 indexed id, address indexed payee, uint256 amount, bool crossBank);
    event PaymentApproved(uint256 indexed id, address checker);
    event PaymentCancelled(uint256 indexed id, address by);
    event SweepSet(address reserve, uint256 target);
    event Swept(address indexed reserve, uint256 amount);

    error ZeroAddress();
    error ZeroAmount();
    error PayeeNotApproved(address payee);
    error OverPerPaymentCap(uint256 amount, uint256 cap);
    error OverDailyLimit(uint256 spentToday, uint256 amount, uint256 limit);
    error RefAlreadyUsed(bytes32 ref);
    error NotPending(uint256 id);
    error ApprovalExpired(uint256 id);
    error MakerCannotApprove(uint256 id);
    error NotAllowedToCancel(uint256 id);
    error NoSweepReserve();
    error BadPolicy();
    error NoSettlementEngine();

    constructor(IERC20 token_, SettlementEngine engine_, address admin) {
        if (address(token_) == address(0) || admin == address(0)) revert ZeroAddress();
        token = token_;
        engine = engine_; // may be zero if the company never pays other banks
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
    }

    // ----------------------------------------------------------------- admin

    function setPolicy(uint256 perPaymentCap, uint256 dailyLimit, uint256 approvalThreshold)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
    {
        if (perPaymentCap == 0 || dailyLimit < perPaymentCap || approvalThreshold > perPaymentCap) {
            revert BadPolicy();
        }
        policy = Policy(perPaymentCap, dailyLimit, approvalThreshold);
        emit PolicySet(perPaymentCap, dailyLimit, approvalThreshold);
    }

    /// @param bankToken The payee's bank: this account's own token for a same-bank payee.
    function setPayee(address payee, address bankToken, bool approved) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (payee == address(0) || bankToken == address(0)) revert ZeroAddress();
        payees[payee] = Payee(approved, bankToken);
        emit PayeeSet(payee, bankToken, approved);
    }

    function setSweep(address reserve, uint256 target) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (reserve == address(0)) revert ZeroAddress();
        sweepReserve = reserve;
        sweepTarget = target;
        emit SweepSet(reserve, target);
    }

    // -------------------------------------------------------------- payments

    /// @notice Request a payment. At or below the approval threshold it executes
    ///         at once; above it, it waits for a checker.
    function requestPayment(address payee, uint256 amount, bytes32 ref)
        external
        nonReentrant
        onlyRole(MAKER_ROLE)
        returns (uint256 id)
    {
        if (amount == 0) revert ZeroAmount();
        if (!payees[payee].approved) revert PayeeNotApproved(payee);
        Policy memory p = policy;
        if (amount > p.perPaymentCap) revert OverPerPaymentCap(amount, p.perPaymentCap);
        if (refUsed[ref]) revert RefAlreadyUsed(ref);
        refUsed[ref] = true;

        id = _payments.length;
        _payments.push(
            Payment({
                payee: payee,
                amount: amount,
                ref: ref,
                maker: msg.sender,
                // uint64 seconds lasts far beyond any real timestamp.
                // forge-lint: disable-next-line(unsafe-typecast)
                expiresAt: uint64(block.timestamp + APPROVAL_WINDOW),
                status: Status.Pending
            })
        );
        emit PaymentRequested(id, payee, amount, ref, msg.sender);

        if (amount <= p.approvalThreshold) _execute(id);
    }

    /// @notice A second person approves a pending payment, which then executes.
    function approvePayment(uint256 id) external nonReentrant onlyRole(CHECKER_ROLE) {
        Payment storage pay = _payments[id];
        if (pay.status != Status.Pending) revert NotPending(id);
        // A one-day window; a validator can only shift block time by seconds.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > pay.expiresAt) revert ApprovalExpired(id);
        if (msg.sender == pay.maker) revert MakerCannotApprove(id);
        emit PaymentApproved(id, msg.sender);
        _execute(id);
    }

    /// @notice The maker who requested it, or an admin, withdraws a pending payment.
    function cancelPayment(uint256 id) external {
        Payment storage pay = _payments[id];
        if (pay.status != Status.Pending) revert NotPending(id);
        if (msg.sender != pay.maker && !hasRole(DEFAULT_ADMIN_ROLE, msg.sender)) revert NotAllowedToCancel(id);
        pay.status = Status.Cancelled;
        emit PaymentCancelled(id, msg.sender);
    }

    function payment(uint256 id) external view returns (Payment memory) {
        return _payments[id];
    }

    function paymentCount() external view returns (uint256) {
        return _payments.length;
    }

    /// @notice Days are UTC calendar days: the limit renews at 00:00 UTC.
    function today() public view returns (uint256) {
        return block.timestamp / 1 days;
    }

    function remainingToday() external view returns (uint256) {
        uint256 spent = spentOnDay[today()];
        return spent >= policy.dailyLimit ? 0 : policy.dailyLimit - spent;
    }

    // ------------------------------------------------------------------ sweep

    /// @notice Anyone may trigger the sweep; the money only ever goes to the
    ///         reserve the admin set. Sweeps are internal moves and do not
    ///         count against the daily payment limit.
    function sweep() external nonReentrant returns (uint256 amount) {
        address reserve = sweepReserve;
        if (reserve == address(0)) revert NoSweepReserve();
        uint256 balance = token.balanceOf(address(this));
        if (balance <= sweepTarget) return 0;
        amount = balance - sweepTarget;
        emit Swept(reserve, amount);
        token.safeTransfer(reserve, amount);
    }

    // --------------------------------------------------------------- internal

    function _execute(uint256 id) private {
        Payment storage pay = _payments[id];
        Payee memory payeeInfo = payees[pay.payee];
        // The payee may have been removed, or the cap lowered, since the request.
        if (!payeeInfo.approved) revert PayeeNotApproved(pay.payee);
        if (pay.amount > policy.perPaymentCap) revert OverPerPaymentCap(pay.amount, policy.perPaymentCap);

        uint256 day = today();
        uint256 spent = spentOnDay[day];
        if (spent + pay.amount > policy.dailyLimit) revert OverDailyLimit(spent, pay.amount, policy.dailyLimit);

        spentOnDay[day] = spent + pay.amount;
        pay.status = Status.Executed;

        bool crossBank = payeeInfo.bankToken != address(token);
        // Emitted before the external calls; if any of them fails, the event is reverted too.
        emit PaymentExecuted(id, pay.payee, pay.amount, crossBank);
        if (crossBank) {
            if (address(engine) == address(0)) revert NoSettlementEngine();
            token.forceApprove(address(engine), pay.amount);
            engine.pay(address(token), payeeInfo.bankToken, pay.payee, pay.amount, pay.ref);
        } else {
            token.safeTransfer(pay.payee, pay.amount);
        }
    }
}
