// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Base} from "./Base.t.sol";
import {TreasuryAccount} from "../src/TreasuryAccount.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SettlementEngine} from "../src/SettlementEngine.sol";

contract TreasuryAccountTest is Base {
    function test_smallPaymentExecutesAtOnce() public {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 2_500 * USD, "INV-1001");
        assertEq(tokenA.balanceOf(supplierA), 2_500 * USD);
        assertEq(uint8(treasury.payment(id).status), uint8(TreasuryAccount.Status.Executed));
    }

    function test_onlyMakerCanRequest() public {
        vm.prank(checker);
        vm.expectRevert();
        treasury.requestPayment(supplierA, 1 * USD, "INV-1002");
    }

    function test_unapprovedPayeeRefused() public {
        vm.prank(maker);
        vm.expectRevert(abi.encodeWithSelector(TreasuryAccount.PayeeNotApproved.selector, stranger));
        treasury.requestPayment(stranger, 1 * USD, "INV-1003");
    }

    function test_overPerPaymentCapRefused() public {
        vm.prank(maker);
        vm.expectRevert(
            abi.encodeWithSelector(TreasuryAccount.OverPerPaymentCap.selector, 50_000 * USD + 1, 50_000 * USD)
        );
        treasury.requestPayment(supplierA, 50_000 * USD + 1, "INV-1004");
    }

    function test_referenceCannotBeReused() public {
        vm.prank(maker);
        treasury.requestPayment(supplierA, 1 * USD, "INV-1005");
        vm.prank(maker);
        vm.expectRevert(abi.encodeWithSelector(TreasuryAccount.RefAlreadyUsed.selector, bytes32("INV-1005")));
        treasury.requestPayment(supplierA, 1 * USD, "INV-1005");
    }

    function test_largePaymentWaitsForChecker() public {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 30_000 * USD, "INV-2001");
        assertEq(tokenA.balanceOf(supplierA), 0);
        assertEq(uint8(treasury.payment(id).status), uint8(TreasuryAccount.Status.Pending));

        vm.prank(checker);
        treasury.approvePayment(id);
        assertEq(tokenA.balanceOf(supplierA), 30_000 * USD);
        assertEq(uint8(treasury.payment(id).status), uint8(TreasuryAccount.Status.Executed));
    }

    function test_makerCannotApproveOwnPaymentEvenWithCheckerRole() public {
        bytes32 checkerRole = treasury.CHECKER_ROLE();
        vm.prank(acmeAdmin);
        treasury.grantRole(checkerRole, maker);
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 30_000 * USD, "INV-2002");
        vm.prank(maker);
        vm.expectRevert(abi.encodeWithSelector(TreasuryAccount.MakerCannotApprove.selector, id));
        treasury.approvePayment(id);
    }

    function test_approvalExpiresAfterWindow() public {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 30_000 * USD, "INV-2003");
        vm.warp(block.timestamp + 1 days + 1);
        vm.prank(checker);
        vm.expectRevert(abi.encodeWithSelector(TreasuryAccount.ApprovalExpired.selector, id));
        treasury.approvePayment(id);
    }

    function test_makerCanCancelPending() public {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 30_000 * USD, "INV-2004");
        vm.prank(maker);
        treasury.cancelPayment(id);
        vm.prank(checker);
        vm.expectRevert(abi.encodeWithSelector(TreasuryAccount.NotPending.selector, id));
        treasury.approvePayment(id);
    }

    function test_strangerCannotCancel() public {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 30_000 * USD, "INV-2005");
        vm.prank(checker);
        vm.expectRevert(abi.encodeWithSelector(TreasuryAccount.NotAllowedToCancel.selector, id));
        treasury.cancelPayment(id);
    }

    function test_dailyLimitHoldsWithinADay() public {
        _payApproved(supplierA, 50_000 * USD, "D1-a");
        _payApproved(supplierA, 50_000 * USD, "D1-b");
        assertEq(treasury.remainingToday(), 0);
        vm.prank(maker);
        vm.expectRevert(
            abi.encodeWithSelector(TreasuryAccount.OverDailyLimit.selector, 100_000 * USD, 1 * USD, 100_000 * USD)
        );
        treasury.requestPayment(supplierA, 1 * USD, "D1-c");
    }

    function test_dailyLimitRenewsAtUtcMidnightNotAfter24Hours() public {
        _payApproved(supplierA, 50_000 * USD, "D1-a");
        _payApproved(supplierA, 50_000 * USD, "D1-b");
        // 09:00 Monday plus 15 hours is 00:00 Tuesday UTC: a new day, so the
        // limit has renewed although only 15 hours have passed.
        vm.warp(START + 15 hours);
        assertEq(treasury.remainingToday(), 100_000 * USD);
        vm.prank(maker);
        treasury.requestPayment(supplierA, 5_000 * USD, "D2-a");
        assertEq(treasury.remainingToday(), 95_000 * USD);
    }

    function test_limitIsCheckedAtApprovalTime() public {
        // A large payment is requested while there is room...
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 45_000 * USD, "LATE-1");
        // ...then other payments use up the day...
        _payApproved(supplierA, 50_000 * USD, "LATE-2");
        vm.prank(maker);
        treasury.requestPayment(supplierA, 10_000 * USD, "LATE-3");
        // ...so approving the first one now would break the limit.
        vm.prank(checker);
        vm.expectRevert(
            abi.encodeWithSelector(TreasuryAccount.OverDailyLimit.selector, 60_000 * USD, 45_000 * USD, 100_000 * USD)
        );
        treasury.approvePayment(id);
    }

    function test_payeeRemovedAfterRequestCannotBePaid() public {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 30_000 * USD, "INV-3001");
        vm.prank(acmeAdmin);
        treasury.setPayee(supplierA, address(tokenA), false);
        vm.prank(checker);
        vm.expectRevert(abi.encodeWithSelector(TreasuryAccount.PayeeNotApproved.selector, supplierA));
        treasury.approvePayment(id);
    }

    function test_loweredCapAppliesToPendingPayments() public {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(supplierA, 30_000 * USD, "INV-3002");
        vm.prank(acmeAdmin);
        treasury.setPolicy(20_000 * USD, 100_000 * USD, 10_000 * USD);
        vm.prank(checker);
        vm.expectRevert(
            abi.encodeWithSelector(TreasuryAccount.OverPerPaymentCap.selector, 30_000 * USD, 20_000 * USD)
        );
        treasury.approvePayment(id);
    }

    function test_crossBankPaymentGoesThroughEngine() public {
        uint256 supplyA = tokenA.totalSupply();
        uint256 supplyB = tokenB.totalSupply();
        vm.prank(maker);
        treasury.requestPayment(supplierB, 7_500 * USD, "INV-4001");
        assertEq(tokenB.balanceOf(supplierB), 7_500 * USD);
        assertEq(tokenA.totalSupply(), supplyA - 7_500 * USD);
        assertEq(tokenB.totalSupply(), supplyB + 7_500 * USD);
        assertEq(wholesale.balanceOf(reserveA), 1_000_000 * USD - 7_500 * USD);
        assertEq(wholesale.balanceOf(reserveB), 1_000_000 * USD + 7_500 * USD);
        assertEq(tokenA.allowance(address(treasury), address(engine)), 0);
    }

    function test_crossBankWithoutEngineRefused() public {
        TreasuryAccount solo = new TreasuryAccount(IERC20(address(tokenA)), SettlementEngine(address(0)), acmeAdmin);
        vm.startPrank(acmeAdmin);
        solo.grantRole(solo.MAKER_ROLE(), maker);
        solo.setPolicy(50_000 * USD, 100_000 * USD, 10_000 * USD);
        solo.setPayee(supplierB, address(tokenB), true);
        vm.stopPrank();
        vm.prank(maker);
        vm.expectRevert(TreasuryAccount.NoSettlementEngine.selector);
        solo.requestPayment(supplierB, 1 * USD, "INV-4002");
    }

    function test_sweepMovesExcessToReserve() public {
        // $250,000 held, $200,000 target
        uint256 moved = treasury.sweep();
        assertEq(moved, 50_000 * USD);
        assertEq(tokenA.balanceOf(address(treasury)), 200_000 * USD);
        assertEq(tokenA.balanceOf(acmeReserve), 50_000 * USD);
        // nothing more to sweep, and sweeps do not use the payment limit
        assertEq(treasury.sweep(), 0);
        assertEq(treasury.remainingToday(), 100_000 * USD);
    }

    function test_badPolicyRejected() public {
        vm.startPrank(acmeAdmin);
        vm.expectRevert(TreasuryAccount.BadPolicy.selector);
        treasury.setPolicy(0, 1, 0);
        vm.expectRevert(TreasuryAccount.BadPolicy.selector);
        treasury.setPolicy(10, 5, 1); // daily limit below the per-payment cap
        vm.expectRevert(TreasuryAccount.BadPolicy.selector);
        treasury.setPolicy(10, 20, 11); // threshold above the cap
        vm.stopPrank();
    }

    function _payApproved(address payee, uint256 amount, bytes32 ref) internal {
        vm.prank(maker);
        uint256 id = treasury.requestPayment(payee, amount, ref);
        vm.prank(checker);
        treasury.approvePayment(id);
    }
}
