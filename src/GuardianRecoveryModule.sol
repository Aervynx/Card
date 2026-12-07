// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

interface ICardRecoveryTarget {
    function owner() external view returns (address);
    function freezeCard() external;
    function rotateCardSignerByRecovery(address newCardSigner) external;
}

/**
 * @title GuardianRecoveryModule
 * @author Parsa Abolhasani Rad (Aervynx Ecosystem)
 * @notice Seedless 3-of-5 guardian recovery module for AervynxOne_AA smart accounts.
 *         Enforces a 48-hour timelock, automatic card freeze upon initiation, owner veto
 *         protection, and safe EAL6+ card signer rotation without exposing private keys.
 */
contract GuardianRecoveryModule is
    Initializable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    UUPSUpgradeable
{
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    uint8 public constant MAX_GUARDIANS = 5;
    uint8 public constant DEFAULT_THRESHOLD = 3;
    uint48 public constant RECOVERY_TIMELOCK = 48 hours;
    uint48 public constant REQUEST_EXPIRY = 7 days;

    struct AccountRecoveryConfig {
        uint8 threshold;
        uint8 guardianCount;
        bool initialized;
        mapping(address => bool) isGuardian;
    }

    struct RecoveryRequest {
        address account;
        address proposedCardSigner;
        uint48 initiatedAt;
        uint48 executableAfter;
        uint48 expiresAt;
        uint8 approvalCount;
        bool executed;
        bool cancelled;
        mapping(address => bool) approvedBy;
    }

    uint256 public nextRequestId;
    mapping(address => AccountRecoveryConfig) private _configs;
    mapping(uint256 => RecoveryRequest) private _requests;
    mapping(address => uint256) public activeRequestId;

    event GuardiansConfigured(address indexed account, uint8 threshold, uint8 guardianCount);
    event RecoveryInitiated(
        uint256 indexed requestId,
        address indexed account,
        address indexed initiator,
        address proposedCardSigner,
        uint48 executableAfter
    );
    event RecoveryApproved(uint256 indexed requestId, address indexed guardian, uint8 approvalCount);
    event RecoveryExecuted(
        uint256 indexed requestId,
        address indexed account,
        address indexed newCardSigner
    );
    event RecoveryCancelled(uint256 indexed requestId, address indexed cancelledBy);

    error InvalidAddress();
    error InvalidGuardianConfig(uint8 threshold, uint8 count);
    error NotConfigured();
    error NotGuardian();
    error NotAccountOwner();
    error ActiveRequestExists(uint256 existingRequestId);
    error RequestNotActive();
    error AlreadyApproved();
    error ThresholdNotMet(uint8 currentApprovals, uint8 requiredThreshold);
    error TimelockNotElapsed(uint48 executableAfter);
    error RequestExpired(uint48 expiresAt);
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

    function initialize(address admin) public initializer {
        if (admin == address(0)) revert InvalidAddress();

        __AccessControl_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);
        _reentrancyStatus = 1;
    }

    /**
     * @notice Configures up to 5 guardians and recovery threshold (default 3-of-5) for a card account.
     * @dev Callable directly by the smart account or its owner.
     */
    function configureGuardians(
        address account,
        address[] calldata guardianList,
        uint8 threshold
    ) external whenNotPaused {
        if (account == address(0)) revert InvalidAddress();
        address accOwner = ICardRecoveryTarget(account).owner();
        if (msg.sender != account && msg.sender != accOwner) revert NotAccountOwner();

        uint256 len = guardianList.length;
        if (len == 0 || len > MAX_GUARDIANS || threshold == 0 || threshold > len) {
            revert InvalidGuardianConfig(threshold, uint8(len));
        }

        AccountRecoveryConfig storage cfg = _configs[account];
        cfg.threshold = threshold;
        cfg.initialized = true;

        uint8 added = 0;
        for (uint256 i = 0; i < len; ) {
            address g = guardianList[i];
            if (g == address(0)) revert InvalidAddress();
            if (!cfg.isGuardian[g]) {
                cfg.isGuardian[g] = true;
                unchecked {
                    ++added;
                }
            }
            unchecked {
                ++i;
            }
        }

        if (added < threshold) {
            revert InvalidGuardianConfig(threshold, added);
        }

        cfg.guardianCount = added;
        emit GuardiansConfigured(account, threshold, added);
    }

    /**
     * @notice Initiates a card signer recovery request, automatically freezing the smart account
     *         and starting the 48-hour timelock.
     */
    function initiateRecovery(
        address account,
        address proposedCardSigner
    ) external whenNotPaused nonReentrant returns (uint256 requestId) {
        if (account == address(0) || proposedCardSigner == address(0)) revert InvalidAddress();

        AccountRecoveryConfig storage cfg = _configs[account];
        if (!cfg.initialized) revert NotConfigured();
        if (!cfg.isGuardian[msg.sender]) revert NotGuardian();

        uint256 currentActive = activeRequestId[account];
        if (currentActive != 0) {
            RecoveryRequest storage prev = _requests[currentActive];
            if (!prev.executed && !prev.cancelled && block.timestamp <= prev.expiresAt) {
                revert ActiveRequestExists(currentActive);
            }
        }

        unchecked {
            requestId = ++nextRequestId;
        }

        uint48 nowTs = uint48(block.timestamp);
        uint48 execAfter = nowTs + RECOVERY_TIMELOCK;
        uint48 expAt = nowTs + REQUEST_EXPIRY;

        RecoveryRequest storage req = _requests[requestId];
        req.account = account;
        req.proposedCardSigner = proposedCardSigner;
        req.initiatedAt = nowTs;
        req.executableAfter = execAfter;
        req.expiresAt = expAt;
        req.approvalCount = 1;
        req.approvedBy[msg.sender] = true;

        activeRequestId[account] = requestId;

        // Immediately lock the card account to prevent further unauthorized taps during recovery
        ICardRecoveryTarget(account).freezeCard();

        emit RecoveryInitiated(requestId, account, msg.sender, proposedCardSigner, execAfter);
        emit RecoveryApproved(requestId, msg.sender, 1);
    }

    /**
     * @notice Records an additional guardian approval for an active recovery request.
     */
    function approveRecovery(uint256 requestId) external whenNotPaused {
        RecoveryRequest storage req = _requests[requestId];
        if (req.account == address(0) || req.executed || req.cancelled) revert RequestNotActive();
        if (block.timestamp > req.expiresAt) revert RequestExpired(req.expiresAt);

        AccountRecoveryConfig storage cfg = _configs[req.account];
        if (!cfg.isGuardian[msg.sender]) revert NotGuardian();
        if (req.approvedBy[msg.sender]) revert AlreadyApproved();

        req.approvedBy[msg.sender] = true;
        unchecked {
            req.approvalCount += 1;
        }

        emit RecoveryApproved(requestId, msg.sender, req.approvalCount);
    }

    /**
     * @notice Executes recovery after threshold approvals are reached and the 48-hour timelock passes.
     */
    function executeRecovery(uint256 requestId) external whenNotPaused nonReentrant {
        RecoveryRequest storage req = _requests[requestId];
        if (req.account == address(0) || req.executed || req.cancelled) revert RequestNotActive();
        if (block.timestamp > req.expiresAt) revert RequestExpired(req.expiresAt);
        if (block.timestamp < req.executableAfter) revert TimelockNotElapsed(req.executableAfter);

        AccountRecoveryConfig storage cfg = _configs[req.account];
        if (req.approvalCount < cfg.threshold) {
            revert ThresholdNotMet(req.approvalCount, cfg.threshold);
        }

        req.executed = true;
        if (activeRequestId[req.account] == requestId) {
            activeRequestId[req.account] = 0;
        }

        address targetAccount = req.account;
        address newSigner = req.proposedCardSigner;

        ICardRecoveryTarget(targetAccount).rotateCardSignerByRecovery(newSigner);

        emit RecoveryExecuted(requestId, targetAccount, newSigner);
    }

    /**
     * @notice Cancels an active recovery request. Callable by the account owner (veto right)
     *         or by the cancelling guardian.
     */
    function cancelRecovery(uint256 requestId) external {
        RecoveryRequest storage req = _requests[requestId];
        if (req.account == address(0) || req.executed || req.cancelled) revert RequestNotActive();

        address accOwner = ICardRecoveryTarget(req.account).owner();
        bool isInitiatorOrGuardian = _configs[req.account].isGuardian[msg.sender];
        if (msg.sender != accOwner && !isInitiatorOrGuardian) revert NotAccountOwner();

        req.cancelled = true;
        if (activeRequestId[req.account] == requestId) {
            activeRequestId[req.account] = 0;
        }

        emit RecoveryCancelled(requestId, msg.sender);
    }

    function isGuardian(address account, address guardian) external view returns (bool) {
        return _configs[account].isGuardian[guardian];
    }

    function getRecoveryConfig(address account)
        external
        view
        returns (uint8 threshold, uint8 guardianCount, bool initialized)
    {
        AccountRecoveryConfig storage cfg = _configs[account];
        return (cfg.threshold, cfg.guardianCount, cfg.initialized);
    }

    function getRecoveryRequest(uint256 requestId)
        external
        view
        returns (
            address account,
            address proposedCardSigner,
            uint48 initiatedAt,
            uint48 executableAfter,
            uint48 expiresAt,
            uint8 approvalCount,
            bool executed,
            bool cancelled
        )
    {
        RecoveryRequest storage req = _requests[requestId];
        return (
            req.account,
            req.proposedCardSigner,
            req.initiatedAt,
            req.executableAfter,
            req.expiresAt,
            req.approvalCount,
            req.executed,
            req.cancelled
        );
    }

    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyRole(UPGRADER_ROLE)
    {}

    uint256[43] private __gap;
}