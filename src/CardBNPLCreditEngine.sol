// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

interface IBNPLComplianceReader {
    function getActiveTier(address account) external view returns (uint8);
}

/**
 * @title CardBNPLCreditEngine
 * @author Parsa Abolhasani Rad (Aervynx Ecosystem)
 * @notice UUPS Buy-Now-Pay-Later (BNPL) installment engine for AERVYNX.One cards.
 *         Supports Genesis Credit-Tier NFT escrow locks, DOTO collateral credit lines,
 *         0%-interest POS installments, instant merchant payout, automatic RWA fleet yield
 *         repayment hooks, 5-day grace periods, and partial default liquidation.
 */
contract CardBNPLCreditEngine is
    Initializable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    bytes32 public constant CREDIT_ADMIN_ROLE = keccak256("CREDIT_ADMIN_ROLE");
    bytes32 public constant KEEPER_ROLE = keccak256("KEEPER_ROLE");
    bytes32 public constant LIQUIDATOR_ROLE = keccak256("LIQUIDATOR_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint48 public constant INSTALLMENT_INTERVAL = 30 days;
    uint48 public constant GRACE_PERIOD = 5 days;
    uint48 public constant DEFAULT_THRESHOLD = 30 days;
    uint16 public constant LATE_FEE_BPS = 200; // 2% flat late fee per overdue installment
    uint16 public constant LIQUIDATION_PENALTY_BPS = 500; // 5% liquidation fee

    enum InstallmentPlan {
        PLAN_3M,
        PLAN_6M,
        PLAN_12M
    }

    enum LoanStatus {
        None,
        Active,
        Repaid,
        Liquidated
    }

    struct CollateralVault {
        uint256 stakedDoto;
        uint256 lockedGenesisNftId;
        bool hasGenesisNft;
        uint256 activePrincipalDebt;
    }

    struct BNPLLoan {
        address borrower;
        address merchantRecipient;
        bytes32 orderId;
        InstallmentPlan plan;
        uint8 totalInstallments;
        uint8 paidInstallments;
        uint256 totalOrderAmount;
        uint256 downPaymentPaid;
        uint256 financedPrincipal;
        uint256 installmentAmount;
        uint256 remainingBalance;
        uint48 nextDueDate;
        LoanStatus status;
    }

    struct OriginationDraft {
        address borrower;
        address merchantRecipient;
        bytes32 orderId;
        InstallmentPlan plan;
        uint8 installments;
        uint256 totalOrderAmount;
        uint256 downPayment;
        uint256 principal;
        uint256 installmentAmount;
        uint256 normalizedTotal;
    }

    IERC20 public usdtToken;
    IERC20 public dotoToken;
    IERC721 public genesisCreditNft;
    IBNPLComplianceReader public complianceRegistry;
    address public liquidityPool;
    address public defaultRecoveryVault;

    /// @notice DOTO price in 6-decimal USDT scaled by 1e18 (e.g. 0.50 USDT = 0.5e6 * 1e18)
    uint256 public dotoPriceUsdtScaled;
    /// @notice Base credit line granted per locked Genesis Credit-Tier NFT (6-decimal USDT)
    uint256 public genesisNftCreditLineUsdt;

    uint16 public tier2MaxLtvBps; // 4000 = 40%
    uint16 public tier3MaxLtvBps; // 6000 = 60%
    uint16 public plan6mFeeBps; // 400 = 4% (0% if Genesis NFT locked)
    uint16 public plan12mFeeBps; // 900 = 9% (0% if Genesis NFT locked)

    uint256 public nextLoanId;
    mapping(address => CollateralVault) public vaults;
    mapping(uint256 => BNPLLoan) public loans;
    mapping(address => uint256[]) private _borrowerLoanIds;

    event DotoCollateralDeposited(address indexed account, uint256 amountDoto);
    event DotoCollateralWithdrawn(address indexed account, uint256 amountDoto);
    event GenesisNftLocked(address indexed account, uint256 indexed tokenId);
    event GenesisNftUnlocked(address indexed account, uint256 indexed tokenId);
    event BNPLLoanOriginated(
        uint256 indexed loanId,
        address indexed borrower,
        bytes32 indexed orderId,
        uint256 financedPrincipal,
        uint256 installmentAmount
    );
    event InstallmentRepaid(
        uint256 indexed loanId,
        address indexed borrower,
        uint8 installmentNumber,
        uint256 amountPaid,
        uint256 lateFeePaid,
        bool viaRwaAutoSweep
    );
    event LoanLiquidated(
        uint256 indexed loanId,
        address indexed borrower,
        uint256 debtRecoveredUsdt,
        uint256 dotoSeized,
        bool nftSeized
    );

    error InvalidAddress();
    error InvalidAmount();
    error InvalidPlanForTier(uint8 tier, InstallmentPlan plan);
    error InsufficientCreditLimit(uint256 requested, uint256 available);
    error ActiveDebtExists(uint256 remainingDebt);
    error GenesisNftAlreadyLocked();
    error NoGenesisNftLocked();
    error LoanNotActive(uint256 loanId);
    error LoanHasOverdueInstallment(uint256 loanId);
    error DefaultThresholdNotReached(uint48 overdueSince);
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
        address _genesisCreditNft,
        address _complianceRegistry,
        address _liquidityPool,
        address _defaultRecoveryVault,
        uint256 _dotoPriceUsdtScaled,
        uint256 _genesisNftCreditLineUsdt
    ) public initializer {
        if (
            admin == address(0) ||
            _usdtToken == address(0) ||
            _dotoToken == address(0) ||
            _liquidityPool == address(0) ||
            _defaultRecoveryVault == address(0)
        ) revert InvalidAddress();
        if (_dotoPriceUsdtScaled == 0) revert InvalidAmount();

        __AccessControl_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(CREDIT_ADMIN_ROLE, admin);
        _grantRole(KEEPER_ROLE, admin);
        _grantRole(LIQUIDATOR_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);

        usdtToken = IERC20(_usdtToken);
        dotoToken = IERC20(_dotoToken);
        genesisCreditNft = IERC721(_genesisCreditNft);
        complianceRegistry = IBNPLComplianceReader(_complianceRegistry);
        liquidityPool = _liquidityPool;
        defaultRecoveryVault = _defaultRecoveryVault;

        dotoPriceUsdtScaled = _dotoPriceUsdtScaled;
        genesisNftCreditLineUsdt = _genesisNftCreditLineUsdt == 0
            ? 2_500_000_000
            : _genesisNftCreditLineUsdt;

        tier2MaxLtvBps = 4000;
        tier3MaxLtvBps = 6000;
        plan6mFeeBps = 400;
        plan12mFeeBps = 900;
        _reentrancyStatus = 1;
    }

    /**
     * @notice Stakes DOTO tokens as collateral to expand the card's BNPL credit limit.
     */
    function depositDotoCollateral(uint256 amountDoto) external whenNotPaused nonReentrant {
        if (amountDoto == 0) revert InvalidAmount();
        dotoToken.safeTransferFrom(msg.sender, address(this), amountDoto);
        vaults[msg.sender].stakedDoto += amountDoto;
        emit DotoCollateralDeposited(msg.sender, amountDoto);
    }

    /**
     * @notice Withdraws excess DOTO collateral as long as remaining credit covers active debt.
     */
    function withdrawDotoCollateral(uint256 amountDoto) external nonReentrant {
        if (amountDoto == 0) revert InvalidAmount();
        CollateralVault storage v = vaults[msg.sender];
        if (amountDoto > v.stakedDoto) revert InvalidAmount();

        v.stakedDoto -= amountDoto;
        if (maxCreditLimitUsdt(msg.sender) < v.activePrincipalDebt) {
            revert ActiveDebtExists(v.activePrincipalDebt);
        }

        dotoToken.safeTransfer(msg.sender, amountDoto);
        emit DotoCollateralWithdrawn(msg.sender, amountDoto);
    }

    /**
     * @notice Escrows a Genesis Credit-Tier NFT to unlock 0%-interest BNPL tiers and base credit.
     */
    function lockGenesisNft(uint256 tokenId) external whenNotPaused nonReentrant {
        if (address(genesisCreditNft) == address(0)) revert InvalidAddress();
        CollateralVault storage v = vaults[msg.sender];
        if (v.hasGenesisNft) revert GenesisNftAlreadyLocked();

        genesisCreditNft.transferFrom(msg.sender, address(this), tokenId);
        v.hasGenesisNft = true;
        v.lockedGenesisNftId = tokenId;

        emit GenesisNftLocked(msg.sender, tokenId);
    }

    /**
     * @notice Releases the locked Genesis Credit-Tier NFT once active BNPL debt reaches zero.
     */
    function unlockGenesisNft() external nonReentrant {
        CollateralVault storage v = vaults[msg.sender];
        if (!v.hasGenesisNft) revert NoGenesisNftLocked();
        if (v.activePrincipalDebt > 0) revert ActiveDebtExists(v.activePrincipalDebt);

        uint256 tokenId = v.lockedGenesisNftId;
        v.hasGenesisNft = false;
        v.lockedGenesisNftId = 0;

        genesisCreditNft.transferFrom(address(this), msg.sender, tokenId);
        emit GenesisNftUnlocked(msg.sender, tokenId);
    }

    /**
     * @notice Originates a POS BNPL purchase with immediate merchant payout and scheduled installments.
     */
    function originatePosInstallment(
        address borrower,
        address merchantRecipient,
        bytes32 orderId,
        uint256 totalOrderAmount,
        InstallmentPlan plan
    ) external whenNotPaused nonReentrant returns (uint256 loanId) {
        if (borrower == address(0) || merchantRecipient == address(0)) revert InvalidAddress();
        if (totalOrderAmount == 0 || orderId == bytes32(0)) revert InvalidAmount();

        uint8 tier = _effectiveCreditTier(borrower);
        if (tier < 2 || (plan == InstallmentPlan.PLAN_12M && tier < 3)) {
            revert InvalidPlanForTier(tier, plan);
        }

        _assertNoOverdueLoans(borrower);

        OriginationDraft memory draft = _buildOriginationDraft(
            borrower,
            merchantRecipient,
            orderId,
            totalOrderAmount,
            plan
        );

        _disburseOriginationFunds(draft);
        loanId = _createLoanRecord(draft);
    }

    /**
     * @notice Repays the next due installment manually from the caller's wallet.
     */
    function repayNextInstallment(uint256 loanId) external whenNotPaused nonReentrant {
        _processInstallmentRepayment(loanId, msg.sender, false);
    }

    /**
     * @notice Automated RWA yield repayment hook for overdue or scheduled installments.
     */
    function autoRepayFromRwaYield(uint256 loanId)
        external
        onlyRole(KEEPER_ROLE)
        whenNotPaused
        nonReentrant
    {
        BNPLLoan storage loan = loans[loanId];
        if (loan.status != LoanStatus.Active) revert LoanNotActive(loanId);
        _processInstallmentRepayment(loanId, loan.borrower, true);
    }

    /**
     * @notice Partially liquidates collateral for loans overdue beyond DEFAULT_THRESHOLD (30 days).
     */
    function liquidateDefaultedLoan(uint256 loanId)
        external
        onlyRole(LIQUIDATOR_ROLE)
        nonReentrant
    {
        BNPLLoan storage loan = loans[loanId];
        if (loan.status != LoanStatus.Active) revert LoanNotActive(loanId);
        if (block.timestamp <= uint256(loan.nextDueDate) + DEFAULT_THRESHOLD) {
            revert DefaultThresholdNotReached(loan.nextDueDate);
        }

        address borrower = loan.borrower;
        CollateralVault storage v = vaults[borrower];

        uint256 lateFee = (loan.installmentAmount * LATE_FEE_BPS) / BPS_DENOMINATOR;
        uint256 totalOwedUsdt = loan.remainingBalance + lateFee;
        uint256 seizeTargetUsdt = totalOwedUsdt +
            ((totalOwedUsdt * LIQUIDATION_PENALTY_BPS) / BPS_DENOMINATOR);

        uint256 dotoNeeded = (seizeTargetUsdt * 1e18) / dotoPriceUsdtScaled;
        uint256 dotoSeized = dotoNeeded > v.stakedDoto ? v.stakedDoto : dotoNeeded;

        v.stakedDoto -= dotoSeized;
        v.activePrincipalDebt = v.activePrincipalDebt >= loan.financedPrincipal
            ? v.activePrincipalDebt - loan.financedPrincipal
            : 0;

        loan.remainingBalance = 0;
        loan.status = LoanStatus.Liquidated;

        if (dotoSeized > 0) {
            dotoToken.safeTransfer(defaultRecoveryVault, dotoSeized);
        }

        bool nftSeized = false;
        if (v.hasGenesisNft && dotoSeized < dotoNeeded) {
            uint256 tokenId = v.lockedGenesisNftId;
            v.hasGenesisNft = false;
            v.lockedGenesisNftId = 0;
            nftSeized = true;
            genesisCreditNft.transferFrom(address(this), defaultRecoveryVault, tokenId);
        }

        emit LoanLiquidated(loanId, borrower, totalOwedUsdt, dotoSeized, nftSeized);
    }

    function maxCreditLimitUsdt(address account) public view returns (uint256) {
        CollateralVault storage v = vaults[account];
        uint8 tier = _effectiveCreditTier(account);
        if (tier < 2) return 0;

        uint256 dotoValueUsdt = (v.stakedDoto * dotoPriceUsdtScaled) / 1e18;
        uint16 ltvBps = tier >= 3 ? tier3MaxLtvBps : tier2MaxLtvBps;
        uint256 dotoCredit = (dotoValueUsdt * ltvBps) / BPS_DENOMINATOR;
        uint256 nftCredit = v.hasGenesisNft ? genesisNftCreditLineUsdt : 0;

        return dotoCredit + nftCredit;
    }

    function availableCreditUsdt(address account) public view returns (uint256) {
        uint256 maxLimit = maxCreditLimitUsdt(account);
        uint256 activeDebt = vaults[account].activePrincipalDebt;
        return maxLimit > activeDebt ? maxLimit - activeDebt : 0;
    }

    function getBorrowerLoanIds(address borrower) external view returns (uint256[] memory) {
        return _borrowerLoanIds[borrower];
    }

    function updatePricingAndLimits(
        uint256 _dotoPriceUsdtScaled,
        uint256 _genesisNftCreditLineUsdt,
        uint16 _tier2MaxLtvBps,
        uint16 _tier3MaxLtvBps
    ) external onlyRole(CREDIT_ADMIN_ROLE) {
        if (_dotoPriceUsdtScaled == 0) revert InvalidAmount();
        dotoPriceUsdtScaled = _dotoPriceUsdtScaled;
        genesisNftCreditLineUsdt = _genesisNftCreditLineUsdt;
        tier2MaxLtvBps = _tier2MaxLtvBps;
        tier3MaxLtvBps = _tier3MaxLtvBps;
    }

    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function _buildOriginationDraft(
        address borrower,
        address merchantRecipient,
        bytes32 orderId,
        uint256 totalOrderAmount,
        InstallmentPlan plan
    ) internal view returns (OriginationDraft memory draft) {
        (uint8 count, uint16 downBps, uint16 feeBps) = _planTerms(
            plan,
            vaults[borrower].hasGenesisNft
        );

        uint256 downPayment = (totalOrderAmount * downBps) / BPS_DENOMINATOR;
        uint256 principal = totalOrderAmount - downPayment;

        uint256 availCredit = availableCreditUsdt(borrower);
        if (principal > availCredit) {
            revert InsufficientCreditLimit(principal, availCredit);
        }

        uint256 financedTotal = principal + ((principal * feeBps) / BPS_DENOMINATOR);
        uint256 perInstallment = (financedTotal + count - 1) / count;

        draft = OriginationDraft({
            borrower: borrower,
            merchantRecipient: merchantRecipient,
            orderId: orderId,
            plan: plan,
            installments: count,
            totalOrderAmount: totalOrderAmount,
            downPayment: downPayment,
            principal: principal,
            installmentAmount: perInstallment,
            normalizedTotal: perInstallment * count
        });
    }

    function _disburseOriginationFunds(OriginationDraft memory draft) internal {
        if (draft.downPayment > 0) {
            usdtToken.safeTransferFrom(draft.borrower, draft.merchantRecipient, draft.downPayment);
        }
        if (draft.principal > 0) {
            usdtToken.safeTransferFrom(liquidityPool, draft.merchantRecipient, draft.principal);
        }
        vaults[draft.borrower].activePrincipalDebt += draft.principal;
    }

    function _createLoanRecord(OriginationDraft memory draft) internal returns (uint256 loanId) {
        unchecked {
            loanId = ++nextLoanId;
        }

        _writeLoanStorage(loanId, draft);
        _borrowerLoanIds[draft.borrower].push(loanId);

        _emitLoanOriginated(
            loanId,
            draft.borrower,
            draft.orderId,
            draft.principal,
            draft.installmentAmount
        );
    }

    function _writeLoanStorage(uint256 loanId, OriginationDraft memory draft) internal {
        BNPLLoan storage loan = loans[loanId];
        loan.borrower = draft.borrower;
        loan.merchantRecipient = draft.merchantRecipient;
        loan.orderId = draft.orderId;
        loan.plan = draft.plan;
        loan.totalInstallments = draft.installments;
        loan.paidInstallments = 0;
        loan.totalOrderAmount = draft.totalOrderAmount;
        loan.downPaymentPaid = draft.downPayment;
        loan.financedPrincipal = draft.principal;
        loan.installmentAmount = draft.installmentAmount;
        loan.remainingBalance = draft.normalizedTotal;
        loan.nextDueDate = uint48(block.timestamp) + INSTALLMENT_INTERVAL;
        loan.status = LoanStatus.Active;
    }

    function _emitLoanOriginated(
        uint256 loanId,
        address borrower,
        bytes32 orderId,
        uint256 principal,
        uint256 installmentAmount
    ) internal {
        emit BNPLLoanOriginated(loanId, borrower, orderId, principal, installmentAmount);
    }

    function _processInstallmentRepayment(
        uint256 loanId,
        address payerAccount,
        bool viaRwaAutoSweep
    ) internal {
        BNPLLoan storage loan = loans[loanId];
        if (loan.status != LoanStatus.Active) revert LoanNotActive(loanId);

        uint256 dueAmount = loan.installmentAmount;
        if (dueAmount > loan.remainingBalance) {
            dueAmount = loan.remainingBalance;
        }

        uint256 lateFee = block.timestamp > uint256(loan.nextDueDate) + GRACE_PERIOD
            ? (dueAmount * LATE_FEE_BPS) / BPS_DENOMINATOR
            : 0;

        usdtToken.safeTransferFrom(payerAccount, liquidityPool, dueAmount + lateFee);

        loan.remainingBalance -= dueAmount;
        unchecked {
            loan.paidInstallments += 1;
        }

        uint256 principalSlice = loan.financedPrincipal / loan.totalInstallments;
        CollateralVault storage v = vaults[loan.borrower];

        if (loan.remainingBalance == 0 || loan.paidInstallments >= loan.totalInstallments) {
            loan.status = LoanStatus.Repaid;
            uint256 priorReleased = principalSlice * (loan.paidInstallments - 1);
            uint256 finalSlice = loan.financedPrincipal > priorReleased
                ? loan.financedPrincipal - priorReleased
                : 0;
            v.activePrincipalDebt = v.activePrincipalDebt > finalSlice
                ? v.activePrincipalDebt - finalSlice
                : 0;
        } else {
            loan.nextDueDate += INSTALLMENT_INTERVAL;
            v.activePrincipalDebt = v.activePrincipalDebt > principalSlice
                ? v.activePrincipalDebt - principalSlice
                : 0;
        }

        emit InstallmentRepaid(
            loanId,
            loan.borrower,
            loan.paidInstallments,
            dueAmount,
            lateFee,
            viaRwaAutoSweep
        );
    }

    function _effectiveCreditTier(address account) internal view returns (uint8) {
        uint8 kycTier = address(complianceRegistry) != address(0)
            ? complianceRegistry.getActiveTier(account)
            : 2;
        if (vaults[account].hasGenesisNft && kycTier >= 1 && kycTier < 3) {
            return 3;
        }
        return kycTier;
    }

    function _planTerms(InstallmentPlan plan, bool hasGenesisNft)
        internal
        view
        returns (uint8 count, uint16 downBps, uint16 feeBps)
    {
        if (plan == InstallmentPlan.PLAN_3M) {
            return (3, 2500, 0);
        }
        if (plan == InstallmentPlan.PLAN_6M) {
            return (6, 2000, hasGenesisNft ? 0 : plan6mFeeBps);
        }
        return (12, 2000, hasGenesisNft ? 0 : plan12mFeeBps);
    }

    function _assertNoOverdueLoans(address borrower) internal view {
        uint256[] storage ids = _borrowerLoanIds[borrower];
        uint256 len = ids.length;
        for (uint256 i = 0; i < len; ++i) {
            BNPLLoan storage l = loans[ids[i]];
            if (
                l.status == LoanStatus.Active &&-++++++++++++++++++++++++
                ++++++++++++++++
                block.timestamp > uint256(l.nextDueDate) + GRACE_PERIOD
            ) {
                revert LoanHasOverdueInstallment(ids[i]);
            }
        }
    }

    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyRole(UPGRADER_ROLE)
    {}

    uint256[38] private __gap;
}