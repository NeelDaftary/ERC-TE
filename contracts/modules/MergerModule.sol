// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {ICorporateActionModule} from "../interfaces/ICorporateActionModule.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title MergerModule
 * @notice Handles merger/acquisition token conversion for ERC-CA tokens.
 *
 * MECHANISM:
 *   A merger converts Token B into Token A at a fixed ratio (e.g., 1 B = 0.7 A).
 *   This is the most destructive corporate action — Token B effectively ceases to exist.
 *
 * CHALLENGES FOR DeFi:
 *   - AMM pools with Token B become worthless and must be wound down
 *   - Lending collateral must convert atomically (or borrowers face liquidation)
 *   - Open derivative positions must settle or convert
 *   - Bridge-held tokens on L2 must mirror the conversion
 *
 * EXECUTION FLOW:
 *   1. Issuer announces merger with (newToken, ratio, cashComponent, deadline)
 *   2. PREPARE phase (7-day minimum): protocols are notified, begin preparing
 *      - AMMs should block new LP deposits
 *      - Lending protocols should block new borrows against Token B
 *   3. EXECUTE: 
 *      - Token B enters CONVERTING state (transfers disabled)
 *      - New tokens deposited into Token B contract for conversion
 *      - All protocols notified via onMerger()
 *      - Protocols begin internal position migration
 *   4. POST-EXECUTE:
 *      - Holders call convert() on Token B to exchange for Token A
 *      - Protocols call convert() for their held balances
 *      - After conversionDeadline, forced conversion may be triggered
 *
 * CASH + STOCK MERGERS:
 *   Many mergers include a cash component (e.g., 0.5 Token A + $10 per Token B).
 *   This module handles mixed consideration by distributing cash alongside conversion.
 */
contract MergerModule is ICorporateActionModule {

    // =========================================================================
    //                            STATE
    // =========================================================================

    struct MergerState {
        address oldToken;
        address newToken;
        uint256 conversionNum;
        uint256 conversionDen;
        address cashComponent;      // address(0) if pure stock merger
        uint256 cashPerShare;       // Cash per 1e18 shares
        uint256 conversionDeadline;
        uint256 totalNewTokensDeposited;
        uint256 totalCashDeposited;
        uint256 totalConverted;     // Old shares converted so far
        bool isExecuted;
        bool isFinalized;
    }

    mapping(uint256 => MergerState) public mergers;

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event MergerPrepared(uint256 indexed actionId, address newToken, uint256 convNum, uint256 convDen);
    event ConversionFundsDeposited(uint256 indexed actionId, uint256 newTokenAmount, uint256 cashAmount);
    event ForcedConversion(uint256 indexed actionId, uint256 totalConverted);

    // =========================================================================
    //                   ICorporateActionModule
    // =========================================================================

    function actionType() external pure override returns (CAT.ActionType) {
        return CAT.ActionType.MERGER;
    }

    function validate(
        address /* token */,
        bytes calldata params
    ) external view override returns (bool) {
        CAT.MergerParams memory p = abi.decode(params, (CAT.MergerParams));

        require(p.newToken != address(0), "MergerModule: zero new token");
        require(p.conversionNum > 0 && p.conversionDen > 0, "MergerModule: zero ratio");
        require(
            p.conversionDeadline > block.timestamp + 14 days,
            "MergerModule: deadline too soon (min 14 days)"
        );

        // If there's a cash component, verify the payment token
        if (p.cashPerShare > 0) {
            require(p.cashComponent != address(0), "MergerModule: cash token required");
        }

        return true;
    }

    function prepare(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override {
        CAT.MergerParams memory p = abi.decode(params, (CAT.MergerParams));

        // Calculate how many new tokens and cash are needed
        uint256 totalShares = IERCA(token).totalShares();
        uint256 newTokensNeeded = (totalShares * p.conversionNum) / p.conversionDen;
        // Adjust for scaleFactor to get actual token amounts
        newTokensNeeded = (newTokensNeeded * IERCA(token).scaleFactor()) / 1e18;

        mergers[actionId] = MergerState({
            oldToken: token,
            newToken: p.newToken,
            conversionNum: p.conversionNum,
            conversionDen: p.conversionDen,
            cashComponent: p.cashComponent,
            cashPerShare: p.cashPerShare,
            conversionDeadline: p.conversionDeadline,
            totalNewTokensDeposited: 0,
            totalCashDeposited: 0,
            totalConverted: 0,
            isExecuted: false,
            isFinalized: false
        });

        emit MergerPrepared(actionId, p.newToken, p.conversionNum, p.conversionDen);
    }

    /**
     * @notice Deposit the conversion funds (new tokens + optional cash).
     * @dev Called by the issuer/acquirer after prepare, before execute.
     *      The acquirer must approve this contract for the new tokens and cash.
     */
    function depositConversionFunds(
        uint256 actionId,
        uint256 newTokenAmount,
        uint256 cashAmount
    ) external {
        MergerState storage merger = mergers[actionId];
        require(!merger.isExecuted, "MergerModule: already executed");

        if (newTokenAmount > 0) {
            require(
                _transferFrom(merger.newToken, msg.sender, address(this), newTokenAmount),
                "MergerModule: new token deposit failed"
            );
            merger.totalNewTokensDeposited += newTokenAmount;
        }

        if (cashAmount > 0 && merger.cashComponent != address(0)) {
            require(
                _transferFrom(merger.cashComponent, msg.sender, address(this), cashAmount),
                "MergerModule: cash deposit failed"
            );
            merger.totalCashDeposited += cashAmount;
        }

        emit ConversionFundsDeposited(actionId, newTokenAmount, cashAmount);
    }

    function execute(
        address token,
        uint256 actionId,
        bytes calldata params
    ) external override returns (bool) {
        CAT.MergerParams memory p = abi.decode(params, (CAT.MergerParams));
        MergerState storage merger = mergers[actionId];
        require(!merger.isExecuted, "MergerModule: already executed");

        // Verify sufficient funds are deposited
        uint256 totalShares = IERCA(token).totalShares();
        uint256 newTokensNeeded = (totalShares * p.conversionNum) / p.conversionDen;
        newTokensNeeded = (newTokensNeeded * IERCA(token).scaleFactor()) / 1e18;

        require(
            merger.totalNewTokensDeposited >= newTokensNeeded,
            "MergerModule: insufficient new tokens deposited"
        );

        if (p.cashPerShare > 0) {
            uint256 cashNeeded = (totalShares * p.cashPerShare) / 1e18;
            require(
                merger.totalCashDeposited >= cashNeeded,
                "MergerModule: insufficient cash deposited"
            );
        }

        merger.isExecuted = true;

        // 1. Set conversion parameters on the old token
        //    After this, holders can call token.convert() to exchange
        IERCAMutations(token).setMergerConversion(
            p.newToken,
            p.conversionNum,
            p.conversionDen
        );

        // 2. Transfer new tokens to the old token contract for conversion claims
        _transfer(merger.newToken, token, merger.totalNewTokensDeposited);

        // 3. Notify all registered protocols
        CAT.ActionRecord memory action = IERCA(token).getAction(actionId);
        address[] memory protocols = IERCAMutations(token).getCallbackProtocols();
        bytes memory callbackData = abi.encode(p);

        for (uint256 i = 0; i < protocols.length; i++) {
            try ICorporateActionReceiver(protocols[i]).onMerger(
                token,
                p.newToken,
                p.conversionNum,
                p.conversionDen,
                p.conversionDeadline,
                callbackData
            ) returns (bytes4 selector) {
                require(
                    selector == ICorporateActionReceiver.onMerger.selector,
                    "MergerModule: invalid callback return"
                );
            } catch (bytes memory reason) {
                emit CAT.ActionFailed(actionId, protocols[i], reason);
            }
        }

        emit CAT.MergerExecuted(actionId, p.newToken, p.conversionNum, p.conversionDen);

        return true;
    }

    function cancel(
        address /* token */,
        uint256 actionId,
        bytes calldata /* params */
    ) external override {
        MergerState storage merger = mergers[actionId];
        require(!merger.isExecuted, "MergerModule: cannot cancel after execution");

        // Return deposited funds
        if (merger.totalNewTokensDeposited > 0) {
            _transfer(merger.newToken, msg.sender, merger.totalNewTokensDeposited);
        }
        if (merger.totalCashDeposited > 0 && merger.cashComponent != address(0)) {
            _transfer(merger.cashComponent, msg.sender, merger.totalCashDeposited);
        }
    }

    function requiresTransferFreeze() external pure override returns (bool) {
        return true; // Transfers MUST be frozen during merger execution
    }

    function recommendedDelay() external pure override returns (uint256) {
        return 168 hours; // 7 days minimum for mergers
    }

    function description() external pure override returns (string memory) {
        return "ERC-CA Merger Module: Token conversion lifecycle for mergers and acquisitions";
    }

    // =========================================================================
    //                      INTERNAL HELPERS
    // =========================================================================

    function _transfer(address erc20, address to, uint256 amount) internal {
        (bool success, bytes memory data) = erc20.call(
            abi.encodeWithSignature("transfer(address,uint256)", to, amount)
        );
        require(success && (data.length == 0 || abi.decode(data, (bool))), "MergerModule: transfer failed");
    }

    function _transferFrom(address erc20, address from, address to, uint256 amount) internal returns (bool) {
        (bool success, bytes memory data) = erc20.call(
            abi.encodeWithSignature("transferFrom(address,address,uint256)", from, to, amount)
        );
        return success && (data.length == 0 || abi.decode(data, (bool)));
    }
}

interface IERCAMutations {
    function setMergerConversion(address targetToken, uint256 convNum, uint256 convDen) external;
    function getCallbackProtocols() external view returns (address[] memory);
}
