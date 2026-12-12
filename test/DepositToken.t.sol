// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Base} from "./Base.t.sol";
import {DepositToken} from "../src/DepositToken.sol";
import {KycRegistry} from "../src/KycRegistry.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

contract DepositTokenTest is Base {
    function test_decimalsAreCents() public view {
        assertEq(tokenA.decimals(), 2);
    }

    function test_mintCarriesCoreRefAndSpendsAllowance() public {
        uint256 before = tokenA.minterAllowance(coreA);
        vm.prank(coreA);
        tokenA.mint(supplierA, 1_000 * USD, "core-debit-0002");
        assertEq(tokenA.balanceOf(supplierA), 1_000 * USD);
        assertEq(tokenA.minterAllowance(coreA), before - 1_000 * USD);
        assertTrue(tokenA.mintRefUsed("core-debit-0002"));
    }

    function test_sameCoreRefCannotMintTwice() public {
        vm.prank(coreA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.MintRefAlreadyUsed.selector, bytes32("core-debit-0001")));
        tokenA.mint(supplierA, 1 * USD, "core-debit-0001");
    }

    function test_unknownMinterCannotMint() public {
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.MintAllowanceExceeded.selector, stranger, 0, 1));
        tokenA.mint(supplierA, 1, "x");
    }

    function test_cannotMintToAccountNotOnboarded() public {
        vm.prank(coreA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.NotOnboarded.selector, stranger));
        tokenA.mint(stranger, 1 * USD, "core-debit-0003");
    }

    function test_transferBetweenOnboardedAccounts() public {
        vm.prank(coreA);
        tokenA.mint(supplierA, 100 * USD, "core-debit-0004");
        vm.prank(supplierA);
        tokenA.transfer(acmeReserve, 40 * USD);
        assertEq(tokenA.balanceOf(acmeReserve), 40 * USD);
    }

    function test_cannotTransferToAccountNotOnboarded() public {
        vm.prank(coreA);
        tokenA.mint(supplierA, 100 * USD, "core-debit-0005");
        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.NotOnboarded.selector, stranger));
        tokenA.transfer(stranger, 1 * USD);
    }

    function test_customerOfAnotherBankCannotHoldThisBanksToken() public {
        vm.prank(coreA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.NotOnboarded.selector, supplierB));
        tokenA.mint(supplierB, 1 * USD, "core-debit-0006");
    }

    function test_expiredOnboardingBlocksTransfersButNotRedemption() public {
        vm.prank(coreA);
        tokenA.mint(supplierA, 100 * USD, "core-debit-0007");
        vm.warp(START + ONE_YEAR + 1);

        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.NotOnboarded.selector, supplierA));
        tokenA.transfer(acmeReserve, 1 * USD);

        vm.prank(supplierA);
        tokenA.redeem(100 * USD, "redeem-to-core");
        assertEq(tokenA.balanceOf(supplierA), 0);
    }

    function test_frozenAccountCannotSendReceiveOrRedeem() public {
        vm.prank(coreA);
        tokenA.mint(supplierA, 100 * USD, "core-debit-0008");
        vm.prank(bankA);
        tokenA.freeze(supplierA);

        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.AccountFrozen.selector, supplierA));
        tokenA.transfer(acmeReserve, 1 * USD);

        vm.prank(supplierA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.AccountFrozen.selector, supplierA));
        tokenA.redeem(1 * USD, "r");

        vm.prank(coreA);
        vm.expectRevert(abi.encodeWithSelector(DepositToken.AccountFrozen.selector, supplierA));
        tokenA.mint(supplierA, 1 * USD, "core-debit-0009");

        vm.prank(bankA);
        tokenA.unfreeze(supplierA);
        vm.prank(supplierA);
        tokenA.transfer(acmeReserve, 1 * USD);
    }

    function test_pauseStopsEverything() public {
        vm.prank(bankA);
        tokenA.pause();
        vm.prank(coreA);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        tokenA.mint(supplierA, 1 * USD, "core-debit-0010");
        vm.prank(bankA);
        tokenA.unpause();
        vm.prank(coreA);
        tokenA.mint(supplierA, 1 * USD, "core-debit-0010");
    }

    function test_redeemBurnsAndEmits() public {
        vm.prank(coreA);
        tokenA.mint(supplierA, 100 * USD, "core-debit-0011");
        uint256 supply = tokenA.totalSupply();
        vm.expectEmit(address(tokenA));
        emit DepositToken.Redeemed(supplierA, 60 * USD, "to-core-acct-123");
        vm.prank(supplierA);
        tokenA.redeem(60 * USD, "to-core-acct-123");
        assertEq(tokenA.totalSupply(), supply - 60 * USD);
    }

    function test_burnFromNeedsRoleAndHolderApproval() public {
        vm.prank(coreA);
        tokenA.mint(supplierA, 100 * USD, "core-debit-0012");

        // a holder's approval alone is not enough without BURNER_ROLE
        vm.prank(supplierA);
        tokenA.approve(stranger, 10 * USD);
        bytes32 burnerRole = tokenA.BURNER_ROLE(); // read before prank: a prank applies to the next call only
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, burnerRole)
        );
        tokenA.burnFrom(supplierA, 10 * USD, "x");

        // the engine has BURNER_ROLE but no approval from this holder
        vm.prank(address(engine));
        vm.expectRevert();
        tokenA.burnFrom(supplierA, 10 * USD, "x");
    }

    function test_onlyMinterAdminConfiguresMinters() public {
        bytes32 minterAdminRole = tokenA.MINTER_ADMIN_ROLE();
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, minterAdminRole)
        );
        tokenA.configureMinter(stranger, 1);
    }

    function testFuzz_transfersConserveSupply(uint256 amount, uint256 part) public {
        amount = bound(amount, 1, 1_000_000 * USD);
        part = bound(part, 0, amount);
        vm.prank(coreA);
        tokenA.mint(supplierA, amount, "core-debit-fuzz");
        uint256 supply = tokenA.totalSupply();
        vm.prank(supplierA);
        tokenA.transfer(acmeReserve, part);
        assertEq(tokenA.totalSupply(), supply);
        assertEq(tokenA.balanceOf(supplierA) + tokenA.balanceOf(acmeReserve), amount);
    }
}
