// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {IERCA} from "../interfaces/IERCA.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {ICorporateActionModule} from "../interfaces/ICorporateActionModule.sol";

/**
 * @title ERCAToken
 * @notice Base implementation of the ERC Corporate Actions token standard.
 *
 * ARCHITECTURE:
 * ┌─────────────────────────────────────────────────────┐
 * │                    ERCAToken                         │
 * │  ┌───────────────────────────────────────────────┐  │
 * │  │  ERC-20 Layer (scaleFactor-adjusted)          │  │
 * │  │  balanceOf = shares × scaleFactor / BASE      │  │
 * │  └───────────────────┬───────────────────────────┘  │
 * │  ┌───────────────────▼───────────────────────────┐  │
 * │  │  Corporate Action Dispatcher                  │  │
 * │  │  - Lifecycle state machine                    │  │
 * │  │  - Timelock enforcement                       │  │
 * │  │  - Module routing                             │  │
 * │  │  - Protocol callback orchestration            │  │
 * │  └───────────────────┬───────────────────────────┘  │
 * │  ┌───────────────────▼───────────────────────────┐  │
 * │  │  Protocol Registry                            │  │
 * │  │  - Tracks all DeFi contracts holding token    │  │
 * │  │  - Manages callback delivery                  │  │
 * │  └───────────────────────────────────────────────┘  │
 * │  ┌─────────────────────────────────────────────┐    │
 * │  │  Issuer Authority (roles + timelock)         │    │
 * │  └─────────────────────────────────────────────┘    │
 * └─────────────────────────────────────────────────────┘
 *
 * SECURITY MODEL:
 *   - All corporate actions are timelocked (minimum 48h by default)
 *   - Only one action can be active at a time (prevents composability attacks)
 *   - Transfer freezing during critical actions (splits, mergers)
 *   - Role-based access: ISSUER_ROLE, TRANSFER_AGENT_ROLE, ADMIN_ROLE
 *   - All state changes emit events for off-chain indexing
 */
contract ERCAToken is IERCA {

    // =========================================================================
    //                           CONSTANTS
    // =========================================================================

    uint256 public constant SCALE_FACTOR_BASE = 1e18;
    uint256 public constant DEFAULT_MIN_DELAY = 48 hours;
    uint256 public constant MAX_PROTOCOLS = 256; // Gas safety limit

    // Role identifiers
    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE");
    bytes32 public constant TRANSFER_AGENT_ROLE = keccak256("TRANSFER_AGENT_ROLE");
    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");
    bytes32 public constant MODULE_ROLE = keccak256("MODULE_ROLE");

    // =========================================================================
    //                        ERC-20 STATE
    // =========================================================================

    string private _name;
    string private _symbol;
    uint8 private constant _decimals = 18;

    /// @dev Internal share balances — only change on transfer/mint/burn
    mapping(address => uint256) private _shares;

    /// @dev ERC-20 allowances (denominated in external token amounts, not shares)
    mapping(address => mapping(address => uint256)) private _allowances;

    /// @dev Total internal shares
    uint256 private _totalShares;

    /// @dev Current scale factor (starts at SCALE_FACTOR_BASE)
    uint256 private _scaleFactor;

    // =========================================================================
    //                     SNAPSHOT STATE (for record dates)
    // =========================================================================

    /// @dev Checkpoints for historical balance lookups
    struct Checkpoint {
        uint256 blockNumber;
        uint256 shares;
    }

    mapping(address => Checkpoint[]) private _shareCheckpoints;
    Checkpoint[] private _totalShareCheckpoints;

    /// @dev Historical scale factors for accurate historical balance computation
    struct ScaleCheckpoint {
        uint256 blockNumber;
        uint256 scaleFactor;
    }
    ScaleCheckpoint[] private _scaleCheckpoints;

    // =========================================================================
    //                   CORPORATE ACTION STATE
    // =========================================================================

    /// @dev All corporate actions ever created
    mapping(uint256 => CAT.ActionRecord) private _actions;

    /// @dev Encoded parameters for each action
    mapping(uint256 => bytes) private _actionParams;

    /// @dev Sequential action counter
    uint256 private _actionCount;

    /// @dev Currently active action ID (0 = none)
    uint256 private _activeActionId;

    /// @dev Whether transfers are frozen
    bool private _transferFrozen;

    // =========================================================================
    //                     MODULE REGISTRY
    // =========================================================================

    /// @dev ActionType → module contract
    mapping(CAT.ActionType => address) private _modules;

    // =========================================================================
    //                     PROTOCOL REGISTRY
    // =========================================================================

    /// @dev Protocol address → registration record
    mapping(address => CAT.ProtocolRecord) private _protocols;

    /// @dev List of all registered protocol addresses
    address[] private _registeredProtocols;

    // =========================================================================
    //                     TIMELOCK CONFIG
    // =========================================================================

    /// @dev ActionType → minimum delay in seconds
    mapping(CAT.ActionType => uint256) private _minimumDelays;

    // =========================================================================
    //                     ACCESS CONTROL
    // =========================================================================

    /// @dev Role → address → has role
    mapping(bytes32 => mapping(address => bool)) private _roles;

    // =========================================================================
    //                   MERGER/CONVERSION STATE
    // =========================================================================

    /// @dev Set after a merger — the target token for conversion
    address private _mergerTargetToken;
    uint256 private _mergerConversionNum;
    uint256 private _mergerConversionDen;

    // =========================================================================
    //                  BENEFICIAL OWNERSHIP
    // =========================================================================

    address private _beneficialOwnershipResolver;

    // =========================================================================
    //                       ERC-20 EVENTS
    // =========================================================================

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    // =========================================================================
    //                        MODIFIERS
    // =========================================================================

    modifier onlyRole(bytes32 role) {
        require(_roles[role][msg.sender], "ERCA: unauthorized");
        _;
    }

    modifier whenNotFrozen() {
        require(!_transferFrozen, "ERCA: transfers frozen");
        _;
    }

    modifier noActiveAction() {
        require(_activeActionId == 0, "ERCA: action in progress");
        _;
    }

    modifier onlyModule() {
        require(_roles[MODULE_ROLE][msg.sender], "ERCA: caller not module");
        _;
    }

    // =========================================================================
    //                       CONSTRUCTOR
    // =========================================================================

    constructor(
        string memory tokenName,
        string memory tokenSymbol,
        address issuer,
        address transferAgent
    ) {
        _name = tokenName;
        _symbol = tokenSymbol;
        _scaleFactor = SCALE_FACTOR_BASE;

        // Set up roles
        _roles[ISSUER_ROLE][issuer] = true;
        _roles[ADMIN_ROLE][issuer] = true;
        if (transferAgent != address(0)) {
            _roles[TRANSFER_AGENT_ROLE][transferAgent] = true;
        }

        // Set default minimum delays
        _minimumDelays[CAT.ActionType.SPLIT] = 48 hours;
        _minimumDelays[CAT.ActionType.CASH_DIVIDEND] = 24 hours;
        _minimumDelays[CAT.ActionType.STOCK_DIVIDEND] = 48 hours;
        _minimumDelays[CAT.ActionType.SPINOFF] = 72 hours;
        _minimumDelays[CAT.ActionType.MERGER] = 168 hours; // 7 days
        _minimumDelays[CAT.ActionType.RIGHTS_ISSUE] = 72 hours;
        _minimumDelays[CAT.ActionType.TENDER_OFFER] = 48 hours;
        _minimumDelays[CAT.ActionType.METADATA_CHANGE] = 24 hours;

        // Record initial scale factor checkpoint
        _scaleCheckpoints.push(ScaleCheckpoint({
            blockNumber: block.number,
            scaleFactor: SCALE_FACTOR_BASE
        }));
    }

    // =========================================================================
    //                     ERC-20 IMPLEMENTATION
    //           (scaleFactor-adjusted — this is the key innovation)
    // =========================================================================

    function name() external view returns (string memory) { return _name; }
    function symbol() external view returns (string memory) { return _symbol; }
    function decimals() external pure returns (uint8) { return _decimals; }

    /**
     * @notice Returns the adjusted balance (shares × scaleFactor / BASE).
     * @dev This is what ERC-20 consumers see. It automatically reflects splits.
     */
    function balanceOf(address account) external view returns (uint256) {
        return _sharesToAmount(_shares[account]);
    }

    /**
     * @notice Returns the adjusted total supply.
     */
    function totalSupply() external view returns (uint256) {
        return _sharesToAmount(_totalShares);
    }

    function transfer(address to, uint256 amount) external whenNotFrozen returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        _allowances[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function allowance(address owner, address spender) external view returns (uint256) {
        return _allowances[owner][spender];
    }

    function transferFrom(address from, address to, uint256 amount) external whenNotFrozen returns (bool) {
        uint256 currentAllowance = _allowances[from][msg.sender];
        if (currentAllowance != type(uint256).max) {
            require(currentAllowance >= amount, "ERCA: insufficient allowance");
            unchecked { _allowances[from][msg.sender] = currentAllowance - amount; }
        }
        _transfer(from, to, amount);
        return true;
    }

    // =========================================================================
    //                    SCALE FACTOR / REBASE (IERCA)
    // =========================================================================

    function scaleFactor() external view override returns (uint256) { return _scaleFactor; }
    function sharesOf(address account) external view override returns (uint256) { return _shares[account]; }
    function totalShares() external view override returns (uint256) { return _totalShares; }

    function amountToShares(uint256 amount) external view override returns (uint256) {
        return _amountToShares(amount);
    }

    function sharesToAmount(uint256 shares) external view override returns (uint256) {
        return _sharesToAmount(shares);
    }

    // =========================================================================
    //               CORPORATE ACTION LIFECYCLE (IERCA)
    // =========================================================================

    function currentActionState() external view override returns (CAT.ActionState) {
        if (_activeActionId == 0) return CAT.ActionState.NONE;
        return _actions[_activeActionId].state;
    }

    function getAction(uint256 actionId) external view override returns (CAT.ActionRecord memory) {
        return _actions[actionId];
    }

    function activeActionId() external view override returns (uint256) { return _activeActionId; }
    function actionCount() external view override returns (uint256) { return _actionCount; }
    function isTransferFrozen() external view override returns (bool) { return _transferFrozen; }

    /**
     * @notice Announces a new corporate action. Starts the timelock countdown.
     * @dev Only callable by ISSUER_ROLE or TRANSFER_AGENT_ROLE.
     *      Only one action can be active at a time.
     *
     * @param actionType    Type of corporate action
     * @param params        ABI-encoded action-specific parameters
     * @return actionId     The newly created action's ID
     */
    function announceAction(
        CAT.ActionType actionType,
        bytes calldata params
    ) external onlyRole(ISSUER_ROLE) noActiveAction returns (uint256 actionId) {
        address module = _modules[actionType];
        require(module != address(0), "ERCA: no module for action type");

        // Validate params via module
        require(
            ICorporateActionModule(module).validate(address(this), params),
            "ERCA: invalid action params"
        );

        uint256 minDelay = _minimumDelays[actionType];
        if (minDelay == 0) minDelay = DEFAULT_MIN_DELAY;

        _actionCount++;
        actionId = _actionCount;

        uint256 executeAt = block.timestamp + minDelay;
        bytes32 dataHash = keccak256(params);

        _actions[actionId] = CAT.ActionRecord({
            actionId: actionId,
            actionType: actionType,
            state: CAT.ActionState.ANNOUNCED,
            announcedAt: block.timestamp,
            prepareAt: 0,
            executeAt: executeAt,
            settledAt: 0,
            recordBlock: block.number,
            initiator: msg.sender,
            dataHash: dataHash
        });

        _actionParams[actionId] = params;
        _activeActionId = actionId;

        // Notify all registered protocols of the upcoming action
        _notifyActionAnnounced(actionId, actionType, executeAt, params);

        emit CAT.ActionAnnounced(actionId, actionType, executeAt, dataHash);

        return actionId;
    }

    /**
     * @notice Triggers the PREPARING phase for the active action.
     * @dev Can be called by issuer or automatically after announcement.
     *      Modules use this to do expensive setup (deploy child tokens, etc.).
     */
    function prepareAction(uint256 actionId) external onlyRole(ISSUER_ROLE) {
        CAT.ActionRecord storage action = _actions[actionId];
        require(action.state == CAT.ActionState.ANNOUNCED, "ERCA: not announced");
        require(actionId == _activeActionId, "ERCA: not active action");

        action.state = CAT.ActionState.PREPARING;
        action.prepareAt = block.timestamp;

        // Let the module do preparation work
        address module = _modules[action.actionType];
        ICorporateActionModule(module).prepare(address(this), actionId, _actionParams[actionId]);

        emit CAT.ActionPreparing(actionId, block.timestamp);
    }

    /**
     * @notice Executes the corporate action after the timelock has elapsed.
     * @dev The action must be in ANNOUNCED or PREPARING state and past executeAt.
     *
     * @param actionId The action to execute
     */
    function executeAction(uint256 actionId) external onlyRole(ISSUER_ROLE) {
        CAT.ActionRecord storage action = _actions[actionId];
        require(
            action.state == CAT.ActionState.ANNOUNCED ||
            action.state == CAT.ActionState.PREPARING,
            "ERCA: invalid state for execution"
        );
        require(actionId == _activeActionId, "ERCA: not active action");
        require(block.timestamp >= action.executeAt, "ERCA: timelock not elapsed");

        // Verify params haven't been tampered
        require(
            keccak256(_actionParams[actionId]) == action.dataHash,
            "ERCA: params hash mismatch"
        );

        action.state = CAT.ActionState.EXECUTING;

        // Freeze transfers if the module requires it
        address module = _modules[action.actionType];
        if (ICorporateActionModule(module).requiresTransferFreeze()) {
            _transferFrozen = true;
            _notifyTransferStateChange(true);
        }

        // Take a snapshot at the record block for the action
        action.recordBlock = block.number;

        // Execute via module
        bool success = ICorporateActionModule(module).execute(
            address(this),
            actionId,
            _actionParams[actionId]
        );

        if (success) {
            action.state = CAT.ActionState.SETTLED;
            action.settledAt = block.timestamp;
            emit CAT.ActionExecuted(actionId, action.actionType, block.timestamp);
        } else {
            action.state = CAT.ActionState.FAILED;
            emit CAT.ActionFailed(actionId, address(0), "Module execution failed");
        }

        // Unfreeze transfers
        if (_transferFrozen) {
            _transferFrozen = false;
            _notifyTransferStateChange(false);
        }

        // Clear active action
        _activeActionId = 0;
    }

    /**
     * @notice Cancels an announced action before execution.
     * @dev Only callable during ANNOUNCED or PREPARING states.
     */
    function cancelAction(uint256 actionId, string calldata reason) external onlyRole(ISSUER_ROLE) {
        CAT.ActionRecord storage action = _actions[actionId];
        require(
            action.state == CAT.ActionState.ANNOUNCED ||
            action.state == CAT.ActionState.PREPARING,
            "ERCA: cannot cancel in current state"
        );

        // Let module clean up
        address module = _modules[action.actionType];
        ICorporateActionModule(module).cancel(address(this), actionId, _actionParams[actionId]);

        action.state = CAT.ActionState.CANCELLED;
        _activeActionId = 0;

        emit CAT.ActionCancelled(actionId, reason);
    }

    // =========================================================================
    //                     PROTOCOL REGISTRY (IERCA)
    // =========================================================================

    function registerProtocol(
        address protocol,
        bytes32 protocolType
    ) external override {
        require(
            _roles[ISSUER_ROLE][msg.sender] ||
            _roles[ADMIN_ROLE][msg.sender] ||
            msg.sender == protocol, // Self-registration
            "ERCA: unauthorized"
        );
        require(!_protocols[protocol].isRegistered, "ERCA: already registered");
        require(_registeredProtocols.length < MAX_PROTOCOLS, "ERCA: max protocols reached");

        bool supportsCallbacks = _checkCallbackSupport(protocol);

        _protocols[protocol] = CAT.ProtocolRecord({
            protocol: protocol,
            isRegistered: true,
            supportsCallbacks: supportsCallbacks,
            registeredAt: block.timestamp,
            protocolType: protocolType
        });

        _registeredProtocols.push(protocol);

        emit CAT.ProtocolRegistered(protocol, protocolType);
    }

    function unregisterProtocol(address protocol) external override {
        require(
            _roles[ISSUER_ROLE][msg.sender] ||
            _roles[ADMIN_ROLE][msg.sender],
            "ERCA: unauthorized"
        );
        require(_protocols[protocol].isRegistered, "ERCA: not registered");

        _protocols[protocol].isRegistered = false;

        // Remove from array (swap and pop)
        for (uint256 i = 0; i < _registeredProtocols.length; i++) {
            if (_registeredProtocols[i] == protocol) {
                _registeredProtocols[i] = _registeredProtocols[_registeredProtocols.length - 1];
                _registeredProtocols.pop();
                break;
            }
        }

        emit CAT.ProtocolUnregistered(protocol);
    }

    function getProtocol(address protocol) external view override returns (CAT.ProtocolRecord memory) {
        return _protocols[protocol];
    }

    function getRegisteredProtocols() external view override returns (address[] memory) {
        return _registeredProtocols;
    }

    function isRegisteredProtocol(address protocol) external view override returns (bool) {
        return _protocols[protocol].isRegistered && _protocols[protocol].supportsCallbacks;
    }

    // =========================================================================
    //                     MODULE MANAGEMENT (IERCA)
    // =========================================================================

    function registerModule(
        CAT.ActionType actionType,
        address module
    ) external override onlyRole(ADMIN_ROLE) {
        require(module != address(0), "ERCA: zero address");
        require(
            ICorporateActionModule(module).actionType() == actionType,
            "ERCA: module type mismatch"
        );

        _modules[actionType] = module;
        _roles[MODULE_ROLE][module] = true;
    }

    function getModule(CAT.ActionType actionType) external view override returns (address) {
        return _modules[actionType];
    }

    // =========================================================================
    //                     TIMELOCK CONFIG (IERCA)
    // =========================================================================

    function getMinimumDelay(CAT.ActionType actionType) external view override returns (uint256) {
        uint256 delay = _minimumDelays[actionType];
        return delay == 0 ? DEFAULT_MIN_DELAY : delay;
    }

    function setMinimumDelay(
        CAT.ActionType actionType,
        uint256 delay
    ) external override onlyRole(ADMIN_ROLE) {
        require(delay >= 1 hours, "ERCA: delay too short");
        _minimumDelays[actionType] = delay;
    }

    // =========================================================================
    //                     CONVERSION (IERCA)
    // =========================================================================

    function convert(uint256 amount) external override returns (uint256 newAmount) {
        require(_mergerTargetToken != address(0), "ERCA: no active merger");

        uint256 convertAmount = amount == 0
            ? _sharesToAmount(_shares[msg.sender])
            : amount;

        uint256 sharesToBurn = _amountToShares(convertAmount);
        require(_shares[msg.sender] >= sharesToBurn, "ERCA: insufficient balance");

        // Calculate new tokens
        newAmount = (convertAmount * _mergerConversionNum) / _mergerConversionDen;

        // Burn old shares
        _shares[msg.sender] -= sharesToBurn;
        _totalShares -= sharesToBurn;
        _writeShareCheckpoint(msg.sender);
        _writeTotalShareCheckpoint();

        // Transfer new tokens (assumes this contract holds them or can mint)
        // In practice, the merger module would have deposited new tokens here
        require(
            _externalTransfer(_mergerTargetToken, msg.sender, newAmount),
            "ERCA: conversion transfer failed"
        );

        emit CAT.TokensConverted(msg.sender, convertAmount, newAmount);
        emit Transfer(msg.sender, address(0), convertAmount);
    }

    // =========================================================================
    //                   BENEFICIAL OWNERSHIP (IERCA)
    // =========================================================================

    function beneficialOwnershipResolver() external view override returns (address) {
        return _beneficialOwnershipResolver;
    }

    function setBeneficialOwnershipResolver(address resolver) external onlyRole(ADMIN_ROLE) {
        _beneficialOwnershipResolver = resolver;
    }

    // =========================================================================
    //                     SNAPSHOT SUPPORT (IERCA)
    // =========================================================================

    function balanceOfAt(address account, uint256 blockNumber) external view override returns (uint256) {
        uint256 historicalShares = _getSharesAt(account, blockNumber);
        uint256 historicalScale = _getScaleFactorAt(blockNumber);
        return (historicalShares * historicalScale) / SCALE_FACTOR_BASE;
    }

    function totalSupplyAt(uint256 blockNumber) external view override returns (uint256) {
        uint256 historicalShares = _getTotalSharesAt(blockNumber);
        uint256 historicalScale = _getScaleFactorAt(blockNumber);
        return (historicalShares * historicalScale) / SCALE_FACTOR_BASE;
    }

    // =========================================================================
    //           MODULE-CALLABLE FUNCTIONS (state mutations)
    // =========================================================================

    /**
     * @notice Updates the scale factor. Only callable by registered modules.
     * @dev Used by split and stock dividend modules.
     */
    function updateScaleFactor(uint256 newScaleFactor) external onlyModule {
        require(newScaleFactor > 0, "ERCA: zero scale factor");
        _scaleFactor = newScaleFactor;
        _scaleCheckpoints.push(ScaleCheckpoint({
            blockNumber: block.number,
            scaleFactor: newScaleFactor
        }));
    }

    /**
     * @notice Mints new shares. Only callable by registered modules.
     * @dev Used by rights issue module when rights are exercised.
     */
    function mintShares(address to, uint256 shares) external onlyModule {
        _shares[to] += shares;
        _totalShares += shares;
        _writeShareCheckpoint(to);
        _writeTotalShareCheckpoint();
        emit Transfer(address(0), to, _sharesToAmount(shares));
    }

    /**
     * @notice Burns shares. Only callable by registered modules.
     * @dev Used by tender/buyback module.
     */
    function burnShares(address from, uint256 shares) external onlyModule {
        require(_shares[from] >= shares, "ERCA: insufficient shares");
        _shares[from] -= shares;
        _totalShares -= shares;
        _writeShareCheckpoint(from);
        _writeTotalShareCheckpoint();
        emit Transfer(from, address(0), _sharesToAmount(shares));
    }

    /**
     * @notice Updates token metadata. Only callable by registered modules.
     */
    function updateMetadata(string calldata newName, string calldata newSymbol) external onlyModule {
        _name = newName;
        _symbol = newSymbol;
        emit CAT.MetadataChanged(newName, newSymbol);
    }

    /**
     * @notice Sets merger conversion parameters. Only callable by merger module.
     */
    function setMergerConversion(
        address targetToken,
        uint256 convNum,
        uint256 convDen
    ) external onlyModule {
        _mergerTargetToken = targetToken;
        _mergerConversionNum = convNum;
        _mergerConversionDen = convDen;
    }

    /**
     * @notice Returns all registered protocols that support callbacks.
     * @dev Used by modules to iterate and notify protocols.
     */
    function getCallbackProtocols() external view returns (address[] memory) {
        uint256 count = 0;
        for (uint256 i = 0; i < _registeredProtocols.length; i++) {
            if (_protocols[_registeredProtocols[i]].supportsCallbacks) {
                count++;
            }
        }

        address[] memory result = new address[](count);
        uint256 idx = 0;
        for (uint256 i = 0; i < _registeredProtocols.length; i++) {
            if (_protocols[_registeredProtocols[i]].supportsCallbacks) {
                result[idx++] = _registeredProtocols[i];
            }
        }
        return result;
    }

    // =========================================================================
    //                    ISSUER FUNCTIONS (minting for issuance)
    // =========================================================================

    /**
     * @notice Issues new shares. Only callable by ISSUER or TRANSFER_AGENT.
     * @dev This is the initial issuance function, separate from corporate actions.
     */
    function issue(address to, uint256 amount) external onlyRole(ISSUER_ROLE) {
        uint256 shares = _amountToShares(amount);
        _shares[to] += shares;
        _totalShares += shares;
        _writeShareCheckpoint(to);
        _writeTotalShareCheckpoint();
        emit Transfer(address(0), to, amount);
    }

    /**
     * @notice Redeems (burns) shares. Only callable by ISSUER or TRANSFER_AGENT.
     */
    function redeem(address from, uint256 amount) external onlyRole(ISSUER_ROLE) {
        uint256 shares = _amountToShares(amount);
        require(_shares[from] >= shares, "ERCA: insufficient balance");
        _shares[from] -= shares;
        _totalShares -= shares;
        _writeShareCheckpoint(from);
        _writeTotalShareCheckpoint();
        emit Transfer(from, address(0), amount);
    }

    // =========================================================================
    //                   ROLE MANAGEMENT
    // =========================================================================

    function grantRole(bytes32 role, address account) external onlyRole(ADMIN_ROLE) {
        _roles[role][account] = true;
    }

    function revokeRole(bytes32 role, address account) external onlyRole(ADMIN_ROLE) {
        _roles[role][account] = false;
    }

    function hasRole(bytes32 role, address account) external view returns (bool) {
        return _roles[role][account];
    }

    // =========================================================================
    //                      INTERNAL FUNCTIONS
    // =========================================================================

    function _transfer(address from, address to, uint256 amount) internal {
        require(from != address(0), "ERCA: transfer from zero");
        require(to != address(0), "ERCA: transfer to zero");

        uint256 shares = _amountToShares(amount);
        require(_shares[from] >= shares, "ERCA: insufficient balance");

        unchecked { _shares[from] -= shares; }
        _shares[to] += shares;

        _writeShareCheckpoint(from);
        _writeShareCheckpoint(to);

        emit Transfer(from, to, amount);
    }

    function _sharesToAmount(uint256 shares) internal view returns (uint256) {
        return (shares * _scaleFactor) / SCALE_FACTOR_BASE;
    }

    function _amountToShares(uint256 amount) internal view returns (uint256) {
        return (amount * SCALE_FACTOR_BASE) / _scaleFactor;
    }

    function _checkCallbackSupport(address protocol) internal view returns (bool) {
        try ICorporateActionReceiver(protocol).supportsCorporateActions() returns (bool supported) {
            return supported;
        } catch {
            return false;
        }
    }

    function _notifyActionAnnounced(
        uint256 actionId,
        CAT.ActionType actionType,
        uint256 executeAt,
        bytes memory data
    ) internal {
        for (uint256 i = 0; i < _registeredProtocols.length; i++) {
            address protocol = _registeredProtocols[i];
            if (_protocols[protocol].supportsCallbacks) {
                try ICorporateActionReceiver(protocol).onActionAnnounced(
                    address(this),
                    uint8(actionType),
                    executeAt,
                    data
                ) {} catch {
                    // Non-critical — protocol will be notified again during execution
                }
            }
        }
    }

    function _notifyTransferStateChange(bool frozen) internal {
        for (uint256 i = 0; i < _registeredProtocols.length; i++) {
            address protocol = _registeredProtocols[i];
            if (_protocols[protocol].supportsCallbacks) {
                try ICorporateActionReceiver(protocol).onTransferStateChange(
                    address(this),
                    frozen
                ) {} catch {}
            }
        }
    }

    // =========================================================================
    //                  CHECKPOINT HELPERS
    // =========================================================================

    function _writeShareCheckpoint(address account) internal {
        Checkpoint[] storage checkpoints = _shareCheckpoints[account];
        if (checkpoints.length > 0 && checkpoints[checkpoints.length - 1].blockNumber == block.number) {
            checkpoints[checkpoints.length - 1].shares = _shares[account];
        } else {
            checkpoints.push(Checkpoint({
                blockNumber: block.number,
                shares: _shares[account]
            }));
        }
    }

    function _writeTotalShareCheckpoint() internal {
        if (_totalShareCheckpoints.length > 0 &&
            _totalShareCheckpoints[_totalShareCheckpoints.length - 1].blockNumber == block.number) {
            _totalShareCheckpoints[_totalShareCheckpoints.length - 1].shares = _totalShares;
        } else {
            _totalShareCheckpoints.push(Checkpoint({
                blockNumber: block.number,
                shares: _totalShares
            }));
        }
    }

    function _getSharesAt(address account, uint256 blockNumber) internal view returns (uint256) {
        return _findCheckpointValue(_shareCheckpoints[account], blockNumber);
    }

    function _getTotalSharesAt(uint256 blockNumber) internal view returns (uint256) {
        return _findCheckpointValue(_totalShareCheckpoints, blockNumber);
    }

    function _findCheckpointValue(Checkpoint[] storage checkpoints, uint256 blockNumber) internal view returns (uint256) {
        if (checkpoints.length == 0) return 0;

        // Binary search for the checkpoint at or before blockNumber
        if (checkpoints[checkpoints.length - 1].blockNumber <= blockNumber) {
            return checkpoints[checkpoints.length - 1].shares;
        }
        if (checkpoints[0].blockNumber > blockNumber) return 0;

        uint256 low = 0;
        uint256 high = checkpoints.length - 1;
        while (low < high) {
            uint256 mid = (low + high + 1) / 2;
            if (checkpoints[mid].blockNumber <= blockNumber) {
                low = mid;
            } else {
                high = mid - 1;
            }
        }
        return checkpoints[low].shares;
    }

    function _getScaleFactorAt(uint256 blockNumber) internal view returns (uint256) {
        if (_scaleCheckpoints.length == 0) return SCALE_FACTOR_BASE;

        if (_scaleCheckpoints[_scaleCheckpoints.length - 1].blockNumber <= blockNumber) {
            return _scaleCheckpoints[_scaleCheckpoints.length - 1].scaleFactor;
        }
        if (_scaleCheckpoints[0].blockNumber > blockNumber) return SCALE_FACTOR_BASE;

        uint256 low = 0;
        uint256 high = _scaleCheckpoints.length - 1;
        while (low < high) {
            uint256 mid = (low + high + 1) / 2;
            if (_scaleCheckpoints[mid].blockNumber <= blockNumber) {
                low = mid;
            } else {
                high = mid - 1;
            }
        }
        return _scaleCheckpoints[low].scaleFactor;
    }

    // =========================================================================
    //                  EXTERNAL TRANSFER HELPER
    // =========================================================================

    function _externalTransfer(address token, address to, uint256 amount) internal returns (bool) {
        (bool success, bytes memory data) = token.call(
            abi.encodeWithSignature("transfer(address,uint256)", to, amount)
        );
        return success && (data.length == 0 || abi.decode(data, (bool)));
    }
}
