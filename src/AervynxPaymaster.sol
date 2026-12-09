// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IPaymasterCompliance {
    function getActiveTier(address account) external view returns (uint8);
}

interface IDotoStakeReader {
    function stakedDotoOf(address account) external view returns (uint256);
}

/**
 * @title AervynxPaymaster
 * @author Parsa Abolhasani Rad (Aervynx Ecosystem)
 * @notice UUPS gas sponsorship and micro-fee paymaster for AERVYNX.One smart card accounts.
 *         Subsidizes gas for DOTO stakers / higher zk-DID tiers and enforces daily anti-griefing quotas.
 */
contract AervynxPaymaster is
    Initializable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    bytes32 public constant SPONSOR_MANAGER_ROLE = keccak256("SPONSOR_MANAGER_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    uint256 public constant BPS_DENOMINATOR = 10_000;
    uint256 public constant SIG_VALIDATION_SUCCESS = 0;

    struct AccountGasUsage {
        uint48 windowStart;
        uint256 gasUsedInWindow;
    }

    IERC20 public dotoToken;
    IPaymasterCompliance public complianceRegistry;
    IDotoStakeReader public stakeReader;
    address public entryPoint;
    address public feeTreasury;

    uint256 public minStakeForFullSubsidy;
    uint256 public defaultDailyGasQuota;
    uint256 public microFeePerTxDoto;
    uint16 public tier2SubsidyBps;
    uint16 public tier3SubsidyBps;

    mapping(address => AccountGasUsage) private _gasUsage;
    mapping(address => uint256) public customDailyGasQuota;
    mapping(address => bool) public whitelistedSponsorAccounts;

    event PaymasterDeposited(address indexed sender, uint256 amount);
    event GasSponsored(
        address indexed account,
        uint256 actualGasCost,
        uint256 subsidizedAmount,
        uint256 dotoFeeCharged
    );
    event SubsidyPolicyUpdated(
        uint256 minStakeForFullSubsidy,
        uint256 defaultDailyGasQuota,
        uint256 microFeePerTxDoto,
        uint16 tier2SubsidyBps,
        uint16 tier3SubsidyBps
    );
    event WhitelistedAccountUpdated(address indexed account, bool allowed);

    error InvalidAddress();
    error InvalidBps(uint16 bps);
    error UnauthorizedCaller();
    error DailyGasQuotaExceeded(address account, uint256 requested, uint256 remaining);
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

    receive() external payable {
        emit PaymasterDeposited(msg.sender, msg.value);
    }

    function initialize(
        address admin,
        address _entryPoint,
        address _dotoToken,
        address _complianceRegistry,
        address _stakeReader,
        address _feeTreasury,
        uint256 _minStakeForFullSubsidy,
        uint256 _defaultDailyGasQuota,
        uint256 _microFeePerTxDoto
    ) public initializer {
        if (
            admin == address(0) ||
            _dotoToken == address(0) ||
            _feeTreasury == address(0)
        ) revert InvalidAddress();

        __AccessControl_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(SPONSOR_MANAGER_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);

        entryPoint = _entryPoint;
        dotoToken = IERC20(_dotoToken);
        complianceRegistry = IPaymasterCompliance(_complianceRegistry);
        stakeReader = IDotoStakeReader(_stakeReader);
        feeTreasury = _feeTreasury;

        minStakeForFullSubsidy = _minStakeForFullSubsidy;
        defaultDailyGasQuota = _defaultDailyGasQuota == 0 ? 2_000_000 : _defaultDailyGasQuota;
        microFeePerTxDoto = _microFeePerTxDoto;
        tier2SubsidyBps = 7500;
        tier3SubsidyBps = 10_000;
        _reentrancyStatus = 1;
    }

    function setSubsidyPolicy(
        uint256 _minStakeForFullSubsidy,
        uint256 _defaultDailyGasQuota,
        uint256 _microFeePerTxDoto,
        uint16 _tier2SubsidyBps,
        uint16 _tier3SubsidyBps
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_tier2SubsidyBps > BPS_DENOMINATOR || _tier3SubsidyBps > BPS_DENOMINATOR) {
            revert InvalidBps(_tier2SubsidyBps > BPS_DENOMINATOR ? _tier2SubsidyBps : _tier3SubsidyBps);
        }
        if (_defaultDailyGasQuota == 0) revert InvalidAddress();

        minStakeForFullSubsidy = _minStakeForFullSubsidy;
        defaultDailyGasQuota = _defaultDailyGasQuota;
        microFeePerTxDoto = _microFeePerTxDoto;
        tier2SubsidyBps = _tier2SubsidyBps;
        tier3SubsidyBps = _tier3SubsidyBps;

        emit SubsidyPolicyUpdated(
            _minStakeForFullSubsidy,
            _defaultDailyGasQuota,
            _microFeePerTxDoto,
            _tier2SubsidyBps,
            _tier3SubsidyBps
        );
    }

    function setAccountGasQuota(address account, uint256 quota) external onlyRole(SPONSOR_MANAGER_ROLE) {
        if (account == address(0)) revert InvalidAddress();
        customDailyGasQuota[account] = quota;
    }

    function setWhitelistedAccount(address account, bool allowed) external onlyRole(SPONSOR_MANAGER_ROLE) {
        if (account == address(0)) revert InvalidAddress();
        whitelistedSponsorAccounts[account] = allowed;
        emit WhitelistedAccountUpdated(account, allowed);
    }

    function effectiveDailyQuota(address account) public view returns (uint256) {
        uint256 custom = customDailyGasQuota[account];
        return custom > 0 ? custom : defaultDailyGasQuota;
    }

    function subsidyBpsForAccount(address account) public view returns (uint16) {
        if (whitelistedSponsorAccounts[account]) return uint16(BPS_DENOMINATOR);

        if (address(stakeReader) != address(0) && minStakeForFullSubsidy > 0) {
            if (stakeReader.stakedDotoOf(account) >= minStakeForFullSubsidy) {
                return uint16(BPS_DENOMINATOR);
            }
        }

        if (address(complianceRegistry) != address(0)) {
            uint8 tier = complianceRegistry.getActiveTier(account);
            if (tier >= 3) return tier3SubsidyBps;
            if (tier == 2) return tier2SubsidyBps;
        }

        return 0;
    }

    /**
     * @notice ERC-4337 Paymaster validation hook checking quota and native ETH deposit balance.
     */
    function validatePaymasterUserOp(
        address sender,
        uint256 maxCost,
        uint256 gasLimitUnits
    ) external view whenNotPaused returns (bytes memory context, uint256 validationData) {
        if (msg.sender != entryPoint) revert UnauthorizedCaller();
        _checkDailyQuota(sender, gasLimitUnits);
        if (address(this).balance < maxCost) revert InvalidAddress();

        return (abi.encode(sender, gasLimitUnits), SIG_VALIDATION_SUCCESS);
    }

    /**
     * @notice Post-operation gas sponsorship and optional DOTO micro-fee collection.
     */
    function postOp(
        bytes calldata context,
        uint256 actualGasCost,
        address feePayer
    ) external nonReentrant {
        if (msg.sender != entryPoint && !hasRole(SPONSOR_MANAGER_ROLE, msg.sender)) {
            revert UnauthorizedCaller();
        }

        (address account, uint256 gasUnits) = abi.decode(context, (address, uint256));
        _consumeQuota(account, gasUnits);

        uint16 bps = subsidyBpsForAccount(account);
        uint256 subsidized = (actualGasCost * bps) / BPS_DENOMINATOR;
        uint256 dotoCharged = 0;

        if (bps < BPS_DENOMINATOR && microFeePerTxDoto > 0 && feePayer != address(0)) {
            uint256 avail = dotoToken.balanceOf(feePayer);
            dotoCharged = avail < microFeePerTxDoto ? avail : microFeePerTxDoto;
            if (dotoCharged > 0) {
                dotoToken.safeTransferFrom(feePayer, feeTreasury, dotoCharged);
            }
        }

        if (subsidized > 0 && address(this).balance >= subsidized && account != address(0)) {
            (bool ok, ) = payable(account).call{value: subsidized}("");
            (ok);
        }

        emit GasSponsored(account, actualGasCost, subsidized, dotoCharged);
    }

    function withdrawNative(address payable to, uint256 amount)
        external
        onlyRole(DEFAULT_ADMIN_ROLE)
        nonReentrant
    {
        if (to == address(0)) revert InvalidAddress();
        (bool ok, ) = to.call{value: amount}("");
        require(ok, "Native transfer failed");
    }

    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function _checkDailyQuota(address account, uint256 gasUnits) internal view {
        AccountGasUsage storage u = _gasUsage[account];
        uint256 used = block.timestamp >= uint256(u.windowStart) + 1 days ? 0 : u.gasUsedInWindow;
        uint256 quota = effectiveDailyQuota(account);
        if (used + gasUnits > quota) {
            revert DailyGasQuotaExceeded(account, gasUnits, quota > used ? quota - used : 0);
        }
    }

    function _consumeQuota(address account, uint256 gasUnits) internal {
        AccountGasUsage storage u = _gasUsage[account];
        if (block.timestamp >= uint256(u.windowStart) + 1 days) {
            u.windowStart = uint48(block.timestamp);
            u.gasUsedInWindow = 0;
        }
        uint256 quota = effectiveDailyQuota(account);
        if (u.gasUsedInWindow + gasUnits > quota) {
            revert DailyGasQuotaExceeded(
                account,
                gasUnits,
                quota > u.gasUsedInWindow ? quota - u.gasUsedInWindow : 0
            );
        }
        u.gasUsedInWindow += gasUnits;
    }

    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyRole(UPGRADER_ROLE)
    {}

    uint256[40] private __gap;
}