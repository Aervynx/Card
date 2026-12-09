// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

interface IERC1271 {
    function isValidSignature(bytes32 hash, bytes memory signature) external view returns (bytes4 magicValue);
}

interface IComplianceCheck {
    function isCompliant(address account, uint8 minTier) external view returns (bool);
}

struct PackedUserOperation {
    address sender;
    uint256 nonce;
    bytes initCode;
    bytes callData;
    bytes32 accountGasLimits;
    uint256 preVerificationGas;
    bytes32 gasFees;
    bytes paymasterAndData;
    bytes signature;
}

/**
 * @title AervynxOne_AA
 * @author Parsa Abolhasani Rad (Aervynx Ecosystem)
 * @notice ERC-4337 & ERC-1271 UUPS Smart Account anchored to an EAL6+ NFC hardware card.
 *         Supports gasless POS Session Keys ($50 tap cap, rolling daily/monthly caps, velocity
 *         anti-relay guards), batch execution for zero-friction RWA yield sweeping, emergency
 *         card freeze, and guardian-driven signer rotation.
 */
contract AervynxOne_AA is Initializable, UUPSUpgradeable, IERC1271 {
    using ECDSA for bytes32;

    bytes4 internal constant ERC1271_MAGIC_VALUE = 0x1626ba7e;
    uint256 internal constant SIG_VALIDATION_SUCCESS = 0;
    uint256 internal constant SIG_VALIDATION_FAILED = 1;

    bytes32 private constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("AervynxOneCardAccount");
    bytes32 private constant VERSION_HASH = keccak256("1");

    bytes32 public constant RELAY_EXEC_TYPEHASH =
        keccak256(
            "RelayExecution(address target,uint256 value,bytes32 dataHash,uint256 spendAmount,uint256 nonce,uint256 deadline)"
        );

    struct Call {
        address target;
        uint256 value;
        bytes data;
    }

    struct SessionPolicy {
        bool active;
        uint48 validUntil;
        uint256 perTxTapLimit;
        uint256 dailyLimit;
        uint256 monthlyLimit;
        uint256 dailySpent;
        uint256 monthlySpent;
        uint48 dailyWindowStart;
        uint48 monthlyWindowStart;
        uint16 maxTapsPerWindow;
        uint16 windowTapCount;
        uint48 velocityWindowStart;
    }

    address public entryPoint;
    address public owner;
    address public cardSigner;
    address public recoveryModule;
    IComplianceCheck public complianceRegistry;

    bytes32 public cardUidHash;
    bool public frozen;
    uint256 public relayNonce;
    uint256 private _reentrancyStatus;

    SessionPolicy public sessionPolicy;

    mapping(address => bool) public approvedPosTargets;
    mapping(address => bool) public guardians;

    event AccountInitialized(address indexed owner, address indexed cardSigner, bytes32 indexed cardUidHash);
    event CardFrozen(address indexed triggeredBy);
    event CardUnfrozen(address indexed owner);
    event CardSignerRotated(address indexed oldSigner, address indexed newSigner);
    event OwnerTransferred(address indexed oldOwner, address indexed newOwner);
    event RecoveryModuleUpdated(address indexed oldModule, address indexed newModule);
    event GuardianUpdated(address indexed guardian, bool status);
    event ApprovedPosTargetUpdated(address indexed target, bool approved);
    event SessionPolicyConfigured(
        uint48 validUntil,
        uint256 perTxTapLimit,
        uint256 dailyLimit,
        uint256 monthlyLimit,
        uint16 maxTapsPerWindow
    );
    event SessionSpendRecorded(address indexed target, uint256 amount, uint256 dailySpent, uint256 monthlySpent);

    error InvalidAddress();
    error UnauthorizedCaller();
    error AccountIsFrozen();
    error SignatureExpired();
    error InvalidSignature();
    error SessionPolicyInactive();
    error TargetNotApprovedForSession(address target);
    error PerTxTapLimitExceeded(uint256 requested, uint256 limit);
    error DailySpendLimitExceeded(uint256 requested, uint256 remaining);
    error MonthlySpendLimitExceeded(uint256 requested, uint256 remaining);
    error VelocityRateLimitExceeded(uint16 maxTaps);
    error ComplianceCheckFailed();
    error ExecutionFailed(bytes returnData);
    error ReentrancyBlocked();

    modifier nonReentrant() {
        if (_reentrancyStatus == 2) revert ReentrancyBlocked();
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert UnauthorizedCaller();
        _;
    }

    modifier onlyEntryPointOrOwner() {
        if (msg.sender != entryPoint && msg.sender != owner) revert UnauthorizedCaller();
        _;
    }

    modifier whenNotFrozen() {
        if (frozen) revert AccountIsFrozen();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    receive() external payable {}

    /**
     * @notice Initializes the smart account for an EAL6+ hardware card.
     * @param _entryPoint ERC-4337 EntryPoint v0.7 address (can be zero if using relayer-only mode).
     * @param _owner Primary controller wallet (mobile app / recovery controller).
     * @param _cardSigner Public Ethereum address derived from the EAL6+ secure enclave key.
     * @param _cardUidHash Keccak256 hash of the physical card serial UID.
     * @param _complianceRegistry ZkDIDComplianceRegistry proxy address.
     */
    function initialize(
        address _entryPoint,
        address _owner,
        address _cardSigner,
        bytes32 _cardUidHash,
        address _complianceRegistry
    ) public initializer {
        if (_owner == address(0) || _cardSigner == address(0)) revert InvalidAddress();

        entryPoint = _entryPoint;
        owner = _owner;
        cardSigner = _cardSigner;
        cardUidHash = _cardUidHash;
        complianceRegistry = IComplianceCheck(_complianceRegistry);
        _reentrancyStatus = 1;

        emit AccountInitialized(_owner, _cardSigner, _cardUidHash);
    }

    /**
     * @notice Configures POS contactless tap limits and anti-relay velocity protection.
     */
    function configureSessionPolicy(
        bool active,
        uint48 validUntil,
        uint256 perTxTapLimit,
        uint256 dailyLimit,
        uint256 monthlyLimit,
        uint16 maxTapsPerWindow
    ) external onlyOwner whenNotFrozen {
        sessionPolicy.active = active;
        sessionPolicy.validUntil = validUntil;
        sessionPolicy.perTxTapLimit = perTxTapLimit;
        sessionPolicy.dailyLimit = dailyLimit;
        sessionPolicy.monthlyLimit = monthlyLimit;
        sessionPolicy.maxTapsPerWindow = maxTapsPerWindow == 0 ? 5 : maxTapsPerWindow;

        if (sessionPolicy.dailyWindowStart == 0) {
            sessionPolicy.dailyWindowStart = uint48(block.timestamp);
            sessionPolicy.monthlyWindowStart = uint48(block.timestamp);
            sessionPolicy.velocityWindowStart = uint48(block.timestamp);
        }

        emit SessionPolicyConfigured(
            validUntil,
            perTxTapLimit,
            dailyLimit,
            monthlyLimit,
            sessionPolicy.maxTapsPerWindow
        );
    }

    function setApprovedPosTarget(address target, bool approved) external onlyOwner {
        if (target == address(0)) revert InvalidAddress();
        approvedPosTargets[target] = approved;
        emit ApprovedPosTargetUpdated(target, approved);
    }

    function setGuardian(address guardian, bool status) external onlyOwner {
        if (guardian == address(0)) revert InvalidAddress();
        guardians[guardian] = status;
        emit GuardianUpdated(guardian, status);
    }

    function setRecoveryModule(address newModule) external onlyOwner {
        address old = recoveryModule;
        recoveryModule = newModule;
        emit RecoveryModuleUpdated(old, newModule);
    }

    /**
     * @notice Immediately freezes all card executions. Callable by owner or any guardian.
     */
    function freezeCard() external {
        if (msg.sender != owner && !guardians[msg.sender]) revert UnauthorizedCaller();
        frozen = true;
        emit CardFrozen(msg.sender);
    }

    /**
     * @notice Unfreezes the card. Restricted strictly to the primary owner.
     */
    function unfreezeCard() external onlyOwner {
        frozen = false;
        emit CardUnfrozen(msg.sender);
    }

    /**
     * @notice Rotates the EAL6+ hardware card signer after guardian recovery approval.
     */
    function rotateCardSignerByRecovery(address newCardSigner) external {
        if (msg.sender != recoveryModule && msg.sender != owner) revert UnauthorizedCaller();
        if (newCardSigner == address(0)) revert InvalidAddress();
        address old = cardSigner;
        cardSigner = newCardSigner;
        frozen = false;
        emit CardSignerRotated(old, newCardSigner);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert InvalidAddress();
        address old = owner;
        owner = newOwner;
        emit OwnerTransferred(old, newOwner);
    }

    /**
     * @notice ERC-4337 EntryPoint validation hook supporting both owner and EAL6+ card signatures.
     */
    function validateUserOp(
        PackedUserOperation calldata userOp,
        bytes32 userOpHash,
        uint256 missingAccountFunds
    ) external returns (uint256 validationData) {
        if (msg.sender != entryPoint) revert UnauthorizedCaller();
        if (frozen) return SIG_VALIDATION_FAILED;

        bytes32 ethSignedHash = keccak256(
            abi.encodePacked("\x19Ethereum Signed Message:\n32", userOpHash)
        );
        address recovered = ethSignedHash.recover(userOp.signature);

        if (recovered != owner && recovered != cardSigner) {
            return SIG_VALIDATION_FAILED;
        }

        if (missingAccountFunds > 0) {
            (bool ok, ) = payable(msg.sender).call{value: missingAccountFunds}("");
            (ok);
        }

        return SIG_VALIDATION_SUCCESS;
    }

    /**
     * @notice Direct execution via EntryPoint or primary owner (bypasses POS tap caps for owner).
     */
    function execute(
        address target,
        uint256 value,
        bytes calldata data
    ) external onlyEntryPointOrOwner whenNotFrozen nonReentrant returns (bytes memory) {
        return _call(target, value, data);
    }

    /**
     * @notice Atomic batch execution (e.g., claim RWA fleet yield + settle POS purchase in 1 tx).
     */
    function executeBatch(
        Call[] calldata calls
    ) external onlyEntryPointOrOwner whenNotFrozen nonReentrant returns (bytes[] memory results) {
        uint256 len = calls.length;
        results = new bytes[](len);
        for (uint256 i = 0; i < len; ) {
            results[i] = _call(calls[i].target, calls[i].value, calls[i].data);
            unchecked {
                ++i;
            }
        }
    }

    /**
     * @notice Gasless POS execution signed offline by the EAL6+ card chip and submitted by a relayer.
     *         Enforces Session Key tap cap, daily/monthly limits, velocity guard, and zk-DID check.
     */
    function executeViaRelayer(
        address target,
        uint256 value,
        bytes calldata data,
        uint256 spendAmount,
        uint256 deadline,
        bytes calldata cardSignature
    ) external whenNotFrozen nonReentrant returns (bytes memory) {
        if (block.timestamp > deadline) revert SignatureExpired();

        if (address(complianceRegistry) != address(0)) {
            if (!complianceRegistry.isCompliant(address(this), 1)) {
                revert ComplianceCheckFailed();
            }
        }

        uint256 currentNonce = relayNonce;
        bytes32 structHash = keccak256(
            abi.encode(
                RELAY_EXEC_TYPEHASH,
                target,
                value,
                keccak256(data),
                spendAmount,
                currentNonce,
                deadline
            )
        );
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", domainSeparator(), structHash));
        address signer = digest.recover(cardSignature);

        if (signer == cardSigner) {
            _enforceAndConsumeSessionLimit(target, spendAmount);
        } else if (signer != owner) {
            revert InvalidSignature();
        }

        unchecked {
            relayNonce = currentNonce + 1;
        }

        emit SessionSpendRecorded(
            target,
            spendAmount,
            sessionPolicy.dailySpent,
            sessionPolicy.monthlySpent
        );

        return _call(target, value, data);
    }

    /**
     * @notice ERC-1271 signature verification used by DeliveryEscrow (drone NFC handshake) and dApps.
     */
    function isValidSignature(
        bytes32 hash,
        bytes memory signature
    ) external view override returns (bytes4 magicValue) {
        if (frozen) return bytes4(0);
        address recovered = hash.recover(signature);
        if (recovered == cardSigner || recovered == owner) {
            return ERC1271_MAGIC_VALUE;
        }
        return bytes4(0);
    }

    function domainSeparator() public view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    EIP712_DOMAIN_TYPEHASH,
                    NAME_HASH,
                    VERSION_HASH,
                    block.chainid,
                    address(this)
                )
            );
    }

    function _enforceAndConsumeSessionLimit(address target, uint256 spendAmount) internal {
        SessionPolicy storage p = sessionPolicy;
        if (!p.active || block.timestamp > p.validUntil) revert SessionPolicyInactive();
        if (!approvedPosTargets[target]) revert TargetNotApprovedForSession(target);
        if (spendAmount > p.perTxTapLimit) revert PerTxTapLimitExceeded(spendAmount, p.perTxTapLimit);

        // Reset rolling 24-hour window if elapsed
        if (block.timestamp >= uint256(p.dailyWindowStart) + 1 days) {
            p.dailyWindowStart = uint48(block.timestamp);
            p.dailySpent = 0;
        }
        // Reset rolling 30-day window if elapsed
        if (block.timestamp >= uint256(p.monthlyWindowStart) + 30 days) {
            p.monthlyWindowStart = uint48(block.timestamp);
            p.monthlySpent = 0;
        }
        // Reset 10-minute velocity tap window if elapsed
        if (block.timestamp >= uint256(p.velocityWindowStart) + 10 minutes) {
            p.velocityWindowStart = uint48(block.timestamp);
            p.windowTapCount = 0;
        }

        if (p.windowTapCount + 1 > p.maxTapsPerWindow) {
            revert VelocityRateLimitExceeded(p.maxTapsPerWindow);
        }
        if (p.dailySpent + spendAmount > p.dailyLimit) {
            revert DailySpendLimitExceeded(spendAmount, p.dailyLimit - p.dailySpent);
        }
        if (p.monthlySpent + spendAmount > p.monthlyLimit) {
            revert MonthlySpendLimitExceeded(spendAmount, p.monthlyLimit - p.monthlySpent);
        }

        unchecked {
            p.windowTapCount += 1;
            p.dailySpent += spendAmount;
            p.monthlySpent += spendAmount;
        }
    }

    function _call(
        address target,
        uint256 value,
        bytes calldata data
    ) internal returns (bytes memory) {
        if (target == address(0)) revert InvalidAddress();
        (bool success, bytes memory result) = target.call{value: value}(data);
        if (!success) revert ExecutionFailed(result);
        return result;
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    uint256[42] private __gap;
}