// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IPOSComplianceReader {
    function getActiveTier(address account) external view returns (uint8);
}

/**
 * @title CardPOSSettlementGateway
 * @author Parsa Abolhasani Rad (Aervynx Ecosystem)
 * @notice Two-phase (Pre-Auth -> Capture / Void) POS settlement gateway bridging
 *         AERVYNX.One smart accounts with BitBank Shetab rails and 48-hour locked DOTO cashback.
 */
contract CardPOSSettlementGateway is
    Initializable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    bytes32 public constant BRIDGE_OPERATOR_ROLE = keccak256("BRIDGE_OPERATOR_ROLE");
    bytes32 public constant MERCHANT_ADMIN_ROLE = keccak256("MERCHANT_ADMIN_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint48 public constant CASHBACK_LOCK_DURATION = 48 hours;

    enum AuthStatus {
        None,
        Authorized,
        Captured,
        Voided
    }

    struct MerchantConfig {
        bool active;
        address settlementRecipient;
        uint16 feeBps;
    }

    struct AuthorizationRecord {
        address payer;
        bytes32 merchantId;
        uint256 amountUsdt;
        uint256 feeAmount;
        uint256 lockedDotoCashback;
        uint48 createdAt;
        AuthStatus status;
    }

    struct CashbackEntry {
        uint256 amountDoto;
        uint48 unlockTime;
        bool claimed;
    }

    struct MonthlyCashbackTracker {
        uint48 windowStart;
        uint256 earnedUsdEquivalent;
    }

    IERC20 public usdtToken;
    IERC20 public dotoToken;
    IPOSComplianceReader public complianceRegistry;
    address public bridgeLiquidityPool;
    address public protocolFeeVault;

    /// @notice DOTO per 1 USDT (scaled by 1e18 for 6-decimal USDT -> 18-decimal DOTO)
    uint256 public dotoPerUsdtRate;
    uint16 public defaultMerchantFeeBps;
    uint16[4] public tierCashbackBps;
    uint256[4] public tierMonthlyCashbackCapUsd;

    mapping(bytes32 => MerchantConfig) public merchants;
    mapping(bytes32 => AuthorizationRecord) public authorizations;
    mapping(address => CashbackEntry[]) private _userCashbackEntries;
    mapping(address => MonthlyCashbackTracker) private _monthlyCashback;

    event MerchantConfigured(bytes32 indexed merchantId, address indexed recipient, uint16 feeBps, bool active);
    event PaymentAuthorized(
        bytes32 indexed orderId,
        address indexed payer,
        bytes32 indexed merchantId,
        uint256 amountUsdt,
        uint256 feeAmount
    );
    event PaymentCaptured(
        bytes32 indexed orderId,
        bytes32 indexed shetabRefHash,
        uint256 merchantPayout,
        uint256 cashbackDoto,
        uint48 cashbackUnlockTime
    );
    event PaymentVoided(bytes32 indexed orderId, address indexed payer, uint256 refundedAmount);
    event CashbackClaimed(address indexed account, uint256 totalDotoClaimed);
    event DotoRateUpdated(uint256 oldRate, uint256 newRate);

    error InvalidAddress();
    error InvalidAmount();
    error InvalidBps(uint16 bps);
    error MerchantInactive(bytes32 merchantId);
    error OrderAlreadyExists(bytes32 orderId);
    error OrderNotAuthorized(bytes32 orderId);
    error CashbackNotUnlocked(uint48 unlockTime);
    error ReentrancyBlocked();

    uint256 private _reentrancyStatus;

    modifier nonReentrant() {
        if (_reentrancyStatus == 2) revert ReentrancyBlocked();
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address admin,
        address _usdtToken,
        address _dotoToken,
        address _complianceRegistry,
        address _bridgeLiquidityPool,
        address _protocolFeeVault,
        uint256 _dotoPerUsdtRate
    ) public initializer {
        if (
            admin == address(0) ||
            _usdtToken == address(0) ||
            _dotoToken == address(0) ||
            _bridgeLiquidityPool == address(0) ||
            _protocolFeeVault == address(0)
        ) revert InvalidAddress();
        if (_dotoPerUsdtRate == 0) revert InvalidAmount();

        __AccessControl_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(BRIDGE_OPERATOR_ROLE, admin);
        _grantRole(MERCHANT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);

        usdtToken = IERC20(_usdtToken);
        dotoToken = IERC20(_dotoToken);
        complianceRegistry = IPOSComplianceReader(_complianceRegistry);
        bridgeLiquidityPool = _bridgeLiquidityPool;
        protocolFeeVault = _protocolFeeVault;
        dotoPerUsdtRate = _dotoPerUsdtRate;
        defaultMerchantFeeBps = 150;

        // Tier indices: [0]=unverified, [1]=Standard (1%), [2]=Prime (2.5%), [3]=Black (5%)
        tierCashbackBps = [0, 100, 250, 500];
        // Monthly caps in 6-decimal USDT units: [0, $25, $150, $600]
        tierMonthlyCashbackCapUsd = [0, 25_000_000, 150_000_000, 600_000_000];

        _reentrancyStatus = 1;
    }

    function configureMerchant(
        bytes32 merchantId,
        address settlementRecipient,
        uint16 feeBps,
        bool active
    ) external onlyRole(MERCHANT_ADMIN_ROLE) {
        if (merchantId == bytes32(0) || settlementRecipient == address(0)) revert InvalidAddress();
        if (feeBps > BPS_DENOMINATOR) revert InvalidBps(feeBps);

        merchants[merchantId] = MerchantConfig({
            active: active,
            settlementRecipient: settlementRecipient,
            feeBps: feeBps
        });

        emit MerchantConfigured(merchantId, settlementRecipient, feeBps, active);
    }

    function setDotoPerUsdtRate(uint256 newRate) external onlyRole(BRIDGE_OPERATOR_ROLE) {
        if (newRate == 0) revert InvalidAmount();
        uint256 old = dotoPerUsdtRate;
        dotoPerUsdtRate = newRate;
        emit DotoRateUpdated(old, newRate);
    }

    function setTierCashbackConfig(
        uint16[4] calldata newCashbackBps,
        uint256[4] calldata newMonthlyCapsUsd
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        for (uint256 i = 0; i < 4; ++i) {
            if (newCashbackBps[i] > BPS_DENOMINATOR) revert InvalidBps(newCashbackBps[i]);
        }
        tierCashbackBps = newCashbackBps;
        tierMonthlyCashbackCapUsd = newMonthlyCapsUsd;
    }

    /**
     * @notice Phase 1 of settlement: locks payer USDT for an approved merchant order.
     */
    function authorizePayment(
        bytes32 orderId,
        address payer,
        bytes32 merchantId,
        uint256 amountUsdt
    ) external whenNotPaused nonReentrant {
        if (orderId == bytes32(0)) revert InvalidAmount();
        if (payer == address(0)) revert InvalidAddress();
        if (amountUsdt == 0) revert InvalidAmount();
        if (authorizations[orderId].status != AuthStatus.None) revert OrderAlreadyExists(orderId);

        MerchantConfig storage m = merchants[merchantId];
        if (!m.active || m.settlementRecipient == address(0)) revert MerchantInactive(merchantId);

        uint16 bps = m.feeBps > 0 ? m.feeBps : defaultMerchantFeeBps;
        uint256 feeAmount = (amountUsdt * bps) / BPS_DENOMINATOR;

        usdtToken.safeTransferFrom(payer, address(this), amountUsdt);

        authorizations[orderId] = AuthorizationRecord({
            payer: payer,
            merchantId: merchantId,
            amountUsdt: amountUsdt,
            feeAmount: feeAmount,
            lockedDotoCashback: 0,
            createdAt: uint48(block.timestamp),
            status: AuthStatus.Authorized
        });

        emit PaymentAuthorized(orderId, payer, merchantId, amountUsdt, feeAmount);
    }

    /**
     * @notice Phase 2A of settlement: finalizes Shetab bridge settlement and queues 48h-locked DOTO cashback.
     */
    function capturePayment(
        bytes32 orderId,
        bytes32 shetabRefHash
    ) external onlyRole(BRIDGE_OPERATOR_ROLE) whenNotPaused nonReentrant {
        AuthorizationRecord storage auth = authorizations[orderId];
        if (auth.status != AuthStatus.Authorized) revert OrderNotAuthorized(orderId);

        MerchantConfig storage m = merchants[auth.merchantId];
        auth.status = AuthStatus.Captured;

        uint256 merchantPayout = auth.amountUsdt - auth.feeAmount;
        if (merchantPayout > 0) {
            usdtToken.safeTransfer(m.settlementRecipient, merchantPayout);
        }
        if (auth.feeAmount > 0) {
            usdtToken.safeTransfer(protocolFeeVault, auth.feeAmount);
        }

        uint256 cashbackDoto = _accrueLockedCashback(auth.payer, auth.amountUsdt);
        auth.lockedDotoCashback = cashbackDoto;
        uint48 unlockTime = uint48(block.timestamp) + CASHBACK_LOCK_DURATION;

        emit PaymentCaptured(orderId, shetabRefHash, merchantPayout, cashbackDoto, unlockTime);
    }

    /**
     * @notice Phase 2B of settlement: voids an authorized order and refunds USDT to the payer.
     */
    function voidPayment(bytes32 orderId) external onlyRole(BRIDGE_OPERATOR_ROLE) nonReentrant {
        AuthorizationRecord storage auth = authorizations[orderId];
        if (auth.status != AuthStatus.Authorized) revert OrderNotAuthorized(orderId);

        auth.status = AuthStatus.Voided;
        usdtToken.safeTransfer(auth.payer, auth.amountUsdt);

        emit PaymentVoided(orderId, auth.payer, auth.amountUsdt);
    }

    /**
     * @notice Claims all DOTO cashback entries whose 48-hour lock period has elapsed.
     */
    function claimUnlockedCashback() external nonReentrant returns (uint256 totalClaimed) {
        CashbackEntry[] storage entries = _userCashbackEntries[msg.sender];
        uint256 len = entries.length;
        uint48 earliestLocked = 0;

        for (uint256 i = 0; i < len; ++i) {
            CashbackEntry storage e = entries[i];
            if (!e.claimed && e.amountDoto > 0) {
                if (block.timestamp >= e.unlockTime) {
                    e.claimed = true;
                    totalClaimed += e.amountDoto;
                } else if (earliestLocked == 0 || e.unlockTime < earliestLocked) {
                    earliestLocked = e.unlockTime;
                }
            }
        }

        if (totalClaimed == 0 && earliestLocked > 0) {
            revert CashbackNotUnlocked(earliestLocked);
        }

        if (totalClaimed > 0) {
            dotoToken.safeTransferFrom(bridgeLiquidityPool, msg.sender, totalClaimed);
            emit CashbackClaimed(msg.sender, totalClaimed);
        }
    }

    function getCashbackCount(address account) external view returns (uint256) {
        return _userCashbackEntries[account].length;
    }

    function getCashbackEntry(address account, uint256 index)
        external
        view
        returns (uint256 amountDoto, uint48 unlockTime, bool claimed)
    {
        CashbackEntry storage e = _userCashbackEntries[account][index];
        return (e.amountDoto, e.unlockTime, e.claimed);
    }

    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function _accrueLockedCashback(address payer, uint256 amountUsdt) internal returns (uint256 dotoReward) {
        uint8 tier = address(complianceRegistry) != address(0)
            ? complianceRegistry.getActiveTier(payer)
            : 1;
        if (tier > 3) tier = 3;

        uint16 cbBps = tierCashbackBps[tier];
        uint256 monthlyCapUsd = tierMonthlyCashbackCapUsd[tier];
        if (cbBps == 0 || monthlyCapUsd == 0) return 0;

        MonthlyCashbackTracker storage tracker = _monthlyCashback[payer];
        if (block.timestamp >= uint256(tracker.windowStart) + 30 days) {
            tracker.windowStart = uint48(block.timestamp);
            tracker.earnedUsdEquivalent = 0;
        }

        uint256 rawUsdCashback = (amountUsdt * cbBps) / BPS_DENOMINATOR;
        if (tracker.earnedUsdEquivalent >= monthlyCapUsd) return 0;

        uint256 remainingCapUsd = monthlyCapUsd - tracker.earnedUsdEquivalent;
        uint256 allowedUsdCashback = rawUsdCashback > remainingCapUsd ? remainingCapUsd : rawUsdCashback;

        tracker.earnedUsdEquivalent += allowedUsdCashback;
        dotoReward = (allowedUsdCashback * dotoPerUsdtRate) / 1e6;

        if (dotoReward > 0) {
            _userCashbackEntries[payer].push(
                CashbackEntry({
                    amountDoto: dotoReward,
                    unlockTime: uint48(block.timestamp) + CASHBACK_LOCK_DURATION,
                    claimed: false
                })
            );
        }
    }

    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyRole(UPGRADER_ROLE)
    {}

    uint256[40] private __gap;
}