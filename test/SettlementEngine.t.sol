// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Base} from "./Base.t.sol";
import {SettlementEngine} from "../src/SettlementEngine.sol";
import {DepositToken} from "../src/DepositToken.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

/// @notice A customer of Bank A (supplierA) pays a customer of Bank B (supplierB).
contract SettlementEngineTest is Base {
    function setUp() public override {
        super.setUp();
        vm.prank(coreA);
        tokenA.mint(supplierA, 100_000 * USD, "core-debit-payer");
        vm.prank(supplierA);
        tokenA.approve(address(engine), type(uint256).max);
    }

    function test_allThreeLegsMoveTogether() public {
        uint256 supplyA = tokenA.totalSupply();
        uint256 supplyB = tokenB.totalSupply();

        vm.expectEmit(address(engine));
        emit SettlementEngine.InterbankPayment(
            "PO-77", supplierA, address(tokenA), supplierB, address(tokenB), 12_345 * USD
        );
        vm.prank(supplierA);
        engine.pay(address(tokenA), address(tokenB), supplierB, 12_345 * USD, "PO-77");

        // leg 1: Bank A's deposit liability falls
        assertEq(tokenA.balanceOf(supplierA), 100_000 * USD - 12_345 * USD);
        assertEq(tokenA.totalSupply(), supplyA - 12_345 * USD);
        // leg 2: reserves move from Bank A to Bank B
        assertEq(wholesale.balanceOf(reserveA), 1_000_000 * USD - 12_345 * USD);
        assertEq(wholesale.balanceOf(reserveB), 1_000_000 * USD + 12_345 * USD);
        // leg 3: Bank B's deposit liability rises
        assertEq(tokenB.balanceOf(supplierB), 12_345 * USD);
        assertEq(tokenB.totalSupply(), supplyB + 12_345 * USD);
    }

    function test_reserveShortfallUndoesEverything() public {
        // Bank A's reserve account holds $1,000,000; drain all but $1,000 of it.
        vm.prank(reserveA);
        wholesale.transfer(reserveB, 999_000 * USD);

        vm.prank(supplierA);
        vm.expectRevert(); // ERC20InsufficientBalance on the wholesale leg
        engine.pay(address(tokenA), address(tokenB), supplierB, 5_000 * USD, "PO-78");

        // the burn on leg 1 was rolled back with the rest
        assertEq(tokenA.balanceOf(supplierA), 100_000 * USD);
        assertEq(tokenB.balanceOf(supplierB), 0);
        assertFalse(engine.refUsed(supplierA, "PO-78"));
    }

    function test_payeeNotOnboardedAtReceivingBankUndoesEverything() public {
        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.NotOnboarded.selector, stranger));
        engine.pay(address(tokenA), address(tokenB), stranger, 1_000 * USD, "PO-79");
        assertEq(tokenA.balanceOf(supplierA), 100_000 * USD);
        assertEq(wholesale.balanceOf(reserveA), 1_000_000 * USD);
    }

    function test_receivingBankPausedUndoesEverything() public {
        vm.prank(bankB);
        tokenB.pause();
        vm.prank(supplierA);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        engine.pay(address(tokenA), address(tokenB), supplierB, 1_000 * USD, "PO-80");
        assertEq(tokenA.balanceOf(supplierA), 100_000 * USD);
    }

    function test_receivingBankExposureCapIsRespected() public {
        // Bank B lets the engine mint at most $2,000 more.
        vm.prank(bankB);
        tokenB.configureMinter(address(engine), 2_000 * USD);
        vm.prank(supplierA);
        vm.expectRevert(
            abi.encodeWithSelector(
                DepositToken.MintAllowanceExceeded.selector, address(engine), 2_000 * USD, 2_001 * USD
            )
        );
        engine.pay(address(tokenA), address(tokenB), supplierB, 2_001 * USD, "PO-81");
        vm.prank(supplierA);
        engine.pay(address(tokenA), address(tokenB), supplierB, 2_000 * USD, "PO-81");
        assertEq(tokenB.minterAllowance(address(engine)), 0);
    }

    function test_payerShortUndoesEverything() public {
        vm.prank(supplierA);
        vm.expectRevert(); // ERC20InsufficientBalance on the burn
        engine.pay(address(tokenA), address(tokenB), supplierB, 100_000 * USD + 1, "PO-82");
    }

    function test_samePayerCannotReuseRef() public {
        vm.prank(supplierA);
        engine.pay(address(tokenA), address(tokenB), supplierB, 1 * USD, "PO-83");
        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(SettlementEngine.RefAlreadyUsed.selector, supplierA, bytes32("PO-83")));
        engine.pay(address(tokenA), address(tokenB), supplierB, 1 * USD, "PO-83");
    }

    function test_differentPayersMayShareRef() public {
        vm.prank(supplierA);
        engine.pay(address(tokenA), address(tokenB), supplierB, 1 * USD, "INV-1");
        // Acme's treasury uses "INV-1" too, for its own supplier
        vm.prank(maker);
        treasury.requestPayment(supplierB, 1 * USD, "INV-1");
        assertEq(tokenB.balanceOf(supplierB), 2 * USD);
    }

    function test_unknownBankRefused() public {
        DepositToken rogue = new DepositToken("Rogue", "RGE", kycA, bankA);
        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(SettlementEngine.UnknownBank.selector, address(rogue)));
        engine.pay(address(tokenA), address(rogue), supplierB, 1 * USD, "PO-84");
    }

    function test_removedBankRefused() public {
        vm.prank(operator);
        engine.removeBank(address(tokenB));
        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(SettlementEngine.UnknownBank.selector, address(tokenB)));
        engine.pay(address(tokenA), address(tokenB), supplierB, 1 * USD, "PO-85");
    }

    function test_sameBankRefused() public {
        vm.prank(supplierA);
        vm.expectRevert(SettlementEngine.SameBank.selector);
        engine.pay(address(tokenA), address(tokenA), acmeReserve, 1 * USD, "PO-86");
    }

    function test_onlyOperatorProposesBanks() public {
        vm.prank(stranger);
        vm.expectRevert();
        engine.proposeBank(address(tokenA), stranger);
    }

    function test_operatorCannotPointATokenAtSomeoneElsesReserves() public {
        // A rogue token, proposed against Bank A's reserve account...
        DepositToken rogue = new DepositToken("Rogue", "RGE", kycA, stranger);
        vm.prank(operator);
        engine.proposeBank(address(rogue), reserveA);
        // ...cannot be accepted by anyone but that reserve account...
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(SettlementEngine.NotProposedReserve.selector, address(rogue), stranger));
        engine.acceptBank(address(rogue));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(SettlementEngine.NotProposedReserve.selector, address(rogue), operator));
        engine.acceptBank(address(rogue));
        // ...so payments from it are refused and Bank A's reserves are safe.
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(SettlementEngine.UnknownBank.selector, address(rogue)));
        engine.pay(address(rogue), address(tokenB), supplierB, 1_000 * USD, "drain");
        assertEq(wholesale.balanceOf(reserveA), 1_000_000 * USD);
    }

    /// @notice Across any payment, each bank's deposits change by exactly the
    ///         amount its reserves change, and total reserves never change.
    function testFuzz_moneyIsConserved(uint256 amount) public {
        amount = bound(amount, 1, 100_000 * USD);
        uint256 reservesBefore = wholesale.balanceOf(reserveA) + wholesale.balanceOf(reserveB);
        uint256 supplyA = tokenA.totalSupply();
        uint256 supplyB = tokenB.totalSupply();
        uint256 resA = wholesale.balanceOf(reserveA);

        vm.prank(supplierA);
        engine.pay(address(tokenA), address(tokenB), supplierB, amount, "fuzz");

        assertEq(wholesale.balanceOf(reserveA) + wholesale.balanceOf(reserveB), reservesBefore);
        assertEq(supplyA - tokenA.totalSupply(), resA - wholesale.balanceOf(reserveA));
        assertEq(tokenB.totalSupply() - supplyB, resA - wholesale.balanceOf(reserveA));
    }
}
