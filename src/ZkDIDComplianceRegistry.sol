// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

interface IZkProofVerifier {
    function verifyProof(
        bytes calldata proof,
        bytes32[] calldata publicInputs
    ) external view returns (bool);
}

/**
 * @title ZkDIDComplianceRegistry
 * @author Parsa Abolhasani Rad (Aervynx Ecosystem)
 * @notice UUPS upgradeable zero-knowledge DID compliance registry with Sybil-resistant
 *         identity nullifiers, tiered KYC levels (1-3), expiration, and emergency sanctioning.
 */
contract ZkDIDComplianceRegistry is
    Initializable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    UUPSUpgradeable
{
    bytes32 public constant ATTESTOR_ROLE = keccak256("ATTESTOR_ROLE");
    bytes32 public constant COMPLIANCE_ROLE = keccak256("COMPLIANCE_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    uint8 public constant MAX_KYC_TIER = 3;

    struct Credential {
        bytes32 identityNullifier;
        bytes32 commitmentHash;
        uint8 kycTier;
        bool adultVerified;
        bool sanctioned;
        uint64 issuedAt;
        uint64 expiresAt;
    }

    address public zkVerifier;

    mapping(address => Credential) private _credentials;
    mapping(bytes32 => address) public nullifierOwner;

    event CredentialAttested(
        address indexed account,
        bytes32 indexed identityNullifier,
        uint8 kycTier,
        bool adultVerified,
        uint64 expiresAt
    );
    event CredentialRevoked(address indexed account, bytes32 indexed identityNullifier);
    event SanctionStatusUpdated(address indexed account, bool sanctioned);
    event ZkVerifierUpdated(address indexed oldVerifier, address indexed newVerifier);

    error InvalidAddress();
    error InvalidNullifier();
    error InvalidKycTier(uint8 tier);
    error InvalidExpiration();
    error NullifierAlreadyBound(bytes32 nullifier, address existingOwner);
    error InvalidZkProof();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address admin) public initializer {
        if (admin == address(0)) revert InvalidAddress();

        __AccessControl_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ATTESTOR_ROLE, admin);
        _grantRole(COMPLIANCE_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);
    }

    /**
     * @notice Registers or renews a user's zk-DID credential after off-chain/ZK verification.
     */
    function attestCredential(
        address account,
        bytes32 identityNullifier,
        bytes32 commitmentHash,
        uint8 kycTier,
        bool adultVerified,
        uint64 expiresAt
    ) external onlyRole(ATTESTOR_ROLE) whenNotPaused {
        _storeCredential(account, identityNullifier, commitmentHash, kycTier, adultVerified, expiresAt);
    }

    /**
     * @notice Self-registration endpoint verified directly on-chain by a ZK proof verifier.
     */
    function registerWithZkProof(
        bytes32 identityNullifier,
        bytes32 commitmentHash,
        uint8 kycTier,
        bool adultVerified,
        uint64 expiresAt,
        bytes calldata proof
    ) external whenNotPaused {
        address verifier = zkVerifier;
        if (verifier == address(0)) revert InvalidAddress();

        bytes32[] memory inputs = new bytes32[](5);
        inputs[0] = bytes32(uint256(uint160(msg.sender)));
        inputs[1] = identityNullifier;
        inputs[2] = commitmentHash;
        inputs[3] = bytes32(uint256(kycTier));
        inputs[4] = bytes32(uint256(expiresAt));

        if (!IZkProofVerifier(verifier).verifyProof(proof, inputs)) revert InvalidZkProof();

        _storeCredential(msg.sender, identityNullifier, commitmentHash, kycTier, adultVerified, expiresAt);
    }

    /**
     * @notice Revokes an account's credential and frees its nullifier binding.
     */
    function revokeCredential(address account) external onlyRole(COMPLIANCE_ROLE) {
        Credential storage cred = _credentials[account];
        bytes32 nullifier = cred.identityNullifier;
        if (nullifier != bytes32(0)) {
            delete nullifierOwner[nullifier];
        }
        delete _credentials[account];
        emit CredentialRevoked(account, nullifier);
    }

    /**
     * @notice Immediately flags or unflags an account for regulatory sanctioning.
     */
    function setSanctioned(address account, bool sanctioned) external onlyRole(COMPLIANCE_ROLE) {
        if (account == address(0)) revert InvalidAddress();
        _credentials[account].sanctioned = sanctioned;
        emit SanctionStatusUpdated(account, sanctioned);
    }

    function setZkVerifier(address newVerifier) external onlyRole(DEFAULT_ADMIN_ROLE) {
        address oldVerifier = zkVerifier;
        zkVerifier = newVerifier;
        emit ZkVerifierUpdated(oldVerifier, newVerifier);
    }

    function pause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    /**
     * @notice Checks if an account meets the required KYC tier, is unexpired, and not sanctioned.
     */
    function isCompliant(address account, uint8 minTier) external view returns (bool) {
        Credential storage cred = _credentials[account];
        if (cred.sanctioned) return false;
        if (cred.kycTier < minTier || cred.kycTier == 0) return false;
        if (cred.expiresAt <= block.timestamp) return false;
        return true;
    }

    /**
     * @notice Returns active KYC tier (0 if expired, unverified, or sanctioned).
     */
    function getActiveTier(address account) external view returns (uint8) {
        Credential storage cred = _credentials[account];
        if (cred.sanctioned || cred.expiresAt <= block.timestamp) {
            return 0;
        }
        return cred.kycTier;
    }

    function isAdultCompliant(address account) external view returns (bool) {
        Credential storage cred = _credentials[account];
        return !cred.sanctioned && cred.adultVerified && cred.expiresAt > block.timestamp;
    }

    function getCredential(address account) external view returns (Credential memory) {
        return _credentials[account];
    }

    function _storeCredential(
        address account,
        bytes32 identityNullifier,
        bytes32 commitmentHash,
        uint8 kycTier,
        bool adultVerified,
        uint64 expiresAt
    ) internal {
        if (account == address(0)) revert InvalidAddress();
        if (identityNullifier == bytes32(0)) revert InvalidNullifier();
        if (kycTier == 0 || kycTier > MAX_KYC_TIER) revert InvalidKycTier(kycTier);
        if (expiresAt <= block.timestamp) revert InvalidExpiration();

        address existingOwner = nullifierOwner[identityNullifier];
        if (existingOwner != address(0) && existingOwner != account) {
            revert NullifierAlreadyBound(identityNullifier, existingOwner);
        }

        bytes32 previousNullifier = _credentials[account].identityNullifier;
        if (previousNullifier != bytes32(0) && previousNullifier != identityNullifier) {
            delete nullifierOwner[previousNullifier];
        }

        nullifierOwner[identityNullifier] = account;
        _credentials[account] = Credential({
            identityNullifier: identityNullifier,
            commitmentHash: commitmentHash,
            kycTier: kycTier,
            adultVerified: adultVerified,
            sanctioned: false,
            issuedAt: uint64(block.timestamp),
            expiresAt: expiresAt
        });

        emit CredentialAttested(account, identityNullifier, kycTier, adultVerified, expiresAt);
    }

    function _authorizeUpgrade(address newImplementation)
        internal
        override
        onlyRole(UPGRADER_ROLE)
    {}

    uint256[46] private __gap;
}