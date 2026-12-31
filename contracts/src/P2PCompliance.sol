// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ProtocolAccess} from "./libraries/ProtocolAccess.sol";
import {BPS, YEAR, LoanState} from "./libraries/Types.sol";
import {IP2PCompliance} from "./interfaces/IP2PCompliance.sol";
import {IIdentityGate} from "./interfaces/IIdentityGate.sol";
import {ILoanRegistry} from "./interfaces/ILoanRegistry.sol";
import {IRateAuction} from "./interfaces/IRateAuction.sol";

/// @title P2PCompliance
/// @notice See {IP2PCompliance}. Exposure accounting is conservative: a bid counts at its full amount from the
/// moment it is placed, and only `sync` lowers it (to the filled position once the loan clears, to zero once the
/// loan ends). Recorded exposure is therefore never below the true exposure, so the caps cannot be overrun.
contract P2PCompliance is IP2PCompliance, ProtocolAccess {
    bytes32 public constant COMPLIANCE_ROLE = keccak256("COMPLIANCE_ROLE");

    bytes32 public constant REASON_BORROWER_CAP = "BORROWER_CAP";
    bytes32 public constant REASON_ESCROW_WINDOW = "ESCROW_WINDOW";
    bytes32 public constant REASON_RESIDENCY = "RESIDENCY";

    uint16 public constant MAX_FEE_BPS = 1_000;

    IIdentityGate public immutable gate;
    ILoanRegistry public immutable registry;
    IRateAuction public immutable auction;

    Rules private _rules;
    Stats private _stats;

    mapping(uint256 loanId => bool) public isRegulated;
    mapping(uint256 loanId => bytes32 person) public borrowerOf;
    mapping(uint256 loanId => uint256) public feeOf;
    mapping(uint256 loanId => uint256) public fundedPrincipalOf; // zero once closed
    mapping(uint256 loanId => mapping(address lender => Exposure)) private _exposures;

    mapping(bytes32 lender => uint256) public lenderExposure;
    mapping(bytes32 lender => mapping(bytes32 borrower => uint256)) public pairExposure;
    mapping(bytes32 borrower => uint256) public borrowerExposure;
    mapping(bytes32 person => uint64) public netWorthCertifiedUntil;
    mapping(bool asLender => mapping(address account => Declaration)) private _declarations;

    constructor(
        address admin,
        address guardian,
        IIdentityGate gate_,
        ILoanRegistry registry_,
        IRateAuction auction_,
        Rules memory rules_
    ) ProtocolAccess(admin, guardian) {
        if (address(gate_) == address(0) || address(registry_) == address(0) || address(auction_) == address(0)) {
            revert ZeroAddress();
        }
        gate = gate_;
        registry = registry_;
        auction = auction_;
        _setRules(rules_);
    }

    modifier onlyRegistry() {
        if (msg.sender != address(registry)) revert OnlyRegistry();
        _;
    }

    // ---------------------------------------------------------------- participants

    /// @inheritdoc IP2PCompliance
    function declare(bool asLender, bytes32 termsHash) external {
        bytes32 current = asLender ? _rules.lenderTermsHash : _rules.borrowerTermsHash;
        if (termsHash != current) revert StaleTerms(termsHash, current);
        _declarations[asLender][msg.sender] = Declaration(termsHash, uint64(block.timestamp));
        emit Declared(msg.sender, asLender, termsHash);
    }

    /// @inheritdoc IP2PCompliance
    function sync(uint256 loanId, address lender) external {
        Exposure storage e = _exposures[loanId][lender];
        uint256 old = e.amount;
        if (old == 0) return;
        LoanState s = registry.loanOf(loanId).state;
        uint256 next;
        if (s == LoanState.Open) next = old; // bids are still live
        else if (s == LoanState.Funded || s == LoanState.Active) next = Math.min(
            old, auction.positionOf(loanId, lender)
        );
        if (next == old) return;
        uint256 freed = old - next;
        e.amount = next;
        lenderExposure[e.lender] -= freed;
        pairExposure[e.lender][e.borrower] -= freed;
        emit LenderExposureChanged(loanId, lender, next);
    }

    /// @inheritdoc IP2PCompliance
    function setNetWorthCertified(bytes32 person, uint64 validUntil) external onlyRole(COMPLIANCE_ROLE) {
        netWorthCertifiedUntil[person] = validUntil;
        emit NetWorthCertified(person, validUntil);
    }

    // ---------------------------------------------------------------- hooks

    /// @inheritdoc IP2PCompliance
    function onPropose(uint256 loanId, address borrower, uint16 country, uint256 principal, uint64 term)
        external
        onlyRegistry
        returns (bool)
    {
        Rules storage r = _rules;
        if (r.country == 0 || country != r.country) return false;
        if (term > r.maxTerm) revert TermTooLong(term, r.maxTerm);
        _requireDeclaration(borrower, false);
        bytes32 person = gate.personOf(borrower);
        if (person == bytes32(0)) revert UnknownPerson(borrower);
        uint256 exposure = borrowerExposure[person] + principal;
        if (exposure > r.maxBorrowerTotal) revert BorrowerCapExceeded(exposure, r.maxBorrowerTotal);
        isRegulated[loanId] = true;
        borrowerOf[loanId] = person;
        emit LoanRegulated(loanId, person);
        return true;
    }

    /// @inheritdoc IP2PCompliance
    function onBid(uint256 loanId, address lender, address, uint256 amount, uint64 auctionEnd, bool pooled) external {
        if (msg.sender != address(auction)) revert OnlyAuction();
        Rules storage r = _rules;
        if (!isRegulated[loanId]) {
            // No outward flow: residents of the regulated country lend only into loans regulated there.
            if (r.country != 0 && !pooled && _countryOf(lender) == r.country) revert CrossBorder(lender, r.country);
            return;
        }
        // Each lender approves each borrower: no vault or other pooled allocator, which would also offer the
        // lender a liquidity option.
        if (pooled) revert PooledLendingNotAllowed();
        requireResident(lender);
        _requireDeclaration(lender, true);
        uint64 opensAt = auctionEnd - r.escrowWindow;
        if (block.timestamp < opensAt) revert BidWindowNotOpen(opensAt);

        bytes32 lp = gate.personOf(lender);
        bytes32 bp = borrowerOf[loanId];
        uint256 pair = pairExposure[lp][bp] + amount;
        if (pair > r.maxLenderPerBorrower) revert LenderBorrowerCapExceeded(pair, r.maxLenderPerBorrower);
        uint256 total = lenderExposure[lp] + amount;
        uint256 cap = lenderCap(lp);
        if (total > cap) revert LenderCapExceeded(total, cap);

        pairExposure[lp][bp] = pair;
        lenderExposure[lp] = total;
        Exposure storage e = _exposures[loanId][lender];
        e.lender = lp;
        e.borrower = bp;
        e.amount += amount;
        emit LenderExposureChanged(loanId, lender, e.amount);
    }

    /// @inheritdoc IP2PCompliance
    function onFunded(uint256 loanId, address borrower, uint256 principal, uint64 auctionEnd)
        external
        onlyRegistry
        returns (bytes32 reason, uint64 drawdownBy)
    {
        if (!isRegulated[loanId]) return (bytes32(0), type(uint64).max);
        Rules storage r = _rules;
        drawdownBy = auctionEnd + r.escrowWindow;
        if (block.timestamp > drawdownBy) return (REASON_ESCROW_WINDOW, drawdownBy);
        if (_countryOf(borrower) != r.country) return (REASON_RESIDENCY, drawdownBy);
        bytes32 bp = borrowerOf[loanId];
        uint256 exposure = borrowerExposure[bp] + principal;
        if (exposure > r.maxBorrowerTotal) return (REASON_BORROWER_CAP, drawdownBy);

        borrowerExposure[bp] = exposure;
        fundedPrincipalOf[loanId] = principal;
        uint256 fee = Math.mulDiv(principal, r.platformFeeBps, BPS);
        feeOf[loanId] = fee;
        _stats.funded += 1;
        _stats.outstandingPrincipal += principal;
        emit LoanFeeFixed(loanId, fee);
    }

    /// @inheritdoc IP2PCompliance
    function onDrawdown(uint256 loanId, address borrower, address recipient)
        external
        view
        returns (uint256 fee, address feeRecipient)
    {
        if (recipient != borrower) requireResident(recipient);
        feeRecipient = _rules.feeRecipient;
        fee = feeRecipient == address(0) ? 0 : feeOf[loanId]; // no recipient on file: the fee is waived
    }

    /// @inheritdoc IP2PCompliance
    function onClosed(uint256 loanId, LoanState outcome) external onlyRegistry {
        uint256 p = fundedPrincipalOf[loanId];
        if (p == 0) return;
        fundedPrincipalOf[loanId] = 0;
        borrowerExposure[borrowerOf[loanId]] -= p;
        _stats.outstandingPrincipal -= p;
        if (outcome == LoanState.Repaid) {
            _stats.repaid += 1;
        } else if (outcome == LoanState.Defaulted) {
            _stats.defaulted += 1;
            _stats.defaultedPrincipal += p;
        } else {
            _stats.expired += 1;
        }
        emit LoanClosed(loanId, outcome);
    }

    // ---------------------------------------------------------------- views

    /// @inheritdoc IP2PCompliance
    function requireResident(address account) public view {
        uint16 c = _rules.country;
        if (c == 0 || _countryOf(account) != c) revert CrossBorder(account, c);
    }

    /// @inheritdoc IP2PCompliance
    function coolingOffPayoff(uint256 loanId, uint256 principal, uint16 rateBps, uint64 start, uint64 term)
        external
        view
        returns (uint256)
    {
        if (!isRegulated[loanId] || start == 0 || block.timestamp > start + _rules.coolingOff) {
            revert CoolingOffOver(loanId);
        }
        uint256 used = Math.max(1, Math.ceilDiv(block.timestamp - start, 1 days)) * 1 days;
        if (used > term) used = term;
        return principal + Math.mulDiv(principal * rateBps, used, YEAR * BPS, Math.Rounding.Ceil);
    }

    /// @inheritdoc IP2PCompliance
    function rules() external view returns (Rules memory) {
        return _rules;
    }

    /// @inheritdoc IP2PCompliance
    function stats() external view returns (Stats memory) {
        return _stats;
    }

    /// @inheritdoc IP2PCompliance
    function hasValidDeclaration(address account, bool asLender) public view returns (bool) {
        Declaration storage d = _declarations[asLender][account];
        bytes32 current = asLender ? _rules.lenderTermsHash : _rules.borrowerTermsHash;
        return d.at != 0 && d.termsHash == current && block.timestamp <= d.at + _rules.declarationTtl;
    }

    /// @inheritdoc IP2PCompliance
    function lenderCap(bytes32 person) public view returns (uint256) {
        return
            netWorthCertifiedUntil[person] >= block.timestamp ? _rules.maxLenderTotalCertified : _rules.maxLenderTotal;
    }

    /// @notice Recorded exposure of `lender` in `loanId`.
    function exposureOf(uint256 loanId, address lender) external view returns (Exposure memory) {
        return _exposures[loanId][lender];
    }

    /// @inheritdoc IP2PCompliance
    function keyFacts(uint256 loanId) external view returns (KeyFacts memory k) {
        ILoanRegistry.Loan memory l = registry.loanOf(loanId);
        ILoanRegistry.Dues memory d = registry.duesOf(loanId);
        k.regulated = isRegulated[loanId];
        k.principal = l.principal;
        k.term = l.term;
        k.numInstallments = l.numInstallments;
        k.fee = k.regulated ? feeOf[loanId] : d.reserveFee;
        k.netDisbursed = l.principal - k.fee;
        k.totalRepayable = d.totalDue;
        if (k.regulated) k.coolingOff = _rules.coolingOff;
        if (d.totalDue == 0) return k; // not funded yet: the rate is set by the auction
        k.installment = Math.ceilDiv(d.totalDue, l.numInstallments);
        k.aprBps = Math.mulDiv(d.totalDue - k.netDisbursed, YEAR * BPS, k.netDisbursed * l.term, Math.Rounding.Ceil);
    }

    // ---------------------------------------------------------------- governance

    /// @notice Replace the rules. Loans already regulated stay regulated.
    function setRules(Rules calldata r) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setRules(r);
    }

    // ---------------------------------------------------------------- internals

    function _countryOf(address account) internal view returns (uint16 country) {
        (, country) = gate.borrowerProfile(account); // reverts if unverified, sanctioned or blocked
    }

    function _requireDeclaration(address account, bool asLender) internal view {
        if (!hasValidDeclaration(account, asLender)) revert DeclarationRequired(account, asLender);
    }

    function _setRules(Rules memory r) internal {
        _checkBounds(r.maxTerm, 1 days, 1_825 days);
        _checkBounds(r.escrowWindow, 1 hours, 1 days);
        _checkBounds(r.coolingOff, 1 days, 30 days);
        _checkBounds(r.declarationTtl, 1 days, 366 days);
        _checkBounds(r.platformFeeBps, 0, MAX_FEE_BPS);
        _checkBounds(r.maxLenderPerBorrower, 1, r.maxLenderTotal);
        _checkBounds(r.maxLenderTotal, r.maxLenderPerBorrower, r.maxLenderTotalCertified);
        _checkBounds(r.maxBorrowerTotal, 1, type(uint128).max);
        if (r.platformFeeBps > 0 && r.feeRecipient == address(0)) revert ZeroAddress();
        if (r.lenderTermsHash == bytes32(0) || r.borrowerTermsHash == bytes32(0)) revert ZeroAddress();
        _rules = r;
        emit RulesSet(r);
    }
}
