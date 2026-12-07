// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

interface IAervynxCardAccountInit {
    function initialize(
        address _entryPoint,
        address _owner,
        address _cardSigner,
        bytes32 _cardUidHash,
        address _complianceRegistry
    ) external;

    function setRecoveryModule(address newModule) external;
    function transferOwnership(address newOwner) external;
}

interface IGuardianRecoverySetup {
    function configureGuardians(
        address account,
        address[] calldata guardianList,
        uint8 threshold
    ) external;
}

/**
 * @title CardAccountProxy
 * @notice Minimal EIP-1967 proxy deployed via CREATE2 for each AERVYNX.One smart card account.
 */
contract CardAccountProxy {
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    constructor(address implementation, bytes memory initData) {
        require(implementation.code.length > 0, "Invalid implementation");
        assembly {
            sstore(IMPLEMENTATION_SLOT, implementation)
        }
        if (initData.length > 0) {
            (bool success, bytes memory returndata) = implementation.delegatecall(initData);
            if (!success) {
                assembly {
                    revert(add(returndata, 32), mload(returndata))
                }
            }
        }
    }

    fallback() external payable {
        _delegate();
    }

    receive() external payable {
        _delegate();
    }

    function _delegate() internal {
        assembly {
            let impl := sload(IMPLEMENTATION_SLOT)
            calldatacopy(0, 0, calldatasize())
            let result := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch result
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }
}

/**
 * @title AervynxCardFactory
 * @author Parsa Abolhasani Rad (Aervynx Ecosystem)
 * @notice Deterministic CREATE2 factory deploying UUPS AervynxOne_AA smart accounts for
 *         EAL6+ NFC cards and linking compliance and guardian recovery modules.
 */
contract AervynxCardFactory is
    Initializable,
    AccessControlUpgradeable,
    PausableUpgradeable,
    UUPSUpgradeable
{
    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE");
    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    address public accountImplementation;
    address public entryPoint;
    address public complianceRegistry;
    address public recoveryModule;

    uint256 public totalCardsIssued;

    mapping(bytes32 => address) public cardUidToAccount;
    mapping(address => bytes32) public accountToCardUid;
    mapping(address => bool) public isCardAccount;

    event CardAccountCreated(
        bytes32 indexed cardUidHash,
        address indexed account,
        address indexed owner,
        address cardSigner
    );
    event FactoryConfigUpdated(
        address accountImplementation,
        address entryPoint,
        address complianceRegistry,
        address recoveryModule
    );

    error InvalidAddress();
    error InvalidCardUid();
    error CardAlreadyProvisioned(bytes32 cardUidHash, address existingAccount);

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address admin,
        address _accountImplementation,
        address _entryPoint,
        address _complianceRegistry,
        address _recoveryModule
    ) public initializer {
        if (admin == address(0) || _accountImplementation == address(0)) revert InvalidAddress();

        __AccessControl_init();
        __Pausable_init();

        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ISSUER_ROLE, admin);
        _grantRole(UPGRADER_ROLE, admin);

        accountImplementation = _accountImplementation;
        entryPoint = _entryPoint;
        complianceRegistry = _complianceRegistry;
        recoveryModule = _recoveryModule;

        emit FactoryConfigUpdated(
            _accountImplementation,
            _entryPoint,
            _complianceRegistry,
            _recoveryModule
        );
    }

    function updateFactoryConfig(
        address _accountImplementation,
        address _entryPoint,
        address _complianceRegistry,
        address _recoveryModule
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_accountImplementation == address(0)) revert InvalidAddress();

        accountImplementation = _accountImplementation;
        entryPoint = _entryPoint;
        complianceRegistry = _complianceRegistry;
        recoveryModule = _recoveryModule;

        emit FactoryConfigUpdated(
            _accountImplementation,
            _entryPoint,
            _complianceRegistry,
            _recoveryModule
        );
    }

    /**
     * @notice Deploys a deterministic AervynxOne_AA proxy for a physical NFC card.
     */
    function createCardAccount(
        bytes32 cardUidHash,
        address cardOwner,
        address cardSigner,
        address[] calldata guardians,
        uint8 recoveryThreshold
    ) external onlyRole(ISSUER_ROLE) whenNotPaused returns (address accountAddr) {
        if (cardUidHash == bytes32(0)) revert InvalidCardUid();
        if (cardOwner == address(0) || cardSigner == address(0)) revert InvalidAddress();
        if (cardUidToAccount[cardUidHash] != address(0)) {
            revert CardAlreadyProvisioned(cardUidHash, cardUidToAccount[cardUidHash]);
        }

        // Factory temporarily acts as initial owner to attach recovery module before handing over
        bytes memory initData = abi.encodeWithSelector(
            IAervynxCardAccountInit.initialize.selector,
            entryPoint,
            address(this),
            cardSigner,
            cardUidHash,
            complianceRegistry
        );

        bytes32 salt = keccak256(abi.encodePacked(cardUidHash, accountImplementation));
        accountAddr = address(new CardAccountProxy{salt: salt}(accountImplementation, initData));

        cardUidToAccount[cardUidHash] = accountAddr;
        accountToCardUid[accountAddr] = cardUidHash;
        isCardAccount[accountAddr] = true;

        unchecked {
            totalCardsIssued += 1;
        }

        if (recoveryModule != address(0)) {
            IAervynxCardAccountInit(accountAddr).setRecoveryModule(recoveryModule);
            if (guardians.length > 0) {
                IGuardianRecoverySetup(recoveryModule).configureGuardians(
                    accountAddr,
                    guardians,
                    recoveryThreshold
                );
            }
        }

        IAervynxCardAccountInit(accountAddr).transferOwnership(cardOwner);

        emit CardAccountCreated(cardUidHash, accountAddr, cardOwner, cardSigner);
    }

    /**
     * @notice Computes the deterministic address of a card's smart account prior to deployment.
     */
    function computeCardAddress(
        bytes32 cardUidHash,
        address cardOwner,
        address cardSigner
    ) external view returns (address) {
        if (cardUidHash == bytes32(0) || cardOwner == address(0) || cardSigner == address(0)) {
            revert InvalidAddress();
        }

        bytes memory initData = abi.encodeWithSelector(
            IAervynxCardAccountInit.initialize.selector,
            entryPoint,
            address(this),
            cardSigner,
            cardUidHash,
            complianceRegistry
        );

        bytes32 salt = keccak256(abi.encodePacked(cardUidHash, accountImplementation));
        bytes32 creationHash = keccak256(
            abi.encodePacked(type(CardAccountProxy).creationCode, abi.encode(accountImplementation, initData))
        );

        return
            address(
                uint160(
                    uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, creationHash)))
                )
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
