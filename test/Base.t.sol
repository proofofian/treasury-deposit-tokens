// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {KycRegistry} from "../src/KycRegistry.sol";
import {DepositToken} from "../src/DepositToken.sol";
import {SettlementEngine} from "../src/SettlementEngine.sol";
import {TreasuryAccount} from "../src/TreasuryAccount.sol";

/// @notice Shared setup: a central bank issuing wholesale reserves, two
///         commercial banks issuing deposit tokens, a settlement engine, and a
///         company (Acme) with a treasury account at Bank A paying suppliers at
///         Bank A and Bank B. Amounts are in cents.
abstract contract Base is Test {
    uint256 internal constant USD = 100; // cents per dollar
    uint64 internal constant ONE_YEAR = 365 days;
    uint256 internal constant START = 1797238800; // Mon 14 Dec 2026 09:00 UTC

    // institutions
    address internal centralBank = makeAddr("centralBank");
    address internal bankA = makeAddr("bankA");
    address internal bankB = makeAddr("bankB");
    address internal coreA = makeAddr("bankA core-ledger bridge");
    address internal coreB = makeAddr("bankB core-ledger bridge");
    address internal reserveA = makeAddr("bankA reserve account");
    address internal reserveB = makeAddr("bankB reserve account");
    address internal operator = makeAddr("settlement operator");

    // company and counterparties
    address internal acmeAdmin = makeAddr("acme admin");
    address internal maker = makeAddr("acme treasurer (maker)");
    address internal checker = makeAddr("acme controller (checker)");
    address internal acmeReserve = makeAddr("acme reserve account");
    address internal supplierA = makeAddr("supplier at bank A");
    address internal supplierB = makeAddr("supplier at bank B");
    address internal stranger = makeAddr("not onboarded");

    KycRegistry internal cbKyc;
    KycRegistry internal kycA;
    KycRegistry internal kycB;
    DepositToken internal wholesale;
    DepositToken internal tokenA;
    DepositToken internal tokenB;
    SettlementEngine internal engine;
    TreasuryAccount internal treasury;

    function setUp() public virtual {
        vm.warp(START);

        // central bank and wholesale reserves
        cbKyc = new KycRegistry(centralBank);
        wholesale = new DepositToken("Wholesale Reserve (test)", "WRSV", cbKyc, centralBank);
        vm.startPrank(centralBank);
        cbKyc.grantRole(cbKyc.REGISTRAR_ROLE(), centralBank);
        cbKyc.register(reserveA, uint64(START + ONE_YEAR), "US");
        cbKyc.register(reserveB, uint64(START + ONE_YEAR), "US");
        wholesale.grantRole(wholesale.MINTER_ADMIN_ROLE(), centralBank);
        wholesale.configureMinter(centralBank, 10_000_000 * USD);
        wholesale.mint(reserveA, 1_000_000 * USD, "cb-fund-A");
        wholesale.mint(reserveB, 1_000_000 * USD, "cb-fund-B");
        vm.stopPrank();

        // two commercial banks
        (kycA, tokenA) = _bank(bankA, coreA, "Bank A USD Deposit (test)", "USDA");
        (kycB, tokenB) = _bank(bankB, coreB, "Bank B USD Deposit (test)", "USDB");

        // settlement engine
        engine = new SettlementEngine(IERC20(address(wholesale)), operator);
        vm.startPrank(operator);
        engine.grantRole(engine.OPERATOR_ROLE(), operator);
        engine.proposeBank(address(tokenA), reserveA);
        engine.proposeBank(address(tokenB), reserveB);
        vm.stopPrank();
        _connect(bankA, tokenA, reserveA, 500_000 * USD);
        _connect(bankB, tokenB, reserveB, 500_000 * USD);

        // Acme's treasury account at Bank A
        treasury = new TreasuryAccount(IERC20(address(tokenA)), engine, acmeAdmin);
        vm.startPrank(acmeAdmin);
        treasury.grantRole(treasury.MAKER_ROLE(), maker);
        treasury.grantRole(treasury.CHECKER_ROLE(), checker);
        treasury.setPolicy(50_000 * USD, 100_000 * USD, 10_000 * USD);
        treasury.setPayee(supplierA, address(tokenA), true);
        treasury.setPayee(supplierB, address(tokenB), true);
        treasury.setSweep(acmeReserve, 200_000 * USD);
        vm.stopPrank();

        vm.startPrank(bankA);
        kycA.register(address(treasury), uint64(START + ONE_YEAR), "US");
        kycA.register(acmeReserve, uint64(START + ONE_YEAR), "US");
        kycA.register(supplierA, uint64(START + ONE_YEAR), "US");
        vm.stopPrank();
        vm.prank(bankB);
        kycB.register(supplierB, uint64(START + ONE_YEAR), "GB");

        // Acme moves $250,000 from its core account into the treasury account
        vm.prank(coreA);
        tokenA.mint(address(treasury), 250_000 * USD, "core-debit-0001");
    }

    function _bank(address bank, address core, string memory name, string memory symbol)
        internal
        returns (KycRegistry kyc, DepositToken token)
    {
        kyc = new KycRegistry(bank);
        token = new DepositToken(name, symbol, kyc, bank);
        vm.startPrank(bank);
        kyc.grantRole(kyc.REGISTRAR_ROLE(), bank);
        token.grantRole(token.MINTER_ADMIN_ROLE(), bank);
        token.grantRole(token.COMPLIANCE_ROLE(), bank);
        token.grantRole(token.PAUSER_ROLE(), bank);
        token.configureMinter(core, 100_000_000 * USD);
        vm.stopPrank();
    }

    /// @dev What each bank does to join the settlement network.
    function _connect(address bank, DepositToken token, address reserve, uint256 engineMintCap) internal {
        vm.startPrank(bank);
        token.grantRole(token.BURNER_ROLE(), address(engine));
        token.configureMinter(address(engine), engineMintCap);
        vm.stopPrank();
        vm.startPrank(reserve);
        engine.acceptBank(address(token));
        wholesale.approve(address(engine), type(uint256).max);
        vm.stopPrank();
    }
}
