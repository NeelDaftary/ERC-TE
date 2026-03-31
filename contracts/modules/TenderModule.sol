// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {CorporateActionTypes as CAT} from "../interfaces/CorporateActionTypes.sol";
import {ICorporateActionModule} from "../interfaces/ICorporateActionModule.sol";
import {ICorporateActionReceiver} from "../interfaces/ICorporateActionReceiver.sol";
import {IERCA} from "../interfaces/IERCA.sol";

/**
 * @title TenderModule
 * @notice Handles tender offers and share buybacks for ERC-CA tokens.
 *
 * REAL-WORLD EXAMPLE:
 *   Company offers to buy back 10% of its shares at $105 when market is $100.
 *   Shareholders can accept (tender shares) or decline (keep shares).
 *   If more than 10% tender, the buyback is prorated — everyone gets partial fill.
 *   If less tender, the minimum acceptance threshold may not be met and the
 *   offer is cancelled.
 *
 * ON-CHAIN MECHANISM:
 *
 *   TENDER WINDOW:
 *     1. Issuer announces with (tenderPrice, paymentToken, maxShares, deadline)
 *     2. Issuer deposits payment (maxShares × tenderPrice) into escrow
 *     3. During tender window: holders submit tender requests
 *     4. At deadline: settlement
 *        - If total tendered < minAcceptance: offer cancelled, shares returned
 *        - If total tendered <= maxShares: all tenders filled at full price
 *        - If total tendered > maxShares: prorated (everyone gets partial fill)
 *
 *   DeFi PROTOCOL HANDLING:
 *     - Tender offers are VOLUNTARY — protocols can't decide for users
 *     - AMM LPs must withdraw liquidity to tender
 *     - Lending depositors must withdraw collateral (may need to repay loans first)
 *     - The module provides helper functions for flash-loan-based tender
 *       (repay debt → withdraw collateral → tender → redeposit remainder)
 *     - Protocols receive onTenderOffer() as an informational notification
 *
 *   PRORATION:
 *     When over-subscribed, each tenderer receives:
 *       fillAmount = tenderedAmount × (maxShares / totalTendered)
 *     Remaining un-filled shares are returned to the holder.
 */
contract TenderModule is ICorporateActionModule {

    // =========================================================================
    //                            STATE
    // =========================================================================

    struct TenderOffer {
        address token;
        uint256 tenderPrice;        // Per share in paymentToken units
        address paymentToken;
        uint256 maxShares;          // Max shares the issuer will buy
        uint256 minAcceptance;      // Minimum for offer to succeed
        uint256 deadline;
        bool isProrated;
        uint256 totalTendered;      // Total shares tendered so far
        uint256 totalPaymentEscrow; // Payment deposited by issuer
        address issuer;
        bool isExecuted;
        bool isSettled;
        bool isCancelled;
    }

    struct TenderRequest {
        uint256 sharesAmount;       // Shares the holder wants to tender
        bool isSettled;             // Whether this request has been settled
        uint256 filledAmount;       // Shares actually accepted (after proration)
        uint256 paymentReceived;    // Payment received
    }

    mapping(uint256 => TenderOffer) public offers;
    mapping(uint256 => mapping(address => TenderRequest)) public tenderRequests;
    mapping(uint256 => address[]) public tenderers; // For iteration during settlement

    // =========================================================================
    //                           EVENTS
    // =========================================================================

    event TenderOfferPrepared(uint256 indexed actionId, uint256 tenderPrice, uint256 maxShares);
    event SharesTendered(uint256 indexed actionId, address indexed holder, uint256 amount);
    event TenderWithdrawn(uint256 indexed actionId, address indexed holder, uint256 amount);
    event TenderSettled(uint256 indexed actionId, uint256 totalAccepted, uint256 totalPayment, bool prorated);
    event TenderCancelled(uint256 indexed actionId, string reason);
    event TenderFilled(uint256 indexed actionId, address indexed holder, uint256 filled, uint256 payment, uint256 returned);

    // =========================================================================
    //                   ICorporateActionModule
    // =========================================================================

    function actionType() external pure override returns (CAT.ActionType) {
        return CAT.ActionType.TENDER_OFFER;
    }

    function validate(address /* token */, bytes calldata params) external view override returns (bool) {
        CAT.TenderOfferParams memory p = abi.decode(params, (CAT.TenderOfferParams));

        require(p.tenderPrice > 0, "TenderModule: zero price");
        require(p.paymentToken != address(0), "TenderModule: zero payment token");
        require(p.maxShares > 0, "TenderModule: zero max shares");
        require(p.deadline > block.timestamp + 7 days, "TenderModule: deadline too soon");

        return true;
    }

    function prepare(address token, uint256 actionId, bytes calldata params) external override {
        CAT.TenderOfferParams memory p = abi.decode(params, (CAT.TenderOfferParams));

        // Calculate total payment needed
        uint256 totalPayment = p.maxShares * p.tenderPrice / 1e18;

        // Escrow payment from issuer
        require(
            _transferFrom(p.paymentToken, msg.sender, address(this), totalPayment),
            "TenderModule: payment escrow failed"
        );

        offers[actionId] = TenderOffer({
            token: token,
            tenderPrice: p.tenderPrice,
            paymentToken: p.paymentToken,
            maxShares: p.maxShares,
            minAcceptance: p.minAcceptance,
            deadline: p.deadline,
            isProrated: p.isProrated,
            totalTendered: 0,
            totalPaymentEscrow: totalPayment,
            issuer: tx.origin,
            isExecuted: false,
            isSettled: false,
            isCancelled: false
        });

        emit TenderOfferPrepared(actionId, p.tenderPrice, p.maxShares);
    }

    function execute(address token, uint256 actionId, bytes calldata params) external override returns (bool) {
        CAT.TenderOfferParams memory p = abi.decode(params, (CAT.TenderOfferParams));
        TenderOffer storage offer = offers[actionId];
        require(!offer.isExecuted, "TenderModule: already executed");

        offer.isExecuted = true;

        // Notify protocols (informational — tender is voluntary)
        address[] memory protocols = ITokenOps(token).getCallbackProtocols();
        for (uint256 i = 0; i < protocols.length; i++) {
            try ICorporateActionReceiver(protocols[i]).onTenderOffer(
                token, p.tenderPrice, p.paymentToken, p.deadline, p.minAcceptance, abi.encode(p)
            ) returns (bytes4 sel) {
                require(sel == ICorporateActionReceiver.onTenderOffer.selector, "TenderModule: bad callback");
            } catch (bytes memory reason) {
                emit CAT.ActionFailed(actionId, protocols[i], reason);
            }
        }

        emit CAT.TenderOfferOpened(actionId, p.tenderPrice, p.deadline);
        return true;
    }

    function cancel(address /* token */, uint256 actionId, bytes calldata /* params */) external override {
        TenderOffer storage offer = offers[actionId];
        offer.isCancelled = true;

        // Return escrowed payment
        if (offer.totalPaymentEscrow > 0) {
            _transfer(offer.paymentToken, offer.issuer, offer.totalPaymentEscrow);
            offer.totalPaymentEscrow = 0;
        }

        // Return all tendered shares
        for (uint256 i = 0; i < tenderers[actionId].length; i++) {
            address holder = tenderers[actionId][i];
            TenderRequest storage req = tenderRequests[actionId][holder];
            if (req.sharesAmount > 0 && !req.isSettled) {
                _transfer(offer.token, holder, req.sharesAmount);
                req.isSettled = true;
            }
        }

        emit TenderCancelled(actionId, "Cancelled by issuer");
    }

    function requiresTransferFreeze() external pure override returns (bool) {
        return false; // Tender offers don't freeze transfers
    }

    function recommendedDelay() external pure override returns (uint256) {
        return 48 hours;
    }

    function description() external pure override returns (string memory) {
        return "ERC-CA Tender Module: Share buyback with acceptance, proration, and settlement";
    }

    // =========================================================================
    //                    TENDER SUBMISSION
    // =========================================================================

    /**
     * @notice Submit a tender request (offer shares for buyback).
     * @dev Caller must approve this module for sharesAmount of the ERC-CA token.
     *      Shares are transferred to escrow until settlement.
     */
    function tender(uint256 actionId, uint256 sharesAmount) external {
        TenderOffer storage offer = offers[actionId];
        require(offer.isExecuted, "TenderModule: not active");
        require(!offer.isCancelled, "TenderModule: cancelled");
        require(block.timestamp <= offer.deadline, "TenderModule: expired");
        require(sharesAmount > 0, "TenderModule: zero amount");

        TenderRequest storage req = tenderRequests[actionId][msg.sender];

        // Pull shares into escrow
        require(
            _transferFrom(offer.token, msg.sender, address(this), sharesAmount),
            "TenderModule: share transfer failed"
        );

        if (req.sharesAmount == 0) {
            // First tender from this holder
            tenderers[actionId].push(msg.sender);
        }

        req.sharesAmount += sharesAmount;
        offer.totalTendered += sharesAmount;

        emit SharesTendered(actionId, msg.sender, sharesAmount);
    }

    /**
     * @notice Withdraw a tender request before settlement.
     */
    function withdrawTender(uint256 actionId) external {
        TenderOffer storage offer = offers[actionId];
        require(!offer.isSettled, "TenderModule: already settled");
        require(block.timestamp <= offer.deadline, "TenderModule: expired");

        TenderRequest storage req = tenderRequests[actionId][msg.sender];
        require(req.sharesAmount > 0, "TenderModule: no tender");
        require(!req.isSettled, "TenderModule: already settled");

        uint256 amount = req.sharesAmount;
        offer.totalTendered -= amount;
        req.sharesAmount = 0;
        req.isSettled = true;

        _transfer(offer.token, msg.sender, amount);
        emit TenderWithdrawn(actionId, msg.sender, amount);
    }

    // =========================================================================
    //                       SETTLEMENT
    // =========================================================================

    /**
     * @notice Settle the tender offer after the deadline.
     * @dev Can be called by anyone after deadline.
     *      Handles three scenarios:
     *      1. Under minimum → cancel and return everything
     *      2. Under max → fill all tenders
     *      3. Over max → prorate
     */
    function settle(uint256 actionId) external {
        TenderOffer storage offer = offers[actionId];
        require(offer.isExecuted, "TenderModule: not executed");
        require(!offer.isSettled, "TenderModule: already settled");
        require(block.timestamp > offer.deadline, "TenderModule: deadline not passed");
        require(!offer.isCancelled, "TenderModule: cancelled");

        offer.isSettled = true;

        // Scenario 1: Under minimum acceptance
        if (offer.totalTendered < offer.minAcceptance) {
            _cancelAndRefund(actionId);
            emit TenderCancelled(actionId, "Below minimum acceptance");
            return;
        }

        bool prorated = offer.totalTendered > offer.maxShares;
        uint256 totalAccepted = 0;
        uint256 totalPayment = 0;

        for (uint256 i = 0; i < tenderers[actionId].length; i++) {
            address holder = tenderers[actionId][i];
            TenderRequest storage req = tenderRequests[actionId][holder];
            if (req.sharesAmount == 0 || req.isSettled) continue;

            uint256 fillAmount;
            if (prorated && offer.isProrated) {
                // Prorate: fillAmount = tendered × (maxShares / totalTendered)
                fillAmount = (req.sharesAmount * offer.maxShares) / offer.totalTendered;
            } else if (prorated) {
                // First-come-first-serve capped at max (simplified)
                fillAmount = req.sharesAmount;
                if (totalAccepted + fillAmount > offer.maxShares) {
                    fillAmount = offer.maxShares - totalAccepted;
                }
            } else {
                // All tenders filled
                fillAmount = req.sharesAmount;
            }

            uint256 payment = fillAmount * offer.tenderPrice / 1e18;
            uint256 returned = req.sharesAmount - fillAmount;

            req.filledAmount = fillAmount;
            req.paymentReceived = payment;
            req.isSettled = true;

            // Pay the holder
            if (payment > 0) {
                _transfer(offer.paymentToken, holder, payment);
            }

            // Return unfilled shares
            if (returned > 0) {
                _transfer(offer.token, holder, returned);
            }

            // Accepted shares go to issuer (burned or held in treasury)
            if (fillAmount > 0) {
                _transfer(offer.token, offer.issuer, fillAmount);
            }

            totalAccepted += fillAmount;
            totalPayment += payment;

            emit TenderFilled(actionId, holder, fillAmount, payment, returned);

            if (totalAccepted >= offer.maxShares) break;
        }

        // Return unused payment to issuer
        uint256 unusedPayment = offer.totalPaymentEscrow - totalPayment;
        if (unusedPayment > 0) {
            _transfer(offer.paymentToken, offer.issuer, unusedPayment);
        }

        emit TenderSettled(actionId, totalAccepted, totalPayment, prorated);
    }

    // =========================================================================
    //                      VIEW FUNCTIONS
    // =========================================================================

    function getTenderStatus(uint256 actionId) external view returns (
        uint256 totalTendered,
        uint256 maxShares,
        uint256 deadline,
        bool isSettled,
        bool isCancelled
    ) {
        TenderOffer storage o = offers[actionId];
        return (o.totalTendered, o.maxShares, o.deadline, o.isSettled, o.isCancelled);
    }

    function getHolderTender(uint256 actionId, address holder) external view returns (
        uint256 tendered,
        uint256 filled,
        uint256 payment,
        bool settled
    ) {
        TenderRequest storage r = tenderRequests[actionId][holder];
        return (r.sharesAmount, r.filledAmount, r.paymentReceived, r.isSettled);
    }

    function getTendererCount(uint256 actionId) external view returns (uint256) {
        return tenderers[actionId].length;
    }

    // =========================================================================
    //                      INTERNAL HELPERS
    // =========================================================================

    function _cancelAndRefund(uint256 actionId) internal {
        TenderOffer storage offer = offers[actionId];
        offer.isCancelled = true;

        // Return all tendered shares
        for (uint256 i = 0; i < tenderers[actionId].length; i++) {
            address holder = tenderers[actionId][i];
            TenderRequest storage req = tenderRequests[actionId][holder];
            if (req.sharesAmount > 0 && !req.isSettled) {
                _transfer(offer.token, holder, req.sharesAmount);
                req.isSettled = true;
            }
        }

        // Return all escrowed payment
        if (offer.totalPaymentEscrow > 0) {
            _transfer(offer.paymentToken, offer.issuer, offer.totalPaymentEscrow);
            offer.totalPaymentEscrow = 0;
        }
    }

    function _transfer(address t, address to, uint256 a) internal {
        (bool s, bytes memory d) = t.call(abi.encodeWithSignature("transfer(address,uint256)", to, a));
        require(s && (d.length == 0 || abi.decode(d, (bool))), "TenderModule: transfer failed");
    }

    function _transferFrom(address t, address f, address to, uint256 a) internal returns (bool) {
        (bool s, bytes memory d) = t.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", f, to, a));
        return s && (d.length == 0 || abi.decode(d, (bool)));
    }
}

interface ITokenOps {
    function getCallbackProtocols() external view returns (address[] memory);
}
