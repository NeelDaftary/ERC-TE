// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ICorporateActionReceiver} from "../../contracts/interfaces/ICorporateActionReceiver.sol";

/// @dev Full implementation of ICorporateActionReceiver for testing.
///      Records call counts and last-seen parameters for assertions.
///      Set `shouldRevert = true` to simulate a misbehaving protocol.
contract MockReceiver is ICorporateActionReceiver {
    // ---- split ----
    uint256 public splitCallCount;
    uint256 public lastSplitNumerator;
    uint256 public lastSplitDenominator;

    // ---- dividend ----
    uint256 public dividendCallCount;
    uint256 public lastDividendAmountPerShare;

    // ---- generic lifecycle ----
    uint256 public announcedCallCount;
    uint256 public transferStateCallCount;

    // ---- griefing flag ----
    bool public shouldRevert;

    function setShouldRevert(bool value) external {
        shouldRevert = value;
    }

    function supportsCorporateActions() external pure override returns (bool) {
        return true;
    }

    function onSplit(
        address,
        uint256 numerator,
        uint256 denominator,
        uint256,
        bytes calldata
    ) external override returns (bytes4) {
        if (shouldRevert) revert("MockReceiver: deliberate revert");
        splitCallCount++;
        lastSplitNumerator = numerator;
        lastSplitDenominator = denominator;
        return ICorporateActionReceiver.onSplit.selector;
    }

    function onCashDividend(
        address,
        address,
        uint256 amountPerShare,
        uint256,
        uint256,
        bytes calldata
    ) external override returns (bytes4) {
        if (shouldRevert) revert("MockReceiver: deliberate revert");
        dividendCallCount++;
        lastDividendAmountPerShare = amountPerShare;
        return ICorporateActionReceiver.onCashDividend.selector;
    }

    function onStockDividend(address, uint256, uint256, uint256, bytes calldata)
        external override returns (bytes4)
    {
        return ICorporateActionReceiver.onStockDividend.selector;
    }

    function onSpinoff(address, address, uint256, uint256, uint256, bytes calldata)
        external override returns (bytes4)
    {
        return ICorporateActionReceiver.onSpinoff.selector;
    }

    function onMerger(address, address, uint256, uint256, uint256, bytes calldata)
        external override returns (bytes4)
    {
        return ICorporateActionReceiver.onMerger.selector;
    }

    function onRightsIssue(address, address, uint256, uint256, address, uint256, bytes calldata)
        external override returns (bytes4)
    {
        return ICorporateActionReceiver.onRightsIssue.selector;
    }

    function onTenderOffer(address, uint256, address, uint256, uint256, bytes calldata)
        external override returns (bytes4)
    {
        return ICorporateActionReceiver.onTenderOffer.selector;
    }

    function onMetadataChange(address, string calldata, string calldata)
        external override returns (bytes4)
    {
        return ICorporateActionReceiver.onMetadataChange.selector;
    }

    function onActionAnnounced(address, uint8, uint256, bytes calldata)
        external override returns (bytes4)
    {
        announcedCallCount++;
        return ICorporateActionReceiver.onActionAnnounced.selector;
    }

    function onTransferStateChange(address, bool) external override returns (bytes4) {
        transferStateCallCount++;
        return ICorporateActionReceiver.onTransferStateChange.selector;
    }
}
