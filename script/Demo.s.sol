// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {KycRegistry} from "../src/KycRegistry.sol";
import {DepositToken} from "../src/DepositToken.sol";
import {SettlementEngine} from "../src/SettlementEngine.sol";
import {TreasuryAccount} from "../src/TreasuryAccount.sol";

/// @notice Walks through the whole story on a local chain:
///         two banks issue deposit tokens, Acme's treasury pays a supplier at its
///         own bank, pays a supplier at the other bank, needs a second approver
///         for a large payment, and sweeps its excess to a reserve account.
///
///         Every role is one of Anvil's ten default accounts, which Anvil keeps
///         unlocked, so the script names public addresses only and no key is
///         ever passed or stored. Run it against Anvil with --unlocked.
///         To keep the demo short, each bank's own address also acts as its
///         core-ledger bridge and its reserve account.
contract Demo is Script {
    uint256 constant USD = 100;

    // Anvil's default accounts (public addresses, local chain only)
    address constant CENTRAL_BANK = 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266;
    address constant BANK_A = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
    address constant BANK_B = 0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC;
    address constant OPERATOR = 0x90F79bf6EB2c4f870365E785982E1f101E93b906;
    address constant ACME_ADMIN = 0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65;
    address constant MAKER = 0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc;
    address constant CHECKER = 0x976EA74026E726554dB657fA54763abd0C3a0aa9;
    address constant SUPPLIER_A = 0x14dC79964da2C08b23698B3D3cc7Ca32193d9955;
    address constant SUPPLIER_B = 0x23618e81E3f5cdF7f54C3d65f7FBc0aBf5B21E8f;
    address constant ACME_RESERVE = 0xa0Ee7A142d267C1f36714E4a8F75612F20a79720;

    DepositToken wholesale;
    DepositToken tokenA;
    DepositToken tokenB;
    KycRegistry kycA;
    KycRegistry kycB;
    SettlementEngine engine;
    TreasuryAccount treasury;

    function run() external {
        uint64 inOneYear = uint64(block.timestamp + 365 days);

        console.log("== 1. Central bank issues wholesale reserves to both banks");
        vm.startBroadcast(CENTRAL_BANK);
        KycRegistry cbKyc = new KycRegistry(CENTRAL_BANK);
        wholesale = new DepositToken("Wholesale Reserve (test)", "WRSV", cbKyc, CENTRAL_BANK);
        cbKyc.grantRole(cbKyc.REGISTRAR_ROLE(), CENTRAL_BANK);
        cbKyc.register(BANK_A, inOneYear, "US");
        cbKyc.register(BANK_B, inOneYear, "US");
        wholesale.grantRole(wholesale.MINTER_ADMIN_ROLE(), CENTRAL_BANK);
        wholesale.configureMinter(CENTRAL_BANK, 2_000_000 * USD);
        wholesale.mint(BANK_A, 1_000_000 * USD, "cb-fund-A");
        wholesale.mint(BANK_B, 1_000_000 * USD, "cb-fund-B");
        vm.stopBroadcast();

        console.log("== 2. Each bank launches a deposit token");
        (kycA, tokenA) = _launchBank(BANK_A, "Bank A USD Deposit (test)", "USDA");
        (kycB, tokenB) = _launchBank(BANK_B, "Bank B USD Deposit (test)", "USDB");

        console.log("== 3. Banks join the settlement network");
        vm.startBroadcast(OPERATOR);
        engine = new SettlementEngine(IERC20(address(wholesale)), OPERATOR);
        engine.grantRole(engine.OPERATOR_ROLE(), OPERATOR);
        engine.proposeBank(address(tokenA), BANK_A);
        engine.proposeBank(address(tokenB), BANK_B);
        vm.stopBroadcast();
        _join(BANK_A, tokenA);
        _join(BANK_B, tokenB);

        console.log("== 4. Acme opens a treasury account at Bank A");
        vm.startBroadcast(ACME_ADMIN);
        treasury = new TreasuryAccount(IERC20(address(tokenA)), engine, ACME_ADMIN);
        treasury.grantRole(treasury.MAKER_ROLE(), MAKER);
        treasury.grantRole(treasury.CHECKER_ROLE(), CHECKER);
        treasury.setPolicy(50_000 * USD, 100_000 * USD, 10_000 * USD);
        treasury.setPayee(SUPPLIER_A, address(tokenA), true);
        treasury.setPayee(SUPPLIER_B, address(tokenB), true);
        treasury.setSweep(ACME_RESERVE, 200_000 * USD);
        vm.stopBroadcast();

        vm.startBroadcast(BANK_A);
        kycA.register(address(treasury), inOneYear, "US");
        kycA.register(ACME_RESERVE, inOneYear, "US");
        kycA.register(SUPPLIER_A, inOneYear, "US");
        tokenA.mint(address(treasury), 250_000 * USD, "core-debit-0001");
        vm.stopBroadcast();
        vm.startBroadcast(BANK_B);
        kycB.register(SUPPLIER_B, inOneYear, "GB");
        vm.stopBroadcast();
        _show("Treasury balance at Bank A", tokenA.balanceOf(address(treasury)));

        console.log("== 5. Small payment to a supplier at the same bank (no approval needed)");
        vm.startBroadcast(MAKER);
        treasury.requestPayment(SUPPLIER_A, 2_500 * USD, "INV-1001");
        vm.stopBroadcast();
        _show("Supplier A balance at Bank A", tokenA.balanceOf(SUPPLIER_A));

        console.log("== 6. Payment to a supplier at Bank B, settled across banks");
        vm.startBroadcast(MAKER);
        treasury.requestPayment(SUPPLIER_B, 7_500 * USD, "INV-1002");
        vm.stopBroadcast();
        _show("Supplier B balance at Bank B", tokenB.balanceOf(SUPPLIER_B));
        _show("Bank A reserves", wholesale.balanceOf(BANK_A));
        _show("Bank B reserves", wholesale.balanceOf(BANK_B));

        console.log("== 7. Large payment waits for the controller's approval");
        vm.startBroadcast(MAKER);
        uint256 id = treasury.requestPayment(SUPPLIER_A, 30_000 * USD, "INV-1003");
        vm.stopBroadcast();
        console.log("   status after request (1 = pending):", uint8(treasury.payment(id).status));
        vm.startBroadcast(CHECKER);
        treasury.approvePayment(id);
        vm.stopBroadcast();
        console.log("   status after approval (2 = executed):", uint8(treasury.payment(id).status));
        _show("Supplier A balance at Bank A", tokenA.balanceOf(SUPPLIER_A));
        _show("Left under today's limit", treasury.remainingToday());

        console.log("== 8. Sweep anything above $200,000 to Acme's reserve account");
        vm.startBroadcast(OPERATOR); // anyone may trigger it; funds only go to the set reserve
        treasury.sweep();
        vm.stopBroadcast();
        _show("Treasury balance", tokenA.balanceOf(address(treasury)));
        _show("Acme reserve balance", tokenA.balanceOf(ACME_RESERVE));

        console.log("== Contracts");
        console.log("   Bank A token     ", address(tokenA));
        console.log("   Bank B token     ", address(tokenB));
        console.log("   Settlement engine", address(engine));
        console.log("   Acme treasury    ", address(treasury));
    }

    function _launchBank(address bank, string memory name, string memory symbol)
        internal
        returns (KycRegistry kyc, DepositToken token)
    {
        vm.startBroadcast(bank);
        kyc = new KycRegistry(bank);
        token = new DepositToken(name, symbol, kyc, bank);
        kyc.grantRole(kyc.REGISTRAR_ROLE(), bank);
        token.grantRole(token.MINTER_ADMIN_ROLE(), bank);
        token.grantRole(token.COMPLIANCE_ROLE(), bank);
        token.grantRole(token.PAUSER_ROLE(), bank);
        token.configureMinter(bank, 10_000_000 * USD);
        vm.stopBroadcast();
    }

    function _join(address bank, DepositToken token) internal {
        vm.startBroadcast(bank);
        token.grantRole(token.BURNER_ROLE(), address(engine));
        token.configureMinter(address(engine), 500_000 * USD);
        engine.acceptBank(address(token)); // the bank's reserve account accepts the listing
        wholesale.approve(address(engine), type(uint256).max);
        vm.stopBroadcast();
    }

    function _show(string memory label, uint256 cents) internal pure {
        console.log(string.concat("   ", label, ": $", vm.toString(cents / USD)));
    }
}
