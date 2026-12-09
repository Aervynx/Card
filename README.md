# AERVYNX.One — Hybrid Hardware Wallet & POS Card Protocol

[![Solidity](https://img.shields.io/badge/Solidity-%5E0.8.20-363636?logo=solidity)](https://soliditylang.org/)
[![OpenZeppelin](https://img.shields.io/badge/OpenZeppelin-Upgradeable%20v5-4E5EE4?logo=openzeppelin)](https://docs.openzeppelin.com/contracts/5.x/)
[![ERC-4337](https://img.shields.io/badge/Account%20Abstraction-ERC--4337%20%7C%20ERC--1271-00B894)](https://eips.ethereum.org/EIPS/eip-4337)
[![Network](https://img.shields.io/badge/Network-DotOne%20Smart%20Chain%20(ID%3A%20505)-00D1FF)](#6-network--quick-start)
[![Build Status](https://img.shields.io/badge/Phases%201--3-All%207%20Core%20Contracts%20Complete-success)](#8-implementation-roadmap)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

**AERVYNX.One** is the physical-digital account abstraction and real-world commerce anchor of the **Aervynx Ecosystem**, deployed on **DotOne Smart Chain (Chain ID: 505)**. Combining an **EAL6+ Secure Enclave** (`13.56MHz` NFC) with **ERC-4337 Account Abstraction**, **ERC-1271** smart signatures, **Zero-Knowledge DID (`zk-DID`)**, **3-of-5 Seedless Guardian Recovery**, **BitBank Shetab** two-phase settlement, and **Genesis Credit-Tier NFT / DOTO** BNPL installments, the card bridges cold-storage hardware security with instant POS retail settlement, RWA fleet yield streaming, autonomous drone delivery proofs, and zero-interest credit lines.

---

## Table of Contents

1. [System Architecture](#1-system-architecture)
2. [Module Registry & Implementation Status](#2-module-registry--implementation-status)
3. [Completed Phases Deep Dive (Phases 1–3)](#3-completed-phases-deep-dive-phases-13)
4. [Card Tiers, Session Limits, Cashback & BNPL Rules](#4-card-tiers-session-limits-cashback--bnpl-rules)
5. [Role-Based Access Control (RBAC) Matrix](#5-role-based-access-control-rbac-matrix)
6. [Network & Quick Start](#6-network--quick-start)
7. [Repository Structure](#7-repository-structure)
8. [Implementation Roadmap](#8-implementation-roadmap)
9. [Author & License](#9-author--license)

---

## 1. System Architecture

All protocol contracts follow the **UUPS (EIP-1822 / ERC-1967)** upgradeable proxy pattern with reserved storage gaps (`__gap`), custom errors, stack-safe helper decomposition, and strict reentrancy protection.

```mermaid
flowchart TB
    subgraph Hardware["Physical Card & Off-Chain Layer"]
        Chip["EAL6+ Secure Enclave\n(13.56MHz NFC TRNG ECDSA)"]
        Relayer["Gasless POS / Delivery Relayer"]
        Guardians["3-of-5 Social / Backup Guardians"]
        Shetab["BitBank Shetab Fiat Bridge"]
        Vaults["Liquidity & Recovery Vaults"]
    end

    subgraph Phase1["Phase 1: Identity, Smart Account & Recovery (Completed)"]
        Factory["AervynxCardFactory\n(Deterministic CREATE2 Proxy Deployer)"]
        AA["AervynxOne_AA\n(ERC-4337 + ERC-1271 + Session Keys)"]
        ZkDID["ZkDIDComplianceRegistry\n(Sybil-Resistant Nullifiers & KYC Tiers)"]
        Recovery["GuardianRecoveryModule\n(3-of-5 Key Rotation + 48h Timelock)"]
    end

    subgraph Phase2_3["Phase 2 & 3: Payments, Paymaster & BNPL (Completed)"]
        Paymaster["AervynxPaymaster\n(Tier/Stake Gas Subsidy & 24h Quota)"]
        POS["CardPOSSettlementGateway\n(Pre-Auth -> Capture/Void + 48h DOTO Cashback)"]
        BNPL["CardBNPLCreditEngine\n(Genesis NFT Escrow + 0% Installments)"]
    end

    subgraph Ecosystem["Aervynx Ecosystem Integrations"]
        RWA["VehicleProfitPool / Drone RWA\n(Zero-Claim Auto-Sweep & Repayment)"]
        Escrow["DeliveryEscrow\n(EIP-712 / ERC-1271 Drone Handshake)"]
    end

    Chip -- "13.56MHz Tap Signature" --> Relayer
    Relayer -- "executeViaRelayer() / UserOp" --> AA
    Factory -- "CREATE2 Deploy" --> AA
    AA -- "isCompliant()" --> ZkDID
    Guardians -- "3-of-5 Approval + 48h" --> Recovery
    Recovery -- "freezeCard() / rotateCardSigner()" --> AA

    AA -- "executeBatch(claim + pay)" --> RWA
    Escrow -- "ERC-1271 isValidSignature()" --> AA
    AA --> POS
    POS <--> Shetab
    POS --> Vaults
    Paymaster -. "Sponsors Gas" .-> AA
    BNPL -. "0% Installments & Collateral" .-> POS
    RWA -. "autoRepayFromRwaYield()" .-> BNPL
    BNPL --> Vaults
```

---

## 2. Module Registry & Implementation Status

| # | Contract | Path | Phase | Status | Core Responsibility |
| :-: | :--- | :--- | :-: | :-: | :--- |
| 1 | **`ZkDIDComplianceRegistry`** | `src/ZkDIDComplianceRegistry.sol` | Phase 1 | **Completed** | Privacy-preserving KYC tiers (`Tier 1–3`), age verification, Sybil-resistant `identityNullifier` binding, expiration, and emergency sanctioning. |
| 2 | **`AervynxOne_AA`** | `src/AervynxOne_AA.sol` | Phase 1 | **Completed** | ERC-4337 & ERC-1271 smart account for the EAL6+ card; enforces `$50` POS tap caps, rolling daily/monthly spend limits, velocity anti-relay guards, batch RWA yield sweeping, and instant card freeze. |
| 3 | **`GuardianRecoveryModule`** | `src/GuardianRecoveryModule.sol` | Phase 1 | **Completed** | Seedless `3-of-5` guardian recovery with automatic card lock on initiation, `48-hour` timelock, owner veto right, and hardware signer rotation without exposing private keys. |
| 4 | **`AervynxCardFactory`** | `src/AervynxCardFactory.sol` | Phase 1 | **Completed** | Deterministic `CREATE2` deployment of isolated `ERC-1967` card proxies from `cardUidHash`, enabling pre-activation RWA yield routing and automatic guardian wiring. |
| 5 | **`AervynxPaymaster`** | `src/AervynxPaymaster.sol` | Phase 2 | **Completed** | ERC-4337 gas sponsorship with tier/stake-based subsidies, optional DOTO micro-fee collection, and rolling 24h anti-griefing gas quotas. |
| 6 | **`CardPOSSettlementGateway`** | `src/CardPOSSettlementGateway.sol` | Phase 2 | **Completed** | Two-phase (`authorizePayment -> capturePayment / voidPayment`) merchant settlement for **BitBank Shetab** rails with tier-capped, `48-hour` locked DOTO cashback. |
| 7 | **`CardBNPLCreditEngine`** | `src/CardBNPLCreditEngine.sol` | Phase 3 | **Completed** | Dynamic `0%`-interest POS installment engine (`3M / 6M / 12M`) backed by escrowed **Genesis Credit-Tier NFTs** or staked DOTO, instant merchant settlement, RWA fleet yield auto-repayment hooks, 5-day grace period, and partial liquidation. |

---

## 3. Completed Phases Deep Dive (Phases 1–3)

### 3.1 Phase 1: Core AA, `zk-DID` & Seedless Recovery
* **Hardware Isolation (`AervynxOne_AA`):** Keys originate inside the `EAL6+` secure element and never leave hardware memory. The account supports `EntryPoint v0.7` (`validateUserOp`), EIP-712 relayer execution (`executeViaRelayer`), `ERC-1271` smart signature checks (`isValidSignature`) for drone delivery handshakes and dApps, and `executeBatch` for atomic RWA yield claiming + checkout.
* **Sybil-Resistant Compliance (`ZkDIDComplianceRegistry`):** Enforces a strict `1:1` mapping between `identityNullifier` and active wallet address (`NullifierAlreadyBound`), supports KYC tiers `1–3`, age verification, expiration timestamps, sanctioning flags, and an optional on-chain ZK proof verifier.
* **Seedless 3-of-5 Recovery (`GuardianRecoveryModule`):** Initiating recovery freezes the smart account immediately and starts a `48-hour` timelock (`RECOVERY_TIMELOCK`). Once threshold approvals (`3-of-5`) are gathered after `48 hours`, `executeRecovery()` rotates `cardSigner` to the new hardware card while allowing the `owner` to veto (`cancelRecovery()`) at any time.
* **Deterministic Provisioning (`AervynxCardFactory`):** Uses `CREATE2` (`computeCardAddress`) so card smart account addresses are known before activation and can receive pre-activation RWA yield or top-ups.

### 3.2 Phase 2: Paymaster & Two-Phase BitBank Shetab Settlement
* **Gas Sponsorship & Anti-Griefing (`AervynxPaymaster`):** Computes gas subsidy basis points from `whitelistedSponsorAccounts`, `stakeReader.stakedDotoOf(account) >= minStakeForFullSubsidy`, or active `zk-DID` tier (`Tier 2` / `Tier 3`), collects optional DOTO micro-fees when unsubsidized, and enforces rolling `24-hour` per-account gas quotas.
* **Two-Phase Settlement & Locked Cashback (`CardPOSSettlementGateway`):**
  1. `authorizePayment(...)` locks payer `USDT` against an active merchant order.
  2. `capturePayment(...)` finalizes merchant payout and protocol fees upon Shetab confirmation, and queues tier-based `DOTO` cashback locked for `48 hours` (`CASHBACK_LOCK_DURATION`) subject to a rolling `30-day` USD cashback cap (`claimUnlockedCashback()`).
  3. `voidPayment(...)` refunds locked `USDT` to the payer if a Shetab authorization fails or is voided.

### 3.3 Phase 3: Dynamic BNPL Credit & RWA Ecosystem Hooks
* **Collateral Escrow (`CardBNPLCreditEngine`):** Users can stake `DOTO` (`depositDotoCollateral`) and lock a `Genesis Credit-Tier NFT` (`lockGenesisNft`) inside the contract. Locked collateral cannot be withdrawn or unlocked while active principal debt remains (`ActiveDebtExists`).
* **Installment Plans & Instant Merchant Payout:** Supports `PLAN_3M` (`25%` down payment, `0%` fee), `PLAN_6M` (`20%` down payment, `0%` fee when Genesis NFT is escrowed or `plan6mFeeBps` otherwise), and `PLAN_12M` (`20%` down payment for `Tier 3`, `0%` fee when Genesis NFT is escrowed or `plan12mFeeBps` otherwise), paying the merchant immediately from the borrower's down payment and `liquidityPool`.
* **RWA Auto-Repayment, Grace Period & Partial Liquidation:** `autoRepayFromRwaYield()` allows authorized keepers to pull scheduled/overdue installments from RWA yields streamed to the borrower's account. Installments include a `5-day` grace period (`GRACE_PERIOD`), a `2%` late fee (`LATE_FEE_BPS`) thereafter, and partial collateral liquidation (`liquidateDefaultedLoan`) after `30 days` past due (`DEFAULT_THRESHOLD`).

---

## 4. Card Tiers, Session Limits, Cashback & BNPL Rules

### 4.1 Tiered Card Privileges

| Parameter | Standard (Tier 1) | Prime (Tier 2) | Black VIP (Tier 3) |
| :--- | :---: | :---: | :---: |
| **Required `zk-DID` Level** | `Tier 1` (Basic KYC) | `Tier 2` (Full KYC) | `Tier 3` (Institutional / VIP) |
| **POS DOTO Cashback Rate** | `1.0%` (`100 bps`) | `2.5%` (`250 bps`) | `5.0%` (`500 bps`) |
| **30-Day Cashback Cap (USD Eq.)** | `$25` | `$150` | `$600` |
| **Cashback Lock Duration** | `48 hours` | `48 hours` | `48 hours` |
| **Default Per-Tap Session Cap** | `$50 USDT` | Configurable via policy | Configurable via policy |
| **BNPL Eligibility** | Collateral-dependent / Tier 2+ | `3M` & `6M` Plans | `3M`, `6M` & `12M` Plans |

### 4.2 Core Security Invariants (Enforced in Phases 1–3)
* **Anti-Relay Velocity Guard:** `AervynxOne_AA` restricts contactless tap count per `10-minute` rolling window (`maxTapsPerWindow`, default `5`) and enforces per-tap, `24-hour`, and `30-day` spend caps.
* **Sybil Resistance:** `ZkDIDComplianceRegistry` enforces `1:1` binding per `identityNullifier`, preventing multi-account abuse of gas quotas or monthly cashback caps.
* **Collateral Lock & Default Discipline:** `CardBNPLCreditEngine` blocks unlocking Genesis NFTs or withdrawing DOTO below debt coverage while loans are active, blocks new loans if any active loan is past the `5-day` grace period, and enforces `30-day` delinquency before partial liquidation.

---

## 5. Role-Based Access Control (RBAC) Matrix

| Contract | Role / Authority | Holder | Permitted Operations |
| :--- | :--- | :--- | :--- |
| **`ZkDIDComplianceRegistry`** | `DEFAULT_ADMIN_ROLE` / `ATTESTOR_ROLE` / `COMPLIANCE_ROLE` / `UPGRADER_ROLE` | Governance / Attestor / Compliance / Upgrader | Set ZK verifier, attest/revoke credentials, set sanctions, pause/unpause, authorize UUPS upgrades. |
| **`AervynxOne_AA`** | `owner` / `cardSigner` / `guardians` | Owner / EAL6+ Enclave / Up to 5 Guardians | Configure session policies, approve POS targets, freeze/unfreeze, sign `UserOp`/`executeViaRelayer`/`ERC-1271`, authorize UUPS upgrades. |
| **`GuardianRecoveryModule`** | `isGuardian` / `UPGRADER_ROLE` | User Guardians / Upgrader | Initiate, approve, and execute `3-of-5` recovery after `48h` timelock; authorize UUPS upgrades. |
| **`AervynxCardFactory`** | `ISSUER_ROLE` / `UPGRADER_ROLE` | Card Issuer / Upgrader | Deploy deterministic `CREATE2` card accounts and authorize UUPS upgrades. |
| **`AervynxPaymaster`** | `SPONSOR_MANAGER_ROLE` / `DEFAULT_ADMIN_ROLE` / `UPGRADER_ROLE` | Sponsor Manager / Admin / Upgrader | Set gas quotas/whitelists, configure subsidy policy, withdraw native funds, pause/unpause, authorize UUPS upgrades. |
| **`CardPOSSettlementGateway`** | `BRIDGE_OPERATOR_ROLE` / `MERCHANT_ADMIN_ROLE` / `DEFAULT_ADMIN_ROLE` / `UPGRADER_ROLE` | Bridge Operator / Merchant Admin / Admin / Upgrader | Capture/void authorizations, update DOTO/USDT rate, configure merchants, pause/unpause, authorize UUPS upgrades. |
| **`CardBNPLCreditEngine`** | `CREDIT_ADMIN_ROLE` / `KEEPER_ROLE` / `LIQUIDATOR_ROLE` / `DEFAULT_ADMIN_ROLE` / `UPGRADER_ROLE` | Credit Admin / Keeper / Liquidator / Admin / Upgrader | Update pricing/LTV params, run RWA auto-repayment hooks, liquidate defaulted loans after `30d`, pause/unpause, authorize UUPS upgrades. |

---

## 6. Network & Quick Start

* **Target Network:** DotOne Smart Chain
* **Chain ID:** `505`
* **Solidity Compiler:** `^0.8.20` (OpenZeppelin Upgradeable v5, UUPS proxy pattern)

```bash
# Clone & install OpenZeppelin v5 dependencies
git clone [https://github.com/ParsaAbolhasani/Aervynx-One-Card.git](https://github.com/ParsaAbolhasani/Aervynx-One-Card.git)
cd Aervynx-One-Card

forge install OpenZeppelin/openzeppelin-contracts@v5.0.0 --no-commit
forge install OpenZeppelin/openzeppelin-contracts-upgradeable@v5.0.0 --no-commit

# Compile contracts and verify EIP-170 bytecode limits (< 24,576 bytes)
forge build --sizes
```

---

## 7. Repository Structure

```text
Aervynx-One-Card/
├── src/
│   ├── ZkDIDComplianceRegistry.sol       # [Phase 1 - Done] Sybil-resistant zk-DID & KYC tiers
│   ├── AervynxOne_AA.sol                 # [Phase 1 - Done] ERC-4337 + ERC-1271 EAL6+ Smart Account
│   ├── GuardianRecoveryModule.sol        # [Phase 1 - Done] Seedless 3-of-5 recovery + 48h timelock
│   ├── AervynxCardFactory.sol            # [Phase 1 - Done] Deterministic CREATE2 card proxy deployer
│   ├── AervynxPaymaster.sol              # [Phase 2 - Done] Tier/stake gas subsidy & 24h quota paymaster
│   ├── CardPOSSettlementGateway.sol      # [Phase 2 - Done] Two-phase Shetab POS & 48h DOTO cashback
│   └── CardBNPLCreditEngine.sol          # [Phase 3 - Done] Genesis NFT & DOTO BNPL installment engine
├── test/                                 # [Phase 4] Modular Remix & Foundry integration/fuzz tests
├── script/                               # [Phase 5] UUPS deployment & upgrade scripts
├── scripts/                              # [Phase 5] ABI export & EIP-712 NFC signer utilities
└── README.md
```

---

## 8. Implementation Roadmap

- [x] **Phase 1 — Core Account Abstraction, Identity & Seedless Recovery**
  - [x] `ZkDIDComplianceRegistry.sol` (Nullifier Sybil guard, KYC Tiers 1–3, sanctioning)
  - [x] `AervynxOne_AA.sol` (ERC-4337, ERC-1271, `$50` Session Keys, velocity guard, `executeBatch`)
  - [x] `GuardianRecoveryModule.sol` (3-of-5 guardian key rotation, instant lock, 48h timelock, owner veto)
  - [x] `AervynxCardFactory.sol` (Deterministic `CREATE2` proxy provisioning)
- [x] **Phase 2 — Payments, Paymaster & BitBank Shetab Settlement**
  - [x] `AervynxPaymaster.sol` (Tier/stake gas subsidy, DOTO micro-fee, 24h quota guard)
  - [x] `CardPOSSettlementGateway.sol` (`authorizePayment -> capturePayment / voidPayment`, 48h locked DOTO cashback, 30d cashback cap)
- [x] **Phase 3 — Dynamic BNPL Credit & RWA Ecosystem Hooks**
  - [x] `CardBNPLCreditEngine.sol` (Genesis Credit-Tier NFT escrow lock, DOTO credit lines, `0%` installments, RWA yield auto-repayment, 5d grace & 30d partial liquidation)
- [ ] **Phase 4 — Comprehensive Test Suite (Remix Modular + Foundry Fuzz)**
- [ ] **Phase 5 — Deployment Automation, CI/CD (Slither) & EIP-712 Off-Chain SDK**
- [ ] **Phase 6 — Final Documentation & Pre-Audit Freeze**

---

## 9. Author & License

**Parsa Abolhasani Rad** — Senior Full-Stack Blockchain Engineer | Aervynx Ecosystem
* **GitHub:** [github.com/ParsaAbolhasani](https://github.com/ParsaAbolhasani)
* **LinkedIn:** [linkedin.com/in/parsa-abolhasani-rad-](https://www.linkedin.com/in/parsa-abolhasani-rad-)

Licensed under the **MIT License** — see [LICENSE](LICENSE) for details.
