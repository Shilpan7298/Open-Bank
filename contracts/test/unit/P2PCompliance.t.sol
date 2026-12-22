// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.24;

import {SystemFixture} from "../utils/SystemFixture.sol";
import {DeployLib} from "../../script/DeployLib.sol";
import {ProtocolAccess} from "../../src/libraries/ProtocolAccess.sol";
import {ILoanRegistry} from "../../src/interfaces/ILoanRegistry.sol";
import {IP2PCompliance} from "../../src/interfaces/IP2PCompliance.sol";
import {P2PCompliance} from "../../src/P2PCompliance.sol";
import {IVouchingModule} from "../../src/interfaces/IVouchingModule.sol";
import {IIdentityGate} from "../../src/interfaces/IIdentityGate.sol";
import {BPS, YEAR, LoanState, Tier} from "../../src/libraries/Types.sol";

/// @notice RBI NBFC-P2P profile (docs/compliance/RBI_P2P.md). Borrowers and lenders onboarded in India (356) are
/// regulated; the fixture's other actors (countries 1, 2, 999) are not.
contract P2PComplianceTest is SystemFixture {
    uint16 constant IN = DeployLib.INDIA;
    uint64 constant WINDOW = 12 hours;

    address ib = makeAddr("indianBorrower");
    address ib2 = makeAddr("indianBorrower2");
    address ib3 = makeAddr("indianBorrower3");
    address il1 = makeAddr("indianLender1");
    address il2 = makeAddr("indianLender2");
    address il3 = makeAddr("indianLender3");
    address platform = makeAddr("platformEntity");

    function setUp() public override {
        super.setUp();
        s.gate.setCountryTier(IN, Tier.A);
        address[6] memory actors = [ib, ib2, ib3, il1, il2, il3];
        for (uint256 i; i < actors.length; i++) {
            s.usdc.mint(actors[i], 10_000_000e6);
            vm.startPrank(actors[i]);
            s.usdc.approve(address(s.auction), type(uint256).max);
            s.usdc.approve(address(s.registry), type(uint256).max);
            vm.stopPrank();
            _onboard(actors[i], IN);
        }
        _declare(ib, false);
        _declare(ib2, false);
        _declare(ib3, false);
        _declare(il1, true);
        _declare(il2, true);
        _declare(il3, true);
    }

    // ---------------------------------------------------------------- helpers

    function _declare(address who, bool asLender) internal {
        vm.prank(who);
        s.compliance.declare(asLender, asLender ? DeployLib.RBI_LENDER_TERMS : DeployLib.RBI_BORROWER_TERMS);
    }

    function _regOpen(address who, uint256 principal) internal returns (uint256 id) {
        id = _propose(who, principal);
        _scoreLoan(id, who, 2, 0);
        _open(id);
    }

    function _toWindow(uint256 id) internal {
        vm.warp(s.registry.loanOf(id).auctionEnd - WINDOW);
    }

    /// Regulated loan of P that clears at 9% (il1 600 at 8%, il2 600 at 9%).
    function _regFunded() internal returns (uint256 id) {
        id = _regOpen(ib, P);
        _toWindow(id);
        _bid(id, il1, 600e6, 800);
        _bid(id, il2, 600e6, 900);
        assertTrue(_settle(id), "settle");
    }

    function _regActive() internal returns (uint256 id) {
        id = _regFunded();
        vm.prank(ib);
        s.registry.drawdown(id, keccak256("agreement"));
    }

    function _rules() internal view returns (IP2PCompliance.Rules memory) {
        return s.compliance.rules();
    }

    function _person(address who) internal view returns (bytes32) {
        return s.gate.personOf(who);
    }

    // ---------------------------------------------------------------- RBI-01 scope

    function test_indianBorrowerLoanIsRegulated_othersAreNot() public {
        uint256 reg = _propose(ib, P);
        uint256 other = _propose(borrower, P);
        assertTrue(s.registry.loanOf(reg).regulated);
        assertTrue(s.compliance.isRegulated(reg));
        assertFalse(s.registry.loanOf(other).regulated);
        assertFalse(s.compliance.isRegulated(other));
    }

    function test_profileOff_noLoanIsRegulated() public {
        IP2PCompliance.Rules memory r = _rules();
        r.country = 0;
        s.compliance.setRules(r);
        assertFalse(s.registry.loanOf(_propose(ib, P)).regulated);
    }

    /// Unsetting the profile would strand regulated loans (settle, default and expiry call it), so it cannot be
    /// zeroed; a replacement profile keeps an in-flight regulated loan live through default.
    function test_complianceNeverZero_replacementKeepsLoansLive() public {
        vm.expectRevert(ProtocolAccess.ZeroAddress.selector);
        s.registry.setCompliance(IP2PCompliance(address(0)));
        vm.expectRevert(ProtocolAccess.ZeroAddress.selector);
        s.auction.setCompliance(IP2PCompliance(address(0)));

        uint256 id = _regActive();
        P2PCompliance replacement =
            new P2PCompliance(address(this), guardian, s.gate, s.registry, s.auction, DeployLib.rbiRules());
        s.registry.setCompliance(replacement);
        s.auction.setCompliance(replacement);
        vm.warp(block.timestamp + TERM + 31 days);
        s.registry.markDefault(id);
        assertEq(uint8(_state(id)), uint8(LoanState.Defaulted));
    }

    // ---------------------------------------------------------------- RBI-02 tenure

    function test_tenureCappedAt36Months() public {
        // Launch defaults, with the registry's own term ceiling raised so only the compliance cap applies.
        s.registry.setParams(ILoanRegistry.Params(3 days, 7 days, 30 days, 30 days, 1_825 days, 24, 400, 10, 10e6));
        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.TermTooLong.selector, 1_096 days, 1_095 days));
        s.registry.propose(P, 1_096 days, 6, 1_500, SECTOR, 0);
        vm.prank(ib);
        s.registry.propose(P, 1_095 days, 6, 1_500, SECTOR, 0);
        // A borrower elsewhere is not bound by the Indian tenure cap.
        vm.prank(borrower);
        s.registry.propose(P, 1_500 days, 6, 1_500, SECTOR, 0);
    }

    // ---------------------------------------------------------------- RBI-03 declarations

    function test_borrowerNeedsDeclaration() public {
        address fresh = makeAddr("freshIndian");
        _onboard(fresh, IN);
        vm.prank(fresh);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.DeclarationRequired.selector, fresh, false));
        s.registry.propose(P, TERM, 6, 1_500, SECTOR, 0);
    }

    function test_declarationExpiresAndStaleTermsRejected() public {
        vm.warp(block.timestamp + 181 days);
        assertFalse(s.compliance.hasValidDeclaration(ib, false));
        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.DeclarationRequired.selector, ib, false));
        s.registry.propose(P, TERM, 6, 1_500, SECTOR, 0);

        // New terms version: old signatures stop counting and the old hash cannot be signed any more.
        IP2PCompliance.Rules memory r = _rules();
        r.borrowerTermsHash = keccak256("OBP.declaration.borrower.v2");
        s.compliance.setRules(r);
        vm.prank(ib);
        vm.expectRevert(
            abi.encodeWithSelector(
                IP2PCompliance.StaleTerms.selector, DeployLib.RBI_BORROWER_TERMS, r.borrowerTermsHash
            )
        );
        s.compliance.declare(false, DeployLib.RBI_BORROWER_TERMS);
        vm.prank(ib);
        s.compliance.declare(false, r.borrowerTermsHash);
        assertTrue(s.compliance.hasValidDeclaration(ib, false));
    }

    function test_lenderNeedsDeclaration() public {
        address fresh = makeAddr("freshLender");
        _onboard(fresh, IN);
        s.usdc.mint(fresh, 1_000e6);
        vm.prank(fresh);
        s.usdc.approve(address(s.auction), type(uint256).max);
        uint256 id = _regOpen(ib, P);
        _toWindow(id);
        vm.prank(fresh);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.DeclarationRequired.selector, fresh, true));
        s.auction.placeBid(id, 100e6, 800);
    }

    // ---------------------------------------------------------------- RBI-04 clean loans only

    function test_cleanLoan_noCollateralNoVouchersNoInsurance() public {
        uint256 id = _propose(ib, P);
        _scoreLoan(id, ib, 2, 5_000); // the score asks for 50% cover: ignored, cover is not allowed
        _open(id);
        ILoanRegistry.Loan memory l = s.registry.loanOf(id);
        assertEq(l.requiredCollateral, 0);
        assertEq(l.requiredCover, 0);

        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(ILoanRegistry.WrongState.selector, id, LoanState.Open));
        s.registry.postCollateral(id, 100e6);
        vm.prank(v1);
        vm.expectRevert(abi.encodeWithSelector(IVouchingModule.CoverCapExceeded.selector, 100e6, 0));
        s.vouching.stake(id, 100e6);

        _toWindow(id);
        _bid(id, il1, 600e6, 800);
        _bid(id, il2, 600e6, 900);
        assertTrue(_settle(id));
        ILoanRegistry.Dues memory d = s.registry.duesOf(id);
        assertEq(d.insuredExposure, 0, "no insurance");
        assertEq(d.insurancePremiumDue + d.voucherPremiumDue, 0, "no premiums");
        assertEq(d.totalDue, d.lenderDue);
        assertEq(s.basket.exposureOf(s.basket.basketIdOf(2, Tier.A)), 0);
    }

    // ---------------------------------------------------------------- RBI-05/06 who may lend

    function test_pooledBidsRejected() public {
        uint256 id = _regOpen(ib, P);
        address pool = makeAddr("pool");
        s.auction.grantRole(s.auction.EXEMPT_LENDER_ROLE(), pool);
        _toWindow(id);
        vm.prank(pool);
        vm.expectRevert(IP2PCompliance.PooledLendingNotAllowed.selector);
        s.auction.placeBid(id, 100e6, 800);
    }

    function test_foreignLenderCannotFundIndianLoan() public {
        uint256 id = _regOpen(ib, P);
        _toWindow(id);
        vm.prank(l1);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.CrossBorder.selector, l1, IN));
        s.auction.placeBid(id, 100e6, 800);
    }

    function test_indianLenderCannotFundForeignLoan() public {
        uint256 id = _openLoan(borrower, P);
        vm.prank(il1);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.CrossBorder.selector, il1, IN));
        s.auction.placeBid(id, 100e6, 800);
        // Foreign lenders and the pooled vault are unaffected on foreign loans.
        _bid(id, l1, 100e6, 800);
    }

    // ---------------------------------------------------------------- RBI-07 escrow timing (T+1)

    function test_bidsOnlyInTheEscrowWindow() public {
        uint256 id = _regOpen(ib, P);
        uint64 opens = s.registry.loanOf(id).auctionEnd - WINDOW;
        vm.warp(opens - 1);
        vm.prank(il1);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.BidWindowNotOpen.selector, opens));
        s.auction.placeBid(id, 100e6, 800);
        vm.warp(opens);
        _bid(id, il1, 100e6, 800);
    }

    function test_lateSettleCancels_fundsRefundable() public {
        uint256 id = _regOpen(ib, P);
        _toWindow(id);
        uint256 b1 = _bid(id, il1, 600e6, 800);
        _bid(id, il2, 600e6, 900);
        uint64 end = s.registry.loanOf(id).auctionEnd;
        vm.warp(end + WINDOW + 1);
        vm.expectEmit(address(s.registry));
        emit ILoanRegistry.LoanCancelled(id, "ESCROW_WINDOW");
        assertFalse(s.registry.settle(id));
        assertEq(s.auction.refundable(id, b1), 600e6);
        assertEq(s.compliance.borrowerExposure(_person(ib)), 0);
    }

    function test_drawdownDeadlineIsEscrowWindow_thenExpires() public {
        uint256 id = _regFunded();
        ILoanRegistry.Loan memory l = s.registry.loanOf(id);
        assertEq(l.drawdownDeadline, l.auctionEnd + WINDOW, "deadline");
        vm.warp(l.drawdownDeadline + 1);
        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(ILoanRegistry.DrawdownExpired.selector, id));
        s.registry.drawdown(id, keccak256("agreement"));
        s.registry.cancelExpired(id);
        assertEq(uint8(_state(id)), uint8(LoanState.Cancelled));
        assertEq(s.compliance.borrowerExposure(_person(ib)), 0);
        assertEq(s.compliance.stats().expired, 1);
    }

    // ---------------------------------------------------------------- RBI-08..10 exposure caps

    function _smallCaps() internal {
        IP2PCompliance.Rules memory r = _rules();
        r.maxLenderPerBorrower = 600e6;
        r.maxLenderTotal = 1_500e6;
        r.maxLenderTotalCertified = 3_000e6;
        r.maxBorrowerTotal = 1_500e6;
        s.compliance.setRules(r);
    }

    function test_lenderToBorrowerCap() public {
        _smallCaps();
        uint256 a = _regOpen(ib, P);
        _toWindow(a);
        _bid(a, il1, 600e6, 800);
        vm.prank(il1);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.LenderBorrowerCapExceeded.selector, 610e6, 600e6));
        s.auction.placeBid(a, 10e6, 800);
        // The pair cap spans the borrower's loans, not just one loan.
        uint256 b = _regOpen(ib, 500e6);
        _toWindow(b);
        vm.prank(il1);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.LenderBorrowerCapExceeded.selector, 605e6, 600e6));
        s.auction.placeBid(b, 5e6, 800);
    }

    function test_lenderAggregateCap_andNetWorthCertificate() public {
        _smallCaps();
        uint256 a = _regOpen(ib, P);
        uint256 b = _regOpen(ib2, P);
        uint256 c = _regOpen(ib3, P);
        _toWindow(a);
        _bid(a, il1, 600e6, 800);
        _bid(b, il1, 600e6, 800);
        vm.prank(il1);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.LenderCapExceeded.selector, 1_800e6, 1_500e6));
        s.auction.placeBid(c, 600e6, 800);

        bytes32 person = _person(il1);
        vm.expectRevert(); // only COMPLIANCE_ROLE records certificates
        vm.prank(il1);
        s.compliance.setNetWorthCertified(person, uint64(block.timestamp + 365 days));
        s.compliance.grantRole(s.compliance.COMPLIANCE_ROLE(), address(this));
        s.compliance.setNetWorthCertified(person, uint64(block.timestamp + 1 hours));
        assertEq(s.compliance.lenderCap(person), 3_000e6);
        _bid(c, il1, 600e6, 800);
        vm.warp(block.timestamp + 2 hours); // certificate lapsed: back to the base cap for new bids
        assertEq(s.compliance.lenderCap(person), 1_500e6);
    }

    function test_borrowerCap_atProposalAndAtFunding() public {
        _smallCaps();
        uint256 a = _regOpen(ib, P);
        uint256 b = _regOpen(ib, P); // both pass at proposal: nothing funded yet
        _toWindow(a);
        _bid(a, il1, 500e6, 800);
        _bid(a, il2, 500e6, 800);
        _bid(b, il3, 500e6, 800);
        _bid(b, il2, 100e6, 800);
        _bid(b, il1, 100e6, 800);
        // il1 and il2 are now at the 600 pair cap with this borrower; a fourth resident lender fills b.
        address il4 = makeAddr("indianLender4");
        _onboard(il4, IN);
        _declare(il4, true);
        s.usdc.mint(il4, 1_000e6);
        vm.prank(il4);
        s.usdc.approve(address(s.auction), type(uint256).max);
        _bid(b, il4, 300e6, 800);
        assertTrue(_settle(a));
        vm.expectEmit(address(s.registry));
        emit ILoanRegistry.LoanCancelled(b, "BORROWER_CAP");
        assertFalse(s.registry.settle(b));
        assertEq(s.compliance.borrowerExposure(_person(ib)), P);

        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.BorrowerCapExceeded.selector, 1_600e6, 1_500e6));
        s.registry.propose(600e6, TERM, 6, 1_500, SECTOR, 0);
    }

    function test_syncFreesCapacity() public {
        uint256 id = _regOpen(ib, P);
        _toWindow(id);
        _bid(id, il1, 600e6, 800);
        _bid(id, il2, 600e6, 900);
        _bid(id, il3, 300e6, 900);
        assertTrue(_settle(id));
        // Marginal bids at 9% share the remaining 400 pro rata, rounded up.
        s.compliance.sync(id, il2);
        uint256 bidAmt = 600e6;
        uint256 filled = (bidAmt * 400e6 + 900e6 - 1) / 900e6;
        assertEq(s.auction.positionOf(id, il2), filled);
        assertEq(s.compliance.exposureOf(id, il2).amount, filled);
        assertEq(s.compliance.lenderExposure(_person(il2)), filled);
        vm.prank(ib);
        s.registry.drawdown(id, keccak256("agreement"));
        ILoanRegistry.Dues memory d = s.registry.duesOf(id);
        vm.prank(ib);
        s.registry.repay(id, d.totalDue);
        s.compliance.sync(id, il1);
        s.compliance.sync(id, il2);
        assertEq(s.compliance.lenderExposure(_person(il1)), 0);
        assertEq(s.compliance.pairExposure(_person(il2), _person(ib)), 0);
        assertEq(s.compliance.borrowerExposure(_person(ib)), 0);
    }

    // ---------------------------------------------------------------- RBI-11 fees and reserve

    function test_feeFixedAtFunding_paidToPlatform_notToReserve() public {
        IP2PCompliance.Rules memory r = _rules();
        r.platformFeeBps = 200;
        r.feeRecipient = platform;
        s.compliance.setRules(r);
        uint256 id = _regFunded();
        assertEq(s.compliance.feeOf(id), 20e6);
        r.platformFeeBps = 900; // later changes never touch a funded loan
        s.compliance.setRules(r);

        uint256 reserveBefore = s.usdc.balanceOf(address(s.reserve));
        uint256 ibBefore = s.usdc.balanceOf(ib);
        vm.prank(ib);
        s.registry.drawdown(id, keccak256("agreement"));
        assertEq(s.usdc.balanceOf(platform), 20e6);
        assertEq(s.usdc.balanceOf(ib) - ibBefore, 980e6);
        assertEq(s.usdc.balanceOf(address(s.reserve)), reserveBefore, "reserve untouched");
        assertEq(s.registry.totalOutstandingPrincipal(), 0, "outside the reserve base");
        assertEq(s.registry.duesOf(id).reserveFee, 20e6);
    }

    function test_keyFactStatement() public {
        IP2PCompliance.Rules memory r = _rules();
        r.platformFeeBps = 200;
        r.feeRecipient = platform;
        s.compliance.setRules(r);
        uint256 id = _regOpen(ib, P);
        IP2PCompliance.KeyFacts memory k = s.compliance.keyFacts(id);
        assertTrue(k.regulated);
        assertEq(k.totalRepayable, 0, "rate not known before the auction");
        _toWindow(id);
        _bid(id, il1, 600e6, 800);
        _bid(id, il2, 600e6, 900);
        assertTrue(_settle(id));

        k = s.compliance.keyFacts(id);
        uint256 interest = (P * 900 * TERM + YEAR * BPS - 1) / (YEAR * BPS);
        assertEq(k.fee, 20e6);
        assertEq(k.netDisbursed, 980e6);
        assertEq(k.totalRepayable, P + interest);
        assertEq(k.installment, (P + interest + 5) / 6);
        assertEq(k.coolingOff, 3 days);
        // All-in cost on the cash received is above the 9% lender rate because of the fee.
        uint256 apr = ((P + interest - 980e6) * YEAR * BPS + 980e6 * TERM - 1) / (980e6 * TERM);
        assertEq(k.aprBps, apr);
        assertGt(k.aprBps, 900);
    }

    // ---------------------------------------------------------------- RBI-12 lenders bear the loss

    function test_default_lendersBearWholeLoss() public {
        uint256 id = _regActive();
        uint256 reserveBefore = s.usdc.balanceOf(address(s.reserve));
        uint256 basketBefore = s.usdc.balanceOf(address(s.basket));
        vm.warp(block.timestamp + TERM + 31 days);
        ILoanRegistry.Dues memory d = s.registry.duesOf(id);
        vm.expectEmit(address(s.registry));
        emit ILoanRegistry.LoanDefaulted(id, d.lenderDue, 0);
        s.registry.markDefault(id);
        assertEq(s.registry.claimable(id, il1), 0);
        assertEq(s.usdc.balanceOf(address(s.reserve)), reserveBefore, "no reserve payout");
        assertEq(s.usdc.balanceOf(address(s.basket)), basketBefore, "no insurance payout");
        IP2PCompliance.Stats memory st = s.compliance.stats();
        assertEq(st.defaulted, 1);
        assertEq(st.defaultedPrincipal, P);
        assertEq(st.outstandingPrincipal, 0);
    }

    // ---------------------------------------------------------------- RBI-13 domestic flows only

    function test_payoutOnlyToResidents() public {
        uint256 id = _regFunded();
        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.CrossBorder.selector, l1, IN));
        s.registry.drawdownTo(id, keccak256("agreement"), l1);
        address unknown = makeAddr("unknownShop");
        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(IIdentityGate.NotVerified.selector, unknown));
        s.registry.drawdownTo(id, keccak256("agreement"), unknown);
        vm.prank(ib);
        s.registry.drawdownTo(id, keccak256("agreement"), il3); // a verified resident supplier
    }

    function test_thirdPartyRepayOnlyFromResidents() public {
        uint256 id = _regActive();
        vm.prank(l1);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.CrossBorder.selector, l1, IN));
        s.registry.repay(id, 10e6);
        vm.prank(il3);
        s.registry.repay(id, 10e6);
        vm.prank(ib);
        s.registry.repay(id, 10e6);
        assertEq(s.registry.duesOf(id).repaid, 20e6);
    }

    function test_borrowerCanRepayEvenAfterIdentityLapses() public {
        uint256 id = _regActive();
        bytes32 uid = s.gate.identityOf(ib);
        vm.prank(attester);
        s.eas.revoke(uid);
        assertFalse(s.gate.isEligibleBorrower(ib));
        vm.prank(ib);
        s.registry.repay(id, 10e6);
        assertEq(s.registry.duesOf(id).repaid, 10e6);
    }

    // ---------------------------------------------------------------- RBI-14 cooling-off

    function test_coolingOffExit_paysPrincipalPlusDaysUsed() public {
        uint256 id = _regActive();
        vm.warp(block.timestamp + 1 hours);
        uint256 payoff = P + (P * 900 * 1 days + YEAR * BPS - 1) / (YEAR * BPS);
        uint256 before = s.usdc.balanceOf(ib);
        vm.prank(ib);
        s.registry.exitCoolingOff(id);
        assertEq(before - s.usdc.balanceOf(ib), payoff);
        assertEq(uint8(_state(id)), uint8(LoanState.Repaid));
        uint256 c1 = s.registry.claimable(id, il1);
        uint256 c2 = s.registry.claimable(id, il2);
        assertApproxEqAbs(c1 + c2, payoff, 2);
        assertEq(s.credit.historyOf(ib).repaidLoans, 1);
        assertEq(s.compliance.borrowerExposure(_person(ib)), 0);
    }

    function test_coolingOff_closedAfterWindowOrPartialRepay_andForOtherLoans() public {
        uint256 id = _regActive();
        vm.prank(ib);
        s.registry.repay(id, 10e6);
        vm.prank(ib);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.CoolingOffOver.selector, id));
        s.registry.exitCoolingOff(id);

        uint256 id2 = _regOpen(ib2, 500e6);
        _toWindow(id2);
        _bid(id2, il3, 500e6, 800);
        assertTrue(_settle(id2));
        vm.prank(ib2);
        s.registry.drawdown(id2, keccak256("agreement"));
        vm.warp(block.timestamp + 3 days + 1);
        vm.prank(ib2);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.CoolingOffOver.selector, id2));
        s.registry.exitCoolingOff(id2);

        uint256 other = _activeLoan();
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(IP2PCompliance.CoolingOffOver.selector, other));
        s.registry.exitCoolingOff(other);
    }

    // ---------------------------------------------------------------- RBI-15 push collections

    function test_claimForPushesToLender() public {
        uint256 id = _regActive();
        ILoanRegistry.Dues memory d = s.registry.duesOf(id);
        vm.prank(ib);
        s.registry.repay(id, d.totalDue);
        uint256 owed = s.registry.claimable(id, il1);
        uint256 before = s.usdc.balanceOf(il1);
        s.registry.claimFor(id, il1); // a keeper, not the lender
        assertEq(s.usdc.balanceOf(il1) - before, owed);
        assertEq(s.registry.claimable(id, il1), 0);
    }

    // ---------------------------------------------------------------- RBI-16 portfolio stats

    function test_statsTrackRegulatedBook() public {
        uint256 id = _regActive();
        IP2PCompliance.Stats memory st = s.compliance.stats();
        assertEq(st.funded, 1);
        assertEq(st.outstandingPrincipal, P);
        ILoanRegistry.Dues memory d = s.registry.duesOf(id);
        vm.prank(ib);
        s.registry.repay(id, d.totalDue);
        st = s.compliance.stats();
        assertEq(st.repaid, 1);
        assertEq(st.outstandingPrincipal, 0);
        _activeLoan(); // other jurisdictions do not enter the regulated book
        assertEq(s.compliance.stats().funded, 1);
    }

    // ---------------------------------------------------------------- RBI-17 governance and hooks

    function test_hooksOnlyFromRegistryAndAuction() public {
        vm.expectRevert(IP2PCompliance.OnlyRegistry.selector);
        s.compliance.onPropose(1, ib, IN, P, TERM);
        vm.expectRevert(IP2PCompliance.OnlyRegistry.selector);
        s.compliance.onFunded(1, ib, P, uint64(block.timestamp));
        vm.expectRevert(IP2PCompliance.OnlyRegistry.selector);
        s.compliance.onClosed(1, LoanState.Repaid);
        vm.expectRevert(IP2PCompliance.OnlyAuction.selector);
        s.compliance.onBid(1, il1, ib, 1, uint64(block.timestamp), false);
    }

    function test_rulesBounds() public {
        IP2PCompliance.Rules memory r = _rules();
        r.maxLenderPerBorrower = r.maxLenderTotal + 1;
        vm.expectRevert();
        s.compliance.setRules(r);
        r = _rules();
        r.platformFeeBps = 100; // a fee needs a recipient
        vm.expectRevert(ProtocolAccess.ZeroAddress.selector);
        s.compliance.setRules(r);
        r = _rules();
        r.escrowWindow = 2 days;
        vm.expectRevert(abi.encodeWithSelector(ProtocolAccess.OutOfBounds.selector, 2 days, 1 hours, 1 days));
        s.compliance.setRules(r);
        r = _rules();
        r.lenderTermsHash = 0;
        vm.expectRevert(ProtocolAccess.ZeroAddress.selector);
        s.compliance.setRules(r);
    }

    // ---------------------------------------------------------------- fuzz

    /// Random bids by three lenders across three borrowers' loans never push recorded exposure past a cap, and
    /// recorded exposure always covers the money actually at risk.
    function testFuzz_capsHold(uint256 seed) public {
        _smallCaps();
        uint256[3] memory ids = [_regOpen(ib, P), _regOpen(ib2, P), _regOpen(ib3, P)];
        address[3] memory ls = [il1, il2, il3];
        _toWindow(ids[0]);
        for (uint256 i; i < 12; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            address l = ls[seed % 3];
            uint256 id = ids[(seed >> 8) % 3];
            uint256 amount = bound(seed >> 16, 10e6, 700e6);
            vm.prank(l);
            try s.auction.placeBid(id, amount, uint16(800 + 25 * ((seed >> 40) % 8))) {} catch {}
        }
        IP2PCompliance.Rules memory r = _rules();
        address[3] memory bs = [ib, ib2, ib3];
        for (uint256 i; i < 3; i++) {
            bytes32 lp = _person(ls[i]);
            assertLe(s.compliance.lenderExposure(lp), r.maxLenderTotal);
            uint256 live;
            for (uint256 k; k < 3; k++) {
                uint256 pair = s.compliance.pairExposure(lp, _person(bs[k]));
                assertLe(pair, r.maxLenderPerBorrower);
                live += s.compliance.exposureOf(ids[k], ls[i]).amount;
            }
            assertEq(live, s.compliance.lenderExposure(lp));
        }
    }
}
