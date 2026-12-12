# Tokenized Deposits for Treasury Management

Solidity contracts for EVM chains that model tokenized bank deposits in a corporate treasury setting. There are permissioned deposit tokens issued by banks, a company treasury account with the payment controls a treasury team would expect, and an interbank settlement contract that moves both banks' deposits and the wholesale reserve leg in one transaction.

> **Prototype for learning and discussion. Not audited, not legal or regulatory advice, and not for use with real money.** Everything here runs on a local chain.

Author: Ian Staley

## Architecture

`TreasuryAccount` holds the company's Bank A deposit tokens and applies its payment rules. A payee at the same bank gets a plain token transfer, and a payee at another bank is paid through `SettlementEngine`, which burns at Bank A, moves wholesale reserves from Bank A's reserve account to Bank B's, and mints at Bank B in one transaction. Each `DepositToken` checks its bank's `KycRegistry` on every transfer. In the diagram, solid arrows are the payment path and dashed arrows are setup and checks.

```mermaid
flowchart LR
    TR(["Treasurer<br/>MAKER_ROLE"])
    AP(["Approver<br/>CHECKER_ROLE"])
    BK(["Bank A and Bank B<br/>registrar, minter, compliance"])
    OP(["Settlement operator<br/>OPERATOR_ROLE"])
    CB(["Central bank"])

    TA["TreasuryAccount<br/>approved payees, per-payment cap,<br/>daily limit, maker-checker, sweep"]
    SE["SettlementEngine<br/>pay: three legs, all or nothing"]

    subgraph BankA["Bank A"]
        KA["KycRegistry A"]
        DA["DepositToken USDA"]
    end
    subgraph BankB["Bank B"]
        KB["KycRegistry B"]
        DB["DepositToken USDB"]
    end
    W["Wholesale reserve token WRSV<br/>a DepositToken issued by the central bank<br/>holds each bank's reserve account"]

    PA(["Payee at Bank A"])
    PB(["Payee at Bank B"])
    SR(["Sweep reserve account"])

    TR -- "requestPayment" --> TA
    AP -- "approvePayment above threshold" --> TA
    TA -- "same bank: transfer" --> DA
    DA -- "USDA" --> PA
    TA -- "sweep balance above target" --> SR
    TA -- "other bank: pay" --> SE
    SE -- "leg 1: burnFrom payer" --> DA
    SE -- "leg 2: reserves Bank A to Bank B" --> W
    SE -- "leg 3: mint to payee" --> DB
    DB -- "USDB" --> PB
    CB -- "mint reserves" --> W

    BK -. "register customers" .-> KA & KB
    BK -. "mint against core-ledger refs, freeze, pause;<br/>grant the engine BURNER_ROLE and a mint allowance" .-> DA & DB
    BK -. "acceptBank as reserve account,<br/>approve engine on WRSV" .-> SE
    OP -. "proposeBank" .-> SE
    DA -. "isAllowed on every transfer" .-> KA
    DB -. "isAllowed on every transfer" .-> KB
```

## What a tokenized deposit is

A tokenized deposit is a bank deposit recorded on a blockchain. It differs from a stablecoin in who owes the money: the token is a liability of the issuing bank, just like a balance in a checking account. It sits inside the bank's existing regulation, deposit insurance and capital rules. So each bank issues its own token, holders must be the bank's onboarded customers, and moving money between banks still settles through reserves at the central bank.

## The contracts

| Contract | Role |
|---|---|
| `KycRegistry` | Each bank's list of onboarded customers, with an onboarding expiry date and a jurisdiction code. |
| `DepositToken` | A bank's deposit token. Two decimals (cents). Minting carries a core-ledger reference that can be used once, and each minter has a capped allowance. Every transfer checks the KYC registry. The bank can freeze an account or pause the token. A customer whose onboarding has lapsed can still redeem back to the bank, but a frozen one cannot. |
| `TreasuryAccount` | A company's operating account at one bank. Approved payees, each recorded with their bank. A per-payment cap and a daily limit that renews at 00:00 UTC. Maker-checker approval above a threshold with a one-day window. A sweep of any balance above a target to a reserve account. |
| `SettlementEngine` | Pays a customer of one bank from a customer of another in one transaction with three legs: burn at the sending bank, move wholesale reserves between the banks, mint at the receiving bank. If any leg fails, nothing moves. |

## Concept screens

These are concept mockups of a front end for a treasury team. This repo has only the contracts and tests, and no app is built yet. Each screen maps to a contract function, and the figures match the Anvil demo run in `script/Demo.s.sol`.

**Overview.** The balance held as Bank A deposit tokens, what is left of today's limit, payments waiting for a second approver, the sweep, and recent activity.

![Treasury overview: $200,000 balance, $60,000 left of today's limit, one payment waiting for approval](docs/ui-overview.png)

**Pay a supplier.** Only approved payees appear. The panel on the right shows which route the payment takes and which controls it passes before anything moves.

![Pay screen: $18,400 to a supplier at Bank B, with the three settlement steps and the policy checks](docs/ui-pay.png)

**Approvals.** The controller's view. Limits are checked again at approval, and the person who requested a payment cannot approve it.

![Approvals screen: an $18,400 payment waiting, with its checks and the effect on today's limit](docs/ui-approvals.png)

**Cross-bank receipt.** One transaction with three steps, showing each bank's balances before and after.

![Receipt: $7,500 burned at Bank A, reserves moved from Bank A to Bank B, $7,500 minted at Bank B](docs/ui-receipt.png)

## How a payment flows

```mermaid
flowchart TD
    M[Treasurer requests payment] --> P{Approved payee?<br/>Under per-payment cap?<br/>Reference unused?}
    P -- no --> X[Refused]
    P -- yes --> T{Above approval<br/>threshold?}
    T -- no --> E[Execute]
    T -- yes --> W[Pending for up to 1 day]
    W --> C{Controller approves?<br/>Not the requester?<br/>Not expired?}
    C -- no --> X
    C -- yes --> E
    E --> L{Payee still approved?<br/>Still under cap?<br/>Within today's limit?}
    L -- no --> X
    L -- yes --> B{Payee's bank}
    B -- same bank --> S[Transfer deposit tokens]
    B -- other bank --> I[Settlement engine]
```

## Interbank settlement in one transaction

```mermaid
sequenceDiagram
    participant Acme as Acme treasury (Bank A)
    participant Eng as Settlement engine
    participant A as Bank A deposit token
    participant R as Wholesale reserves
    participant B as Bank B deposit token
    participant Sup as Supplier (Bank B)
    Acme->>Eng: pay(Bank A, Bank B, supplier, $7,500, "INV-1002")
    Eng->>A: burn $7,500 from Acme
    Eng->>R: move $7,500 from Bank A reserve to Bank B reserve
    Eng->>B: mint $7,500 to supplier
    B-->>Sup: balance +$7,500
    Note over Eng,B: Any failure (payer short, reserves short,<br/>payee not onboarded, Bank B paused or at its cap)<br/>reverts all three legs.
```

Each bank decides how much it trusts the engine. It grants the engine a burner role and a capped mint allowance on its token, and its reserve account approves the engine on the wholesale token. Listing a bank takes two steps: the operator proposes a token and reserve account, and that reserve account accepts. Without the second step, a dishonest operator could point a fake token at another bank's reserves.

## Design choices

- **The daily limit uses fixed UTC calendar days, not a rolling 24 hours.** That matches how most banks reset limits and is cheaper on chain. It also means a treasurer could spend the full limit at 23:59 UTC and again at 00:00. A rolling window would stop that, at the cost of more storage and gas.
- **Limits are checked again when a payment executes.** If the admin lowers the cap, removes a payee, or other payments use up the day while a large payment waits, approving it fails.
- **Payment references are unique per payer**, both in the treasury and in the settlement engine. Two companies can each use "INV-1" without blocking each other, and the receiving bank's mint reference is derived from the engine, the payer and the reference, so it cannot collide with the bank's own core-ledger references.
- **Redemption is exempt from KYC but not from a freeze.** A customer whose onboarding lapsed should still be able to take their money back to the bank. An account under a legal freeze should not.
- **The sweep can be triggered by anyone** because the funds only ever go to the reserve account the admin set. Sweeps are internal moves and do not count against the payment limit.

## Limits of this prototype

- Single-chain only. Cross-chain transfers (for example over a messaging layer) are not modelled.
- No privacy. Balances and payments are public on any normal EVM chain. Real deployments use a permissioned chain or a privacy layer.
- The wholesale reserve token is a stand-in for central bank money and reuses the deposit token contract.
- The link to each bank's core ledger is a trusted address with a mint allowance. A real bridge needs reconciliation, monitoring and a way to recover from mistakes.
- Roles are plain addresses. Real deployments put admin and compliance roles behind multisigs and timelocks.
- No upgrade path, no fees, no interest, no sanctions-screening oracle.

## Running it

You need [Foundry](https://book.getfoundry.sh/).

```bash
forge install
forge build
forge test
```

The tests cover minting and references, KYC and expiry, freeze and pause, redemption, maker-checker approval, the UTC day rollover, limits rechecked at approval, the sweep, the three settlement legs, each way a settlement can fail and roll back, bank listing, and fuzz tests that transfers and settlements conserve money.

To run the walkthrough on a local chain, start Anvil in one terminal, then run the script. It uses Anvil's built-in unlocked test accounts, so no keys are needed:

```bash
anvil --silent
forge script script/Demo.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --unlocked \
  --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
```

The script launches a central bank and two commercial banks. Acme opens a treasury account at Bank A, pays a supplier at its own bank, pays a supplier at Bank B through the settlement engine, waits for the controller to approve a large payment, and sweeps its excess to a reserve account.

## Built with

Solidity 0.8.39, OpenZeppelin Contracts v5.6.1, forge-std v1.18.0.

## License

MIT
