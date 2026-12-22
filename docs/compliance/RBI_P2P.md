# India: RBI rules for peer-to-peer lending, and how OBP follows them

Status: Phase 1 (testnet). This is an engineering mapping, not legal advice. A lawyer qualified in Indian financial regulation must review it before anyone in India uses OBP with real money.

## Why this exists

The founder asked to follow the rules that RBI-registered P2P platforms such as **LenDenClub** (Innofin Solutions Pvt Ltd) operate under, and make OBP compliant with them. ("LenDen kart" was read as LenDenClub. Lendingkart is a different company: an NBFC that lends from its own balance sheet, not a P2P platform.)

In India, peer-to-peer lending is legal only through a company registered with the Reserve Bank of India (RBI) as an **NBFC-P2P**. LenDenClub, Faircent, Lendbox and LiquiLoans are examples. The rules come from:

- **Master Direction – Non-Banking Financial Company – Peer to Peer Lending Platform (Reserve Bank) Directions, 2017** (DNBR.PD.090/03.10.124/2017-18, 4 Oct 2017, since updated);
- the **2019 update**, which raised a lender's aggregate cap from ₹10 lakh to ₹50 lakh for lenders with a certified net worth of at least ₹50 lakh;
- the **16 August 2024 amendments**, which RBI made after platforms broke the fund-transfer rules and marketed P2P as an investment with assured returns. (In May 2024 RBI had also barred default-loss guarantees.)
- the **Digital Lending Directions**, which apply to digital loans by regulated entities: key fact statement, all-in APR, cooling-off period, data consent.

## The requirements, in plain words

### 1. Who can run a P2P platform
- An Indian company with an RBI certificate of registration as an NBFC-P2P.
- Net owned fund of at least ₹2 crore. Leverage (outside liabilities ÷ owned funds) no more than 2.
- Fit-and-proper directors. RBI approval for any change of control (26% or more of shares).
- A viable business plan and a robust, secure IT system.

### 2. What the platform may and may not do
The platform is **only a marketplace** that matches lenders and borrowers. It must not:
- take deposits, or lend its own money;
- give or arrange any **credit enhancement or guarantee**, including insurance that acts as one (added in 2024);
- allow **secured** loans: "only clean loans will be permitted";
- hold lenders' or borrowers' money on its own balance sheet;
- allow **international flows of funds**;
- cross-sell anything except loan-specific insurance;
- do anything else outside these activities.

It must:
- do due diligence (KYC);
- assess each borrower's credit and risk profile, and show it to prospective lenders;
- get explicit consent before accessing anyone's credit information;
- document loan agreements, help with disbursement and repayment, and provide recovery services;
- store and process all data on hardware located in India.

### 3. Limits (all across every P2P platform, not just one)
| Limit | Amount |
|---|---|
| One lender, to all borrowers | ₹10 lakh at any time (₹50 lakh with a chartered accountant's certificate of net worth ≥ ₹50 lakh) |
| One lender, to the same borrower | ₹50,000 |
| One borrower, from all lenders | ₹10 lakh at any time |
| Loan tenure | at most 36 months |

The platform must get a certificate from each lender and borrower that they keep to these limits.

### 4. How lending works
- Board-approved policies on participant eligibility, pricing, and matching lenders with borrowers "in an equitable and non-discriminatory manner".
- **No loan is disbursed until each lender has approved each borrower** and everyone has signed the loan contract. Matching within a closed user group is banned (2024).
- **2024 additions:**
  - Never promote P2P as an investment product: no tenure-linked assured or minimum returns, and no liquidity options (no "withdraw any time").
  - **The lender bears any loss** of principal or interest. The platform cannot absorb it.
  - Fees are disclosed and fixed "ab initio", at the time of lending, and not linked to repayment.

### 5. Money flows (escrow)
- All money moves through at least two **escrow accounts run by a bank-promoted trustee**: one for lenders' funds waiting to be disbursed, one for borrowers' repayments.
- Lender-escrow money must not pay repayments, and borrower-escrow money must not fund disbursements (2024).
- Money must not stay in either escrow beyond **T+1**: one day after the day it arrives (2024).
- Only bank-account transfers are allowed. No cash.

### 6. Disclosure and fair treatment
- **Shown to lenders:**
  - the borrower's identity, the amount needed and the rate sought;
  - the platform's credit score for the borrower;
  - all loan terms, including the likely return, fees and taxes.
- **Shown to borrowers:** the lenders' amounts and rates, but not their identity.
- **Published on the website:**
  - the credit-scoring method;
  - how data is used and protected;
  - the grievance process;
  - the business model;
  - **monthly portfolio performance, including the share of non-performing assets by age**. An NPA is a loan 90 or more days overdue.
- Rates are shown as an **annualised percentage rate (APR)**.
- **Lenders must explicitly affirm:**
  - they understand the risk;
  - there is no guarantee of return;
  - they could lose their entire principal.
- The platform shows RBI's caveat that RBI takes no responsibility for the platform's statements and gives no assurance of repayment.
- **Fair Practices Code:**
  - no harassment in recovery;
  - no sharing of participant data without consent;
  - complaints resolved within one month, with escalation to RBI.

### 7. Reporting and systems
- Membership of every credit information company (CIC), with **monthly** credit data.
- **Quarterly returns to RBI:** loans disbursed, closed and outstanding; escrow balances; complaints.
- An information-systems audit by CISA-certified auditors at least every two years.
- A business-continuity plan so loans are serviced to maturity even if the platform closes.

## How OBP implements this

`contracts/src/P2PCompliance.sol` is a governable **jurisdiction profile**. A loan is **regulated** when its borrower's verified identity country equals `rules.country`, which the launch deployment sets to 356 (India). Nothing changes for borrowers in Egypt, Bangladesh, Argentina or anywhere else: they keep collateral, vouchers, insurance and the reserve.

For a regulated loan, OBP acts as the matching intermediary. The table shows which rules the contracts enforce.

| RBI rule | What the contracts do | Where |
|---|---|---|
| Clean loans only | Required collateral and voucher cover are zero, whatever the AI score suggests. `postCollateral` reverts. The voucher cover cap is zero, so nobody can stake. | `LoanRegistry.open`, `postCollateral` |
| No credit enhancement or guarantee; lender bears the loss | No insurance basket cover or premium. `markDefault` skips the loss waterfall entirely, so lenders take the whole loss. The reserve gets no fee from these loans, and they are left out of `totalOutstandingPrincipal`, so the reserve is not sized against them. | `_quoteDues`, `markDefault`, `_drawdown` |
| No international flows of funds | Lenders must be verified residents of the same country. A payout via `drawdownTo` may go only to the borrower or a verified resident. Third-party repayments must come from residents. Residents cannot lend into non-Indian loans either. | `P2PCompliance.onBid`, `onDrawdown`, `LoanRegistry.repay` |
| Each lender approves each borrower; no liquidity options | Only direct bids by the lender count. Pooled bids (the ERC-4626 `LenderVault`, or any `EXEMPT_LENDER_ROLE` holder) are rejected. A vault offers redeem-any-time liquidity and pooled returns, both of which are banned. | `P2PCompliance.onBid` |
| ₹50,000 per lender per borrower | Exposure is tracked per (lender person, borrower person) across all of a borrower's loans. A bid counts at its full amount until `sync` lowers it to the filled position, or to zero once the loan ends. Recorded exposure is therefore never below the real exposure. | `onBid`, `sync` |
| ₹10 lakh per lender (₹50 lakh with net-worth certificate) | Per-person aggregate cap. A `COMPLIANCE_ROLE` holder (the licensed entity) records certificate expiry dates. | `lenderCap`, `setNetWorthCertified` |
| ₹10 lakh per borrower | Checked at proposal and again at funding. The exposure is exact: principal of funded, unfinished loans. | `onPropose`, `onFunded`, `onClosed` |
| Tenure ≤ 36 months | `maxTerm` = 1,095 days. | `onPropose` |
| Lender and borrower certificates and risk affirmation | Before acting, each participant signs the current declaration version. Lenders: no guarantee, can lose everything, within cross-platform limits. Borrowers: within the cross-platform limit, consent to share credit data. A declaration expires after 180 days or when the text version changes. Texts are i18n keys `compliance.declaration.*`. | `declare`, `hasValidDeclaration` |
| Escrow T+1 | Lender money enters only in the last 12 hours of the auction (`escrowWindow`). It must be drawn down within 12 hours after the auction ends; otherwise the loan cancels and bids become refundable. Settling late also cancels (`ESCROW_WINDOW`). Repayments can be pushed to lenders by any keeper (`claimFor`) instead of waiting for each lender to pull. | `onBid`, `onFunded`, `claimFor` |
| Fees fixed upfront, not linked to repayment | `platformFeeBps` is fixed per loan at funding (`feeOf`) and taken at drawdown, paid to the platform entity's account. Later rule changes never touch it. No premiums are taken from repayments. | `onFunded`, `onDrawdown` |
| Credit assessment disclosed to lenders | Unchanged: every loan needs a signed AI score consensus. The risk band and the hash of the published rationale are on-chain. The score stays advisory, and the lender decides. | `ScoreOracle` |
| APR and key fact statement | `keyFacts(loanId)` returns principal, fixed fee, amount received, total repayable, installment, term and all-in annual cost. i18n keys `kfs.*`. | `P2PCompliance.keyFacts` |
| Cooling-off (Digital Lending Directions) | Within 3 days of drawdown, before any repayment, the borrower can close the loan by paying principal plus interest for the days used (at least one), with no penalty. The disclosed fee is not refunded. | `LoanRegistry.exitCoolingOff` |
| Portfolio disclosure | On-chain counts of loans funded, repaid, defaulted and expired, plus outstanding and defaulted principal. Monthly NPA ageing comes from events. | `P2PCompliance.stats` |
| Grievance, caveat, language | The RBI caveat and all new messages are in the i18n catalogs (en, ar, bn, es). | `i18n/*.json` |

Launch values (`DeployLib.rbiRules()`, all governable by the timelock):

| Rule | Value |
|---|---|
| country | 356 (India) |
| maxTerm | 1,095 days (36 months) |
| maxLenderPerBorrower | 50,000 units |
| maxLenderTotal | 10,00,000 units |
| maxLenderTotalCertified | 50,00,000 units |
| maxBorrowerTotal | 10,00,000 units |
| escrowWindow | 12 hours |
| coolingOff | 3 days |
| declarationTtl | 180 days |
| platformFeeBps | 0 (no licensed entity yet) |

**Amounts are in the loan asset's units and assume an INR-denominated asset.** On the testnet's USD mock they read as dollars, so governance must convert them for any other asset.

### What a regulated loan looks like
1. The borrower, verified as resident in India, signs the borrower declaration and proposes. Tenure and borrower cap are checked.
2. AI scorers post risk scores. The borrower opens the loan: no collateral and no vouchers are needed.
3. For most of the auction, lenders can read the listing (amount, rate cap, risk band, score rationale). Bidding opens in the last 12 hours. Each lender is a verified resident who has signed the lender declaration and bids directly, within their caps.
4. Settlement fixes the rate and the platform fee and records the borrower's exposure. The borrower sees the key fact statement, signs the agreement and draws down within 12 hours, or the loan cancels.
5. The borrower can exit within the 3-day cooling-off period. Otherwise they repay in installments, and a keeper pushes each repayment to the lenders.
6. If the borrower defaults, the lenders bear the loss. No pool, voucher or reserve pays.

## What code cannot fix (blockers before any real money in India)

These need the founder and an Indian lawyer. Several are fundamental.

1. **Stablecoins and smart-contract custody are not the escrow RBI requires.** RBI requires INR escrow accounts run by a bank-promoted trustee, with every transfer to and from bank accounts. Holding lender or borrower funds in a smart contract, in a dollar stablecoin, does not meet this. RBI has also been consistently hostile to private crypto. Realistic options:
   - partner with a registered NBFC-P2P that runs the bank escrow, with OBP's contracts as the matching and record layer;
   - wait for a permitted tokenised rupee (e₹ or tokenised bank deposits) and an RBI view on it;
   - leave India out until then.
2. **Registration.**
   - An Indian company, the NBFC-P2P certificate, ₹2 crore net owned fund, leverage ≤ 2, fit-and-proper directors.
   - Board policies on eligibility, pricing, matching, fair practices, grievances (one-month resolution) and business continuity.
   - An IS audit every two years.
3. **Data localisation.** All participant data must be stored and processed on hardware in India. A public blockchain replicates every record (amounts, country codes, pseudonymous person ids, timestamps) to nodes worldwide. Whether pseudonymous on-chain data counts as "data relating to participants" is a legal question, and it may rule out a public L2 for India.
4. **Cross-platform limits.** The contracts can only see OBP. RBI allows platforms to rely on participant certificates, which OBP collects as declarations. The licensed entity should also check CIC data off-chain before approving participants.
5. **Reporting.** CIC membership and monthly data, quarterly RBI returns and monthly NPA disclosure. Events and `stats()` provide the data; filing is off-chain work for the entity.
6. **Indian residents in the global pools.** Residents are blocked from lending to foreign borrowers. They are **not yet** blocked from:
   - vouching on foreign loans;
   - depositing in insurance baskets;
   - depositing in the lender vault.

   All of these would be outward flows (FEMA / Liberalised Remittance Scheme), and they look like investment products outside P2P. Founder decision: block residents of the regulated country from those modules too (a small `IdentityGate`-level change).
7. **Default timing versus NPA.** OBP lets anyone declare default 30 days after a missed installment. RBI's NPA is 90 days overdue. NPA reporting should use 90+ days past due, computed from `amountDueBy`. Also, exposure is released at default (treated as a write-off). Confirm that RBI's "exposure at any point of time" allows this.
8. **APR formula.** `keyFacts.aprBps` is a simple-interest annual cost on the cash received. The key fact statement APR should follow RBI's prescribed method (an IRR over the actual installment schedule), computed in the app from the same numbers.
9. **Identity disclosure.** Lenders must see the borrower's identity, while borrowers must not see lenders'. This has to happen in the licensed entity's app (KYC data), never on-chain.
10. **Indian languages.** The launch languages include Bengali but not Hindi, Marathi, Tamil, Telugu, Gujarati, Kannada and others. Translation contributions are needed before an Indian launch.
11. **Recovery.** The platform must provide recovery services under a no-harassment code. OBP has no recovery path yet (see `progress.md`).

## Tests

`contracts/test/unit/P2PCompliance.t.sol` (RBI-01 to RBI-18 and a fuzz test) and `contracts/test/invariant/P2PComplianceInvariant.t.sol` (RBI-INV-01 to 04):

- caps are never exceeded;
- recorded lender exposure always covers the money really at risk;
- borrower exposure is exact;
- regulated loans never carry collateral, voucher stakes, insurance or reserve money.
