# AERVYNX.One — Hybrid Hardware Wallet & POS Card Protocol

[![Solidity](https://img.shields.io/badge/Solidity-%5E0.8.20-363636?logo=solidity)](https://soliditylang.org/)
[![OpenZeppelin](https://img.shields.io/badge/OpenZeppelin-Upgradeable%20v5-4E5EE4?logo=openzeppelin)](https://docs.openzeppelin.com/contracts/5.x/)
[![ERC-4337](https://img.shields.io/badge/Account%20Abstraction-ERC--4337%20%7C%20ERC--1271-00B894)](https://eips.ethereum.org/EIPS/eip-4337)
[![Network](https://img.shields.io/badge/Network-DotOne%20Smart%20Chain%20(ID%3A%20505)-00D1FF)](#6-network--quick-start)
[![Build Status](https://img.shields.io/badge/Phase%201-Core%20AA%20%26%20zk--DID%20Complete-success)](#8-implementation-roadmap)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)

**AERVYNX.One** is the physical-digital account abstraction and real-world commerce anchor of the **Aervynx Ecosystem**, deployed on **DotOne Smart Chain (Chain ID: 505)**[cite: 1, 2]. Combining an **EAL6+ Secure Enclave** (`13.56MHz` NFC) with **ERC-4337 Account Abstraction**, **ERC-1271** smart signatures, **Zero-Knowledge DID (`zk-DID`)**, and **3-of-5 Seedless Guardian Recovery**, the card bridges cold-storage hardware security with instant POS retail settlement, RWA fleet yield streaming, autonomous drone delivery proofs, and zero-interest BNPL installments[cite: 1, 2, 4, 5].

---

## Table of Contents

1. [System Architecture](#1-system-architecture)
2. [Module Registry & Implementation Status](#2-module-registry--implementation-status)
3. [Phase 1 Deep Dive: Core AA, zk-DID & Seedless Recovery](#3-phase-1-deep-dive-core-aa-zk-did--seedless-recovery)
4. [Card Tiers, Session Limits & Security Invariants](#4-card-tiers-session-limits--security-invariants)
5. [Role-Based Access Control (RBAC) Matrix](#5-role-based-access-control-rbac-matrix)
6. [Network & Quick Start](#6-network--quick-start)
7. [Repository Structure](#7-repository-structure)
8. [Implementation Roadmap](#8-implementation-roadmap)
9. [Author & License](#9-author--license)

---

## 1. System Architecture

All protocol contracts use the **UUPS (EIP-1822 / ERC-1967)** upgradeable proxy pattern with reserved storage gaps (`__gap`), custom errors, and strict reentrancy protection.

```mermaid
flowchart TB
    subgraph Hardware["Physical Card & Off-Chain Layer"]
        Chip["EAL6+ Secure Enclave\n(13.56MHz NFC TRNG ECDSA)"]
        Relayer["Gasless POS / Delivery Relayer"]
        Guardians["3-of-5 Social / Backup Guardians"]
        Shetab["BitBank Shetab Fiat Bridge"]
    end

    subgraph Phase1["Phase 1: Identity, Smart Account & Recovery (Completed)"]
        Factory["AervynxCardFactory\n(Deterministic CREATE2 Proxy Deployer)"]
        AA["AervynxOne_AA\n(ERC-4337 + ERC-1271 + Session Keys)"]
        ZkDID["ZkDIDComplianceRegistry\n(Sybil-Resistant Nullifiers & KYC Tiers)"]
        Recovery["GuardianRecoveryModule\n(3-of-5 Key Rotation + 48h Timelock)"]
    end

    subgraph Phase2_3["Phase 2 & 3: Payments, Paymaster & BNPL (Upcoming)"]
        Paymaster["AervynxPaymaster\n(DOTO Gas Subsidy & Micro-Fees)"]
        POS["CardPOSSettlementGateway\n(Two-Phase Pre-Auth -> Capture/Void)"]
        BNPL["CardBNPLCreditEngine\n(Genesis NFT & DOTO Installments)"]
    end

    subgraph Ecosystem["Aervynx Ecosystem Integrations"]
        RWA["VehicleProfitPool / Drone RWA\n(Zero-Claim Auto-Sweep Yield)"]
        Escrow["DeliveryEscrow\n(EIP-712 NFC Drone Handshake)"]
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
    Paymaster -. "Sponsors Gas" .-> AA
    BNPL -. "0% Installments" .-> POS
```

---

## 2. Module Registry & Implementation Status

| # | Contract | Path | Phase | Status | Core Responsibility |
| :-: | :--- | :--- | :-: | :-: | :--- |
| 1 | **`ZkDIDComplianceRegistry`** | `src/ZkDIDComplianceRegistry.sol` | Phase 1 | **Completed** | Privacy-preserving KYC tiers (`Tier 1–3`), age verification, Sybil-resistant `identityNullifier` binding, expiration, and emergency sanctioning. |
| 2 | **`AervynxOne_AA`** | `src/AervynxOne_AA.sol` | Phase 1 | **Completed** | ERC-4337 & ERC-1271 smart account for the EAL6+ card; enforces `$50` POS tap caps, rolling daily/monthly spend limits, velocity anti-relay guards, batch RWA yield sweeping, and instant card freeze[cite: 2, 4, 5]. |
| 3 | **`GuardianRecoveryModule`** | `src/GuardianRecoveryModule.sol` | Phase 1 | **Completed** | Seedless `3-of-5` guardian recovery with automatic card lock on initiation, `48-hour` timelock, owner veto right, and hardware signer rotation without exposing private keys[cite: 4, 5]. |
| 4 | **`AervynxCardFactory`** | `src/AervynxCardFactory.sol` | Phase 1 | **Completed** | Deterministic `CREATE2` deployment of isolated `ERC-1967` card proxies from `cardUidHash`, enabling pre-activation RWA yield routing and automatic guardian wiring. |
| 5 | **`AervynxPaymaster`** | `src/AervynxPaymaster.sol` | Phase 2 | Planned | ERC-4337 gas sponsorship with 100% subsidy for DOTO stakers, micro-fee deduction for standard users, and daily anti-griefing quotas[cite: 4]. |
| 6 | **`CardPOSSettlementGateway`** | `src/CardPOSSettlementGateway.sol` | Phase 2 | Planned | Two-phase (`Pre-Auth -> Capture/Void`) merchant settlement for **BitBank Shetab Bridge**, cascading asset liquidation (`USDT -> DOTO` with oracle slippage guard), and 48h-locked DOTO cashback[cite: 3]. |
| 7 | **`CardBNPLCreditEngine`** | `src/CardBNPLCreditEngine.sol` | Phase 3 | Planned | Dynamic `0%`-interest POS installment engine backed by locked **Genesis Credit-Tier NFTs** or staked DOTO, featuring automatic repayment from incoming RWA fleet yields[cite: 4, 5]. |

---

## 3. Phase 1 Deep Dive: Core AA, zk-DID & Seedless Recovery

### 3.1 Dual Execution & Hardware Isolation (`AervynxOne_AA`)
* **Never-Leave-Silicon Security:** Private keys are generated inside the card's `EAL6+` secure element and never leave hardware memory[cite: 4, 5]. The smart account stores only the derived public signer address (`cardSigner`).
* **ERC-4337 + Gasless Relayer Compatibility:** Supports standard `EntryPoint v0.7` `validateUserOp()` flows as well as direct EIP-712 `executeViaRelayer()` calls for sub-second POS responsiveness on DotOne Chain 505[cite: 2, 3].
* **ERC-1271 Smart Signatures (`isValidSignature`):** Enables autonomous delivery drones (`DeliveryEscrow`) and dApps to verify physical NFC tap proofs directly against the smart account address without requiring an EOA[cite: 5].
* **Zero-Friction RWA Yield Sweeping (`executeBatch`):** Combines `VehicleProfitPool.claimReward()` and POS settlement into a single atomic batch transaction so RWA profits can be spent immediately at checkout without manual DeFi claims[cite: 5].

### 3.2 Seedless 3-of-5 Recovery (`GuardianRecoveryModule`)
Instead of reconstructing a mnemonic phrase or extracting enclave keys, `GuardianRecoveryModule` rotates the authorized `cardSigner` to a replacement physical card:
1. A designated guardian calls `initiateRecovery(account, newCardSigner)` — immediately invoking `freezeCard()` on the compromised/lost card and starting a **48-hour timelock** (`RECOVERY_TIMELOCK`).
2. Once threshold approvals (default **3 of 5** guardians) are collected and `48 hours` elapse, `executeRecovery()` updates `cardSigner` and unfreezes the account.
3. At any point prior to execution, the primary `owner` can call `cancelRecovery()` to veto unauthorized recovery attempts.

### 3.3 Deterministic Pre-Activation Provisioning (`AervynxCardFactory`)
Using `computeCardAddress(cardUidHash, owner, cardSigner)`, the platform computes the exact `CREATE2` address of any unactivated card. Users can receive RWA fleet dividends or top-up balances before physically tapping and activating their card.

---

## 4. Card Tiers, Session Limits & Security Invariants

### 4.1 Tiered Card Privileges

| Parameter | Standard (Tier 1) | Prime (Tier 2) | Black VIP (Tier 3) |
| :--- | :---: | :---: | :---: |
| **Required `zk-DID` Level** | `Tier 1` (Basic KYC) | `Tier 2` (Full KYC) | `Tier 3` (Institutional / VIP) |
| **Minimum DOTO / RWA Stake** | `0` | `$500` equivalent | `$5,000` equivalent |
| **POS DOTO Cashback Rate** | `1.0%` (`100 bps`) | `2.5%` (`250 bps`) | `5.0%` (`500 bps`) |
| **Monthly Cashback Cap** | `$25` in DOTO | `$150` in DOTO | `$600` in DOTO |
| **Per-Tap Contactless Cap** | `$50 USDT`[cite: 2, 4] | `$200 USDT` | `$500 USDT` |
| **Rolling 24h Daily Spend Limit** | `$300 USDT` | `$2,000 USDT` | `$10,000 USDT` |
| **Rolling 30d Monthly Spend Limit** | `$3,000 USDT` | `$20,000 USDT` | `$100,000 USDT` |
| **BNPL Installment Access** | Disabled | 3 & 6 Months (`0%` on 3M) | 3, 6 & 12 Months (`0%` up to 6M) |

### 4.2 Core Security Invariants (Enforced in Phase 1)
* **Anti-Relay Velocity Guard:** `AervynxOne_AA` tracks contactless taps per `10-minute` rolling window (`maxTapsPerWindow`, default `5`), blocking rapid skimming attacks in crowded public transit even within the `$50` per-tap cap.
* **Approved Merchant Enforcement:** Session Key taps revert (`TargetNotApprovedForSession`) unless the destination contract is explicitly whitelisted via `setApprovedPosTarget()`.
* **Sybil Resistance:** `ZkDIDComplianceRegistry` enforces a strict `1:1` binding between `identityNullifier` and active wallet address (`NullifierAlreadyBound`), preventing multi-card farming of gas subsidies or cashback caps.
* **Emergency Freeze Isolation:** Any configured guardian can freeze a stolen card immediately (`freezeCard()`), whereas unfreezing (`unfreezeCard()`) is restricted exclusively to the primary `owner`.

---

## 5. Role-Based Access Control (RBAC) Matrix

| Contract | Role / Authority | Holder | Permitted Operations |
| :--- | :--- | :--- | :--- |
| **`ZkDIDComplianceRegistry`** | `DEFAULT_ADMIN_ROLE` | Protocol Multi-Sig | Set ZK verifier contract, pause/unpause, manage roles. |
| **`ZkDIDComplianceRegistry`** | `ATTESTOR_ROLE` | KYC / ZK Attestation Service | `attestCredential()` with nullifier, tier (`1–3`), and expiry. |
| **`ZkDIDComplianceRegistry`** | `COMPLIANCE_ROLE` | Compliance Officer | `revokeCredential()`, `setSanctioned()`. |
| **`AervynxOne_AA`** | `owner` | User Controller Wallet | Configure Session Key caps, approve POS targets, manage guardians, unfreeze card, authorize UUPS upgrades. |
| **`AervynxOne_AA`** | `cardSigner` | EAL6+ Secure Enclave | Sign POS `executeViaRelayer()`, ERC-4337 `UserOp`, and ERC-1271 drone delivery digests. |
| **`AervynxOne_AA`** | `guardians` | Trusted Guardians (up to 5) | Trigger instant `freezeCard()` in emergencies. |
| **`GuardianRecoveryModule`** | `isGuardian` | User's 5 Guardians | `initiateRecovery()`, `approveRecovery()`, `executeRecovery()`. |
| **`AervynxCardFactory`** | `ISSUER_ROLE` | Card Provisioning Backend | `createCardAccount()` via deterministic `CREATE2`. |

---

## 6. Network & Quick Start

* **Target Network:** DotOne Smart Chain
* **Chain ID:** `505`[cite: 1, 2]
* **Solidity Compiler:** `^0.8.20` (EVM `paris`/`shanghai`, Optimizer enabled at `200` runs)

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
│   ├── ZkDIDComplianceRegistry.sol       # [Phase 1] Sybil-resistant zk-DID & KYC tiers
│   ├── AervynxOne_AA.sol                 # [Phase 1] ERC-4337 + ERC-1271 EAL6+ Smart Account
│   ├── GuardianRecoveryModule.sol        # [Phase 1] Seedless 3-of-5 recovery + 48h timelock
│   ├── AervynxCardFactory.sol            # [Phase 1] Deterministic CREATE2 card proxy deployer
│   ├── AervynxPaymaster.sol              # [Phase 2] Gas sponsorship & DOTO micro-fee paymaster
│   ├── CardPOSSettlementGateway.sol      # [Phase 2] BitBank Shetab two-phase POS & cashback
│   └── CardBNPLCreditEngine.sol          # [Phase 3] Genesis NFT & DOTO BNPL installment engine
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
- [ ] **Phase 2 — Payments, Paymaster & BitBank Shetab Settlement**
  - [ ] `AervynxPaymaster.sol` (DOTO gas subsidy, micro-fee deduction, daily anti-griefing limits)
  - [ ] `CardPOSSettlementGateway.sol` (`Pre-Auth -> Capture/Void`, `USDT -> DOTO` cascading oracle swap, 48h locked DOTO cashback)
- [ ] **Phase 3 — Dynamic BNPL Credit & RWA Ecosystem Hooks**
  - [ ] `CardBNPLCreditEngine.sol` (Genesis Credit-Tier NFT collateral lock, DOTO staking credit lines, auto-repayment from RWA yield)
- [ ] **Phase 4 — Comprehensive Test Suite (Remix Modular + Foundry Fuzz)**
- [ ] **Phase 5 — Deployment Automation, CI/CD (Slither) & EIP-712 Off-Chain SDK**
- [ ] **Phase 6 — Final Documentation & Pre-Audit Freeze**

---

## 9. Author & License

**Parsa Abolhasani Rad** — Senior Full-Stack Blockchain Engineer | Aervynx Ecosystem
* **GitHub:** [github.com/ParsaAbolhasani](https://github.com/ParsaAbolhasani)
* **LinkedIn:** [linkedin.com/in/parsa-abolhasani-rad-](https://www.linkedin.com/in/parsa-abolhasani-rad-)

Licensed under the **MIT License** — see [LICENSE](LICENSE) for details.
