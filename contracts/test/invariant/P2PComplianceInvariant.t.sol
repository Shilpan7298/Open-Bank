// SPDX-License-Identifier: AGPL-3.0-or-later
pragma solidity ^0.8.24;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SystemFixture} from "../utils/SystemFixture.sol";
import {ScoreSigner} from "../utils/ScoreSigner.sol";
import {DeployLib} from "../../script/DeployLib.sol";
import {ILoanRegistry} from "../../src/interfaces/ILoanRegistry.sol";
import {IP2PCompliance} from "../../src/interfaces/IP2PCompliance.sol";
import {IScoreOracle} from "../../src/interfaces/IScoreOracle.sol";
import {LoanState, Tier} from "../../src/libraries/Types.sol";

/// @notice Random lifecycle of regulated (India) loans only: proposals, bids from resident lenders, settlement,
/// drawdown, repayment, default, cooling-off exits, expiry and exposure syncs.
contract RbiHandler is ScoreSigner {
    DeployLib.System internal s;
    uint256 internal scorerPk;
    address[3] public borrowers;
    address[3] public lenders;

    uint256[] public loans;
    mapping(uint256 loanId => mapping(address lender => uint256)) public ghostBid; // live bid amounts while Open

    constructor(DeployLib.System memory sys, uint256 pk, address[3] memory b, address[3] memory l) {
        s = sys;
        scorerPk = pk;
        borrowers = b;
        lenders = l;
    }

    function loanCount() external view returns (uint256) {
        return loans.length;
    }

    function _pick(LoanState state, uint256 idx) internal view returns (uint256 id, bool ok) {
        uint256 n = loans.length;
        for (uint256 k; k < n; k++) {
            id = loans[(idx + k) % n];
            if (s.registry.loanOf(id).state == state) return (id, true);
        }
        return (0, false);
    }

    function newLoan(uint256 who, uint256 principal) external {
        address b = borrowers[who % 3];
        principal = bound(principal, 100e6, 700e6);
        if (s.credit.availableCredit(b, Tier.A) < principal) return;
        vm.prank(b);
        try s.registry.propose(principal, 90 days, 3, 1_500, 1, 0) returns (uint256 id) {
            IScoreOracle.Score memory sc = _score(id, b, 2);
            vm.prank(vm.addr(scorerPk));
            bytes32 uid = s.eas.attest(DeployLib.SCORE_SCHEMA, b, 0, abi.encode(sc));
            s.scoreOracle.submitScore(uid, _sign(s.scoreOracle, scorerPk, sc));
            vm.prank(b);
            s.registry.open(id);
            loans.push(id);
        } catch {}
    }

    function bid(uint256 lenderIdx, uint256 loanIdx, uint256 amount, uint256 tick) external {
        (uint256 id, bool ok) = _pick(LoanState.Open, loanIdx);
        if (!ok) return;
        uint64 end = s.registry.loanOf(id).auctionEnd;
        if (block.timestamp >= end) return;
        uint64 opens = end - s.compliance.rules().escrowWindow;
        if (block.timestamp < opens) vm.warp(opens);
        address l = lenders[lenderIdx % 3];
        amount = bound(amount, 10e6, 800e6);
        vm.prank(l);
        try s.auction.placeBid(id, amount, uint16(500 + 25 * (tick % 20))) {
            ghostBid[id][l] += amount;
        } catch {}
    }

    /// Resident lenders top an open loan up to its principal, each within its remaining cap room.
    function fill(uint256 loanIdx, uint256 tick) external {
        (uint256 id, bool ok) = _pick(LoanState.Open, loanIdx);
        if (!ok) return;
        uint64 end = s.registry.loanOf(id).auctionEnd;
        if (block.timestamp >= end) return;
        uint64 opens = end - s.compliance.rules().escrowWindow;
        if (block.timestamp < opens) vm.warp(opens);
        for (uint256 i; i < 3; i++) {
            _fillFrom(id, lenders[(tick + i) % 3], uint16(500 + 25 * ((tick + i) % 20)));
        }
    }

    function _fillFrom(uint256 id, address l, uint16 rate) internal {
        uint256 principal = s.registry.loanOf(id).principal;
        uint256 total = s.auction.auctionOf(id).totalBid;
        if (total >= principal) return;
        bytes32 lp = s.gate.personOf(l);
        uint256 room = Math.min(
            s.compliance.rules().maxLenderPerBorrower - s.compliance.pairExposure(lp, s.compliance.borrowerOf(id)),
            s.compliance.lenderCap(lp) - s.compliance.lenderExposure(lp)
        );
        uint256 amount = Math.min(room, principal - total);
        if (amount < s.auction.auctionOf(id).minBid) return;
        vm.prank(l);
        s.auction.placeBid(id, amount, rate);
        ghostBid[id][l] += amount;
    }

    function settle(uint256 loanIdx) external {
        (uint256 id, bool ok) = _pick(LoanState.Open, loanIdx);
        if (!ok) return;
        uint64 end = s.registry.loanOf(id).auctionEnd;
        if (block.timestamp < end) vm.warp(end);
        s.registry.settle(id);
    }

    function drawdown(uint256 loanIdx) external {
        (uint256 id, bool ok) = _pick(LoanState.Funded, loanIdx);
        if (!ok) return;
        ILoanRegistry.Loan memory l = s.registry.loanOf(id);
        if (block.timestamp <= l.drawdownDeadline) {
            vm.prank(l.borrower);
            s.registry.drawdown(id, keccak256("agreement"));
        } else {
            s.registry.cancelExpired(id);
        }
    }

    function repay(uint256 loanIdx, uint256 amount, bool full) external {
        (uint256 id, bool ok) = _pick(LoanState.Active, loanIdx);
        if (!ok) return;
        ILoanRegistry.Dues memory d = s.registry.duesOf(id);
        amount = full ? d.totalDue - d.repaid : bound(amount, 1, d.totalDue - d.repaid);
        vm.prank(s.registry.loanOf(id).borrower);
        s.registry.repay(id, amount);
    }

    function exitCoolingOff(uint256 loanIdx) external {
        (uint256 id, bool ok) = _pick(LoanState.Active, loanIdx);
        if (!ok) return;
        vm.prank(s.registry.loanOf(id).borrower);
        try s.registry.exitCoolingOff(id) {} catch {}
    }

    function markDefault(uint256 loanIdx) external {
        (uint256 id, bool ok) = _pick(LoanState.Active, loanIdx);
        if (!ok) return;
        if (!s.registry.isDefaultable(id)) vm.warp(s.registry.loanOf(id).start + 90 days + 31 days);
        s.registry.markDefault(id);
    }

    function sync(uint256 loanIdx, uint256 lenderIdx) external {
        if (loans.length == 0) return;
        s.compliance.sync(loans[loanIdx % loans.length], lenders[lenderIdx % 3]);
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1 minutes, 1 days));
    }
}

contract P2PComplianceInvariantTest is SystemFixture {
    RbiHandler internal handler;
    address[3] internal ibs = [makeAddr("ib1"), makeAddr("ib2"), makeAddr("ib3")];
    address[3] internal ils = [makeAddr("il1"), makeAddr("il2"), makeAddr("il3")];
    uint256 internal reserveBalance;
    uint256 internal basketBalance;

    function setUp() public override {
        super.setUp();
        s.gate.setCountryTier(DeployLib.INDIA, Tier.A);
        for (uint256 i; i < 3; i++) {
            _actor(ibs[i], false);
            _actor(ils[i], true);
        }
        IP2PCompliance.Rules memory r = s.compliance.rules();
        r.maxLenderPerBorrower = 700e6;
        r.maxLenderTotal = 1_500e6;
        r.maxLenderTotalCertified = 1_500e6;
        r.maxBorrowerTotal = 1_500e6;
        s.compliance.setRules(r);
        reserveBalance = s.usdc.balanceOf(address(s.reserve));
        basketBalance = s.usdc.balanceOf(address(s.basket));
        handler = new RbiHandler(s, scorerPk, ibs, ils);
        targetContract(address(handler));
    }

    function _actor(address who, bool asLender) internal {
        s.usdc.mint(who, 100_000_000e6);
        vm.startPrank(who);
        s.usdc.approve(address(s.auction), type(uint256).max);
        s.usdc.approve(address(s.registry), type(uint256).max);
        vm.stopPrank();
        _onboard(who, DeployLib.INDIA);
        vm.prank(who);
        s.compliance.declare(asLender, asLender ? DeployLib.RBI_LENDER_TERMS : DeployLib.RBI_BORROWER_TERMS);
    }

    /// RBI-INV-01: no lender is ever past the aggregate or the per-borrower cap.
    function invariant_lenderCaps() public view {
        IP2PCompliance.Rules memory r = s.compliance.rules();
        for (uint256 i; i < 3; i++) {
            bytes32 lp = s.gate.personOf(ils[i]);
            assertLe(s.compliance.lenderExposure(lp), s.compliance.lenderCap(lp));
            for (uint256 k; k < 3; k++) {
                assertLe(s.compliance.pairExposure(lp, s.gate.personOf(ibs[k])), r.maxLenderPerBorrower);
            }
        }
    }

    /// RBI-INV-02: recorded exposure adds up and never understates the money actually at risk.
    function invariant_exposureCoversMoneyAtRisk() public view {
        uint256 n = handler.loanCount();
        for (uint256 i; i < 3; i++) {
            address l = ils[i];
            uint256 sum;
            for (uint256 k; k < n; k++) {
                uint256 id = handler.loans(k);
                uint256 recorded = s.compliance.exposureOf(id, l).amount;
                sum += recorded;
                LoanState st = s.registry.loanOf(id).state;
                uint256 atRisk;
                if (st == LoanState.Open) atRisk = handler.ghostBid(id, l);
                else if (st == LoanState.Funded || st == LoanState.Active) atRisk = s.auction.positionOf(id, l);
                assertGe(recorded, atRisk, "understated exposure");
            }
            assertEq(sum, s.compliance.lenderExposure(s.gate.personOf(l)), "lender total");
        }
    }

    /// RBI-INV-03: borrower exposure is exactly the principal of its funded, unfinished loans, within the cap.
    function invariant_borrowerExposureExact() public view {
        uint256 n = handler.loanCount();
        for (uint256 i; i < 3; i++) {
            uint256 live;
            for (uint256 k; k < n; k++) {
                ILoanRegistry.Loan memory l = s.registry.loanOf(handler.loans(k));
                if (l.borrower == ibs[i] && (l.state == LoanState.Funded || l.state == LoanState.Active)) {
                    live += l.principal;
                }
            }
            uint256 recorded = s.compliance.borrowerExposure(s.gate.personOf(ibs[i]));
            assertEq(recorded, live);
            assertLe(recorded, s.compliance.rules().maxBorrowerTotal);
        }
    }

    /// RBI-INV-04: regulated loans are clean and unenhanced: no collateral, voucher stake, insurance, reserve
    /// payout or reserve fee, ever.
    function invariant_noCreditEnhancement() public view {
        uint256 n = handler.loanCount();
        for (uint256 k; k < n; k++) {
            uint256 id = handler.loans(k);
            assertTrue(s.registry.loanOf(id).regulated);
            assertEq(s.escrow.collateralOf(id), 0);
            assertEq(s.vouching.coverOf(id).coverPrincipal, 0);
            assertEq(s.registry.duesOf(id).insuredExposure, 0);
        }
        assertEq(s.usdc.balanceOf(address(s.reserve)), reserveBalance, "reserve moved");
        assertEq(s.usdc.balanceOf(address(s.basket)), basketBalance, "basket moved");
        assertEq(s.registry.totalOutstandingPrincipal(), 0, "regulated loans outside the reserve base");
    }
}
