// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity 0.8.35;

import {LoanState} from "../libraries/Types.sol";

/// @title IP2PCompliance
/// @notice Jurisdiction profile for regulated peer-to-peer lending, modelled on the Reserve Bank of India's
/// Master Direction for NBFC-P2P lending platforms (2017, as amended on 16 Aug 2024). See
/// docs/compliance/RBI_P2P.md for the rule-by-rule mapping and what code cannot cover.
///
/// A loan is "regulated" when its borrower's identity country equals `rules.country` at proposal. For such a loan
/// the protocol is only a matching intermediary:
/// - clean loans only: no collateral, no voucher stakes, no insurance basket, no reserve; lenders bear any loss;
/// - lenders are verified residents of the same country who choose each loan themselves (no pooled vault bids);
/// - on-platform exposure caps per lender, per lender-borrower pair and per borrower; tenure cap;
/// - lender funds can enter only in the last `escrowWindow` of the auction and must be drawn or refunded within
///   `escrowWindow` after it, approximating the T+1 escrow rule;
/// - a platform fee fixed at funding and never linked to repayment, disclosed in the key fact statement;
/// - a cooling-off period in which the borrower can exit by paying principal plus interest for days used.
/// Residents of the regulated country cannot lend into loans outside it (no international flow of funds).
interface IP2PCompliance {
    /// @dev All amounts are in the loan asset's units. The RBI limits are rupee amounts, so on an INR-denominated
    /// asset they are set 1:1; on any other asset governance must convert them.
    struct Rules {
        uint16 country; // ISO 3166-1 numeric code of the regulated jurisdiction (356 = India); 0 turns the profile off
        uint64 maxTerm; // tenure cap (RBI: 36 months)
        uint64 escrowWindow; // bidding window before auction end and drawdown window after it (RBI: T+1)
        uint64 coolingOff; // borrower exit window after drawdown (Digital Lending Directions)
        uint64 declarationTtl; // how long a participant's signed declaration stays valid
        uint16 platformFeeBps; // fee on principal, fixed at funding, taken at drawdown
        address feeRecipient; // the licensed platform entity's account
        uint256 maxLenderPerBorrower; // one lender to one borrower (RBI: Rs 50,000)
        uint256 maxLenderTotal; // one lender to all borrowers (RBI: Rs 10 lakh)
        uint256 maxLenderTotalCertified; // same, with a net-worth certificate on file (RBI: Rs 50 lakh)
        uint256 maxBorrowerTotal; // one borrower from all lenders (RBI: Rs 10 lakh)
        bytes32 lenderTermsHash; // version of the lender declaration (risk affirmation + limit certificate)
        bytes32 borrowerTermsHash; // version of the borrower declaration (limit certificate + credit data consent)
    }

    /// @notice Lender exposure recorded for one loan, keyed by lender wallet.
    struct Exposure {
        bytes32 lender; // lender person id
        bytes32 borrower; // borrower person id
        uint256 amount;
    }

    struct Declaration {
        bytes32 termsHash;
        uint64 at;
    }

    /// @notice Public portfolio figures for regulated loans (the platform publishes these monthly).
    struct Stats {
        uint64 funded;
        uint64 repaid;
        uint64 defaulted;
        uint64 expired; // funded but never drawn down
        uint256 outstandingPrincipal;
        uint256 defaultedPrincipal;
    }

    /// @notice Key fact statement for a funded loan, shown to the borrower before signing and to lenders.
    struct KeyFacts {
        bool regulated;
        uint256 principal;
        uint256 fee;
        uint256 netDisbursed;
        uint256 totalRepayable;
        uint256 installment;
        uint64 term;
        uint16 numInstallments;
        uint256 aprBps; // all-in annual cost on the amount received, simple-interest basis
        uint64 coolingOff;
    }

    event RulesSet(Rules rules);
    event Declared(address indexed account, bool indexed asLender, bytes32 termsHash);
    event NetWorthCertified(bytes32 indexed person, uint64 validUntil);
    event LoanRegulated(uint256 indexed loanId, bytes32 indexed borrower);
    event LenderExposureChanged(uint256 indexed loanId, address indexed lender, uint256 amount);
    event LoanFeeFixed(uint256 indexed loanId, uint256 fee);
    event LoanClosed(uint256 indexed loanId, LoanState outcome);

    error OnlyRegistry();
    error OnlyAuction();
    error TermTooLong(uint64 term, uint64 maxTerm);
    error DeclarationRequired(address account, bool asLender);
    error StaleTerms(bytes32 given, bytes32 current);
    error CrossBorder(address account, uint16 country);
    error PooledLendingNotAllowed();
    error BidWindowNotOpen(uint64 opensAt);
    error LenderBorrowerCapExceeded(uint256 exposure, uint256 cap);
    error LenderCapExceeded(uint256 exposure, uint256 cap);
    error BorrowerCapExceeded(uint256 exposure, uint256 cap);
    error CoolingOffOver(uint256 loanId);
    error UnknownPerson(address account);

    // ---------------------------------------------------------------- participants

    /// @notice Sign the current declaration. Lenders affirm they understand there is no guarantee of return and
    /// they can lose the entire principal, and certify their exposure across all P2P platforms is within the
    /// limits. Borrowers certify their borrowing across all platforms is within the limit and consent to credit
    /// data sharing. `termsHash` must equal the current version.
    function declare(bool asLender, bytes32 termsHash) external;

    /// @notice Free lender capacity held by a loan that has cleared or ended. Anyone may call.
    function sync(uint256 loanId, address lender) external;

    /// @notice Record a net-worth certificate (e.g. from a chartered accountant) that lifts the lender cap.
    /// COMPLIANCE_ROLE only.
    function setNetWorthCertified(bytes32 person, uint64 validUntil) external;

    // ---------------------------------------------------------------- hooks (registry / auction only)

    /// @notice On proposal. Marks the loan regulated if the borrower is in the regulated country and enforces the
    /// tenure cap, the borrower declaration and the borrower cap. Returns whether the loan is regulated.
    function onPropose(uint256 loanId, address borrower, uint16 country, uint256 principal, uint64 term)
        external
        returns (bool regulated);

    /// @notice On every bid. Regulated loans: residents only, no pooled bids, declaration, bid window, lender caps.
    /// Other loans: residents of the regulated country may not bid (no outward flow of funds).
    function onBid(uint256 loanId, address lender, address borrower, uint256 amount, uint64 auctionEnd, bool pooled)
        external;

    /// @notice On settlement of a regulated loan whose other funding checks passed. Returns a cancel reason (zero
    /// if fundable) and the latest drawdown time. Records borrower exposure and fixes the fee when fundable.
    function onFunded(uint256 loanId, address borrower, uint256 principal, uint64 auctionEnd)
        external
        returns (bytes32 reason, uint64 drawdownBy);

    /// @notice On drawdown of a regulated loan. Checks the payout recipient and returns the fixed fee and where it
    /// goes.
    function onDrawdown(uint256 loanId, address borrower, address recipient)
        external
        view
        returns (uint256 fee, address feeRecipient);

    /// @notice On repayment, default or expiry of a regulated loan. Frees borrower exposure and updates stats.
    function onClosed(uint256 loanId, LoanState outcome) external;

    // ---------------------------------------------------------------- views

    /// @notice Reverts unless `account` is a verified resident of the regulated country.
    function requireResident(address account) external view;

    /// @notice Amount that closes a regulated loan inside the cooling-off period: principal plus interest at the
    /// loan rate for the days used (at least one). Reverts after the window.
    function coolingOffPayoff(uint256 loanId, uint256 principal, uint16 rateBps, uint64 start, uint64 term)
        external
        view
        returns (uint256);

    function rules() external view returns (Rules memory);
    function isRegulated(uint256 loanId) external view returns (bool);
    function hasValidDeclaration(address account, bool asLender) external view returns (bool);
    function lenderCap(bytes32 person) external view returns (uint256);
    function keyFacts(uint256 loanId) external view returns (KeyFacts memory);
    function stats() external view returns (Stats memory);
}
