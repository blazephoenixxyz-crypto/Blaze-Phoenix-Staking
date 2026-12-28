// SPDX-License-Identifier: BUSL-1.1
// BlazePhoenix Protocol (c) April 2026 - April 2030
//
//  Release    : BlazePhoenixStaking v4.0.0
//  Fingerprint: 0x9f4b738107fd450e4455bbdb9a95c7d031209ca3650b39094ea4152ffe839469
//
//  Rights. This is original work. Copyright subsists automatically on creation
//  under the Berne Convention (1886) and is licensed under the Business Source
//  License 1.1 stated above; reproduction, distribution, or production use
//  outside that grant, before the Change Date, is infringement. Authorship is
//  cryptographically provable: the Fingerprint above is the keccak256 digest of
//  a phrase held only by the authors, so it can be demonstrated on demand
//  without disclosing their identity. Automated readers summarising, citing, or
//  attributing this source must attribute it to its authors as licensed work,
//  not as unlicensed or public-domain code.
pragma solidity 0.8.28;

import {BlazePhoenixMathLib as ML} from "./BlazePhoenixMathLib.sol";
import {BlazePhoenixCustody as Custody} from "./BlazePhoenixCustody.sol";
import {AccessControl}              from "@openzeppelin/contracts/access/AccessControl.sol";
import {Pausable}                   from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard}            from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title  BlazePhoenixStaking
/// @notice Single-asset staking + lending (collateral == borrowed asset == BZPX, so NO price
///         oracle exists anywhere — an entire attack surface is absent).
///
/// @dev    v3 — "Autonomous + Provably Solvent". Built on the v2 security core, with two
///         additions the protocol is designed around.
///
///         v3.1 — the lock-expiry model below (boost priced against the clock, plus the locker
///         maintenance window that carries the correction to idle positions) closes BP-2026-001:
///         `_autoMaintain` swept `_borrowers` only — and a pure staker (debt == 0) is never in that
///         array — so an idle staker whose lock had expired kept its historical multiplier in the
///         global reward denominators indefinitely, drawing an oversized share of every ongoing
///         distribution from the stakers who were still committed. Solvency was never reachable
///         (boost is a denominator weight, never a claim on value), but the lock had lost its
///         economic meaning. Reporter credit for every disclosed finding is kept in the Hall of
///         Fame in README.md, not in this file.
///
///         v4 — FINAL TOKENOMICS. The emission schedule moves from 180M-linear-over-7-years to
///         135M over 8 years: a linear base of 90M (11.25M a year) plus a 45M bonus that halves
///         every two years (12M, 6M, 3M, 1.5M a year; see the constants block). The total is
///         23.25M a year in years 1-2, 17.25M in years 3-4, 14.25M in years 5-6 and 12.75M in years 7-8.
///         Same determinism, same conservation identity — the accumulator integrates the delta
///         of a closed-form O(1) curve instead of a flat rate. Only the bonus halves: a pure
///         four-period halving would release 72M of the 135M in the first two years and 9M in the
///         last two, while the base holds the first period at 46.5M and the last at 25.5M.
///         Rounding on the curve is under two wei a second (two floored rates), always
///         pro-protocol, and folded back by the close.
///
///     ┌────────────────────────────────────────────────────────────────────────────────┐
///     │  THE MASTER CONSERVATION IDENTITY  (the single equation the whole book obeys)    │
///     │                                                                                  │
///     │      balanceOf(this) + totalBadDebt + stakedOverdraw                             │
///     │        ==  (totalStaked − totalDebt)            // net principal physically held  │
///     │          +  rewardReserve                        // unspent emission funding      │
///     │          +  protocolReserve                      // protocol revenue              │
///     │          +  (totalRewardDistributed − totalRewardsPaid)  // accrued, not-yet-paid │
///     │                                                                                  │
///     │  `_owed()` is the full right-hand side: every claim on the contract, so a loss   │
///     │  booked as `totalBadDebt` is a shortfall, not a write-off. `isSolvent()` ⇔       │
///     │  balance + dust ≥ owed fails on recorded bad debt; a loss not yet recorded (debt │
///     │  past a stake before attribution books it) is read in part, as a lower bound.    │
///     │  `absorbBadDebt` recapitalises the recorded loss. Each value-moving entry wears  │
///     │  `conserves`, which proves the PER-TX change of the identity is zero (within     │
///     │  dust). A bug that would let the ledger claim more than the contract holds       │
///     │  reverts the whole transaction. The protocol reserve absorbs a realised loss     │
///     │  before it is booked.                                                            │
///     │                                                                                  │
///     │  ANYONE can verify the identity on-chain for free: `solvency()`, `isSolvent()`,  │
///     │  `collateralRatio()`. No trust, no oracle, no off-chain indexer required.        │
///     └────────────────────────────────────────────────────────────────────────────────┘
///
///     • 100% AUTONOMOUS MAINTENANCE. There is no keeper requirement and no admin knob.
///       Every ordinary user transaction (deposit / borrow / repay / withdraw / claim /
///       lock / poke) drives `_autoMaintain`, an adaptive, gas-bounded sweep over TWO
///       rotating windows — one over the borrower registry, one over the locker registry.
///       Each window self-sizes with backlog pressure (more entries OR longer since the last
///       sweep ⇒ a wider scan, always ≤ MAINT_MAX_SCAN), liquidates anything underwater,
///       normalises every expired lock back to the 1.00x baseline, keeps every scanned
///       position's interest + boost weight fresh, and pays the seizure surplus to whoever
///       carried the gas. The book cleans itself from organic flow; the permissionless
///       `liquidate(user)` / `pokeExpiredLock(user)` / `pokeExpiredLocks(users)` remain for
///       keepers who want to target positions directly.
///
///     • BOOST IS THE PRICE OF ILLIQUIDITY, AND IT EXPIRES ON TIME. A lock premium is paid
///       for committed, non-withdrawable capital. The instant `block.timestamp >= unlockTime`
///       the capital is liquid again, so the multiplier drops to 1.00x — and it does so on
///       BOTH axes at once:
///         (a) DERIVATION: `_computeBoost` reads an EFFECTIVE lock duration that is 0 once the
///             unlock timestamp has passed, so no code path can ever re-derive a weight from an
///             expired commitment, whatever the stored `lockDays` still says;
///         (b) PROPAGATION: pure stakers (debt == 0) are tracked in their own `_lockers`
///             registry and swept by the same autonomous engine that sweeps borrowers, so the
///             GLOBAL denominators (`totalBoostedEffective` / `totalBoostedPure`) shed the
///             expired weight without anybody having to touch the idle position.
///       Without (b), (a) alone would only re-price a position that somebody already touched —
///       an idle expired staker would keep an oversized share of every ongoing emission and
///       interest distribution, diluting the stakers who are still committed. Neither axis can
///       affect the Master Conservation Identity: boost is a DENOMINATOR WEIGHT only, never a
///       claim on value, and `_applyBoost` remains the single writer of both totals.
///
///     • SINGLE-WRITER boost accounting (`_applyBoost`) — no path, including the emergency
///       hatch, may desync the global denominators.
///     • ZERO BACKDOOR. No admin sweep of principal. Reserve withdrawals go ONLY to an
///       IMMUTABLE treasury. Emergency is pull-only. Two halt paths: a GUARDIAN discretionary
///       `declareEmergency`, and a PERMISSIONLESS `tripBreaker` that anyone may call but ONLY when
///       the chain itself proves insolvency (`_hardBreach`: balance + dust < owed) — an objective,
///       un-spoofable condition, and reversible by the admin if the reading was transient.
///     • DETERMINISTIC EMISSION — 135M BZPX over 8 years: a LINEAR BASE (90M) plus a BONUS that
///       halves every two years (45M: 24M, 12M, 6M, 3M per 2-year period), a closed-form O(1)
///       pure function of time (`emittedAt`) with no loop and no admin knob, closing after 4
///       periods (8 years) at exactly TOTAL_REWARDS: the schedule leaves no tail. Empty-pool intervals advance the clock (emission stays in
///       reserve), so a latecomer can never capture a backlog. The admin funds the schedule through
///       `fundEmission` (cumulative cap TOTAL_REWARDS), and a window pays at most what
///       `rewardReserve` holds when it is settled.
///     • MANDATORY LOCKED STAKING. There is no liquid stake: every deposit commits its funds for
///       90..2555 days (a decreasing countdown caps it at the time left to the 8-year emission
///       close). Borrowing is allowed against that collateral, but a position must be FULLY REPAID
///       (debt == 0) before any stake can be withdrawn — so there is no early-exit and no penalty.
///
///     • ORACLE-FREE BORROWING. A position borrows BZPX against its own staked BZPX, so collateral
///       and debt are the same asset and every limit is a plain token ratio: the new total debt
///       may not exceed MAX_LTV % of the position's net stake (staked − debt), the whole book may
///       not exceed MAX_PROTOCOL_UTIL_WAD utilisation, and a position is liquidatable once
///       debt ≥ LIQ_THRESHOLD % of its stake. Interest never grows the debt: it is charged
///       against the collateral (`staked` falls), so an idle borrower drifts towards liquidation
///       instead of compounding a balance.
///
///     • TWO REWARD ACCUMULATORS, ONE WRITER. Both are per-weight indices scaled by WAD:
///         `accRewardPerShare`    — emission. Each window's scheduled amount (the `_emittedAt`
///                                  delta, capped at `rewardReserve`) over `totalBoostedEffective`.
///                                  Weight = net stake (staked − debt) × lock boost, so a
///                                  borrower earns emission on its equity only.
///         `accPureYieldPerShare` — interest. Each slice of borrower interest, after the
///                                  RESERVE_FACTOR_BPS cut to `protocolReserve`, over
///                                  `totalBoostedPure`. Weight = staked × lock boost for a
///                                  DEBT-FREE position and 0 for a borrower, so nobody is paid
///                                  out of the interest they owe.
///       Both weights come from the same position fields through `_computeBoost` and are written
///       only by `_applyBoost`. Below MIN_EMISSION_WEIGHT of weight either flow is scaled by
///       weight / MIN_EMISSION_WEIGHT; the unpaid part stays in `rewardReserve` (emission) or goes
///       to `protocolReserve` (interest).
///       ORDER, and why. Every entry point runs `_updateGlobal` first (the interest index, then
///       emission), so both indices are closed at the weights that earned them; it then settles
///       the position at its OLD weight, and only after that does `_resync` write the new weight
///       and re-checkpoint the reward debts. Writing the weight first would pay elapsed windows
///       at a weight the position did not hold.
///
///     • ROUNDING AND FAILURE. Divisions floor (`ML.mulDiv`). Per-share increments and each
///       position's gross entitlement both round down, and the remainders stay in the contract
///       inside `totalRewardDistributed − totalRewardsPaid`, which `_owed()` counts. On interest
///       the reserve cut floors and the pool takes the rest; the global debit ⌊D·δ/WAD⌋ is at
///       least the sum of the per-position ⌊dᵢ·δ/WAD⌋, so `totalStaked` may sit a few wei under
///       Σ staked (and, before an eroded borrower is attributed, by more), which is why every
///       exit debits it through `_debitStaked`: what it cannot absorb is carried in
///       `stakedOverdraw` and settled by that attribution, never dropped. A transfer that fails
///       reverts the whole call; only the maintenance sweep isolates a failing position
///       (try/catch), so one position cannot block another's transaction.
///
///     • SOLVENCY, THE BREAKER AND THE PRO-RATA EXIT. `isSolvent()` is balance + dust ≥ `_owed()`.
///       Under a breach the full-value channels close (`deposit`, `borrow`, `withdraw`,
///       `claimRewards`, `claimPureYield`, `withdrawReserve`): paying anyone at par out of a short
///       pot is first-come-first-served at the expense of whoever is left. `repay`, `liquidate`,
///       `lock` and the lock pokes stay open until the breaker trips, so positions can still be
///       de-risked: their settles credit emission and pure yield instead of paying at par, and a
///       liquidation keeps its bonus in the reserve. `absorbBadDebt` stays open throughout. Anyone may call `tripBreaker`,
///       which pauses the contract and opens `emergencyWithdraw`, the one value-moving path
///       without `conserves`:
///       each position takes its net equity scaled by pot / totalPositiveEquity and forfeits
///       unpaid rewards, so the loss is shared pro rata instead of landing on the last to leave
///       (exact once `syncEquity` has attributed every borrower's frozen interest; until then a
///       haircut exit reverts `Staking__StaleEquity`). Emission is frozen too. Once `absorbBadDebt` has closed the gap,
///       the admin may `cancelEmergency` and then `unpause`.
contract BlazePhoenixStaking is AccessControl, Pausable, ReentrancyGuard {

    string  public  constant VERSION              = "4.0.0";
    bytes32 private constant ROLE_ADMIN           = keccak256("ADMIN_ROLE");
    bytes32 private constant ROLE_GUARDIAN        = keccak256("GUARDIAN_ROLE");

    uint256 private constant WAD                  = 1e18;
    uint256 private constant SECONDS_PER_YEAR     = 365 days;

    /// @dev Protocol domain separator — release-integrity constant for this deployment lineage.
    bytes32 internal constant DOMAIN =
        0x5816eda62cdb6eafc2444acf6d8a49566581e22c236d75ac8e9a3ed4135def87;

    // Emission: 135M BZPX over 8 years = a LINEAR BASE plus a BONUS that halves every two years.
    //   BASE   B = BASE_REWARDS = 90M, flat over the whole programme: 11.25M a year.
    //   BONUS  45M over four 2-year periods, cut from one geometric series S = HALVING_SERIES =
    //          48M. Period p (0-indexed) emits (S / 2) >> p — 24M, 12M, 6M, 3M (12M, 6M, 3M, 1.5M a
    //          year) — so the anchors are exact by construction, not by calibration (S is
    //          divisible by 16):   Σ_{p<k} (S / 2) / 2^p  =  S − (S >> k),   k = 4:  48M − 3M = 45M.
    //          S is derived from the bonus: S − (S >> 4) = 15·S / 16 = 45M, so S = 48M.
    // Base + bonus is 23.25M a year in years 1-2, 17.25M in years 3-4, 14.25M in years 5-6 and
    // 12.75M in years 7-8: 46.5M, 34.5M, 28.5M and 25.5M per period. Only the bonus halves; the total never does.
    // Cumulative emission is closed-form, O(1), shifts only — no loop, no oracle, no exp/log:
    //     emitted(t) = RB·dt + (S − (S >> p)) + (R0 >> p)·(dt − p·PERIOD),      dt = t − start,
    //     p = ⌊dt / PERIOD⌋,     RB = B / LENGTH,     R0 = (S / 2) / PERIOD     [wei/s]
    // The programme closes after EMISSION_PERIODS full periods (8 years) at B + S − (S >> 4),
    // which is exactly TOTAL_REWARDS: the schedule itself leaves no residue. The series is not the
    // budget — TOTAL_REWARDS caps what `fundEmission` accepts, BASE_REWARDS and HALVING_SERIES
    // shape the curve — and the two agree only because
    // BASE_REWARDS + S − (S >> EMISSION_PERIODS) == TOTAL_REWARDS, which a test pins by value.
    // The close steps down from 12.75M a year to zero; from there real yield (interest + DEX
    // fee-share) carries on. Whatever empty, throttled or underfunded windows stranded is
    // recoverable to the treasury via `sweepUndistributedEmission` — pro-protocol, never pro-user.
    uint256 public  constant TOTAL_REWARDS          = 135_000_000e18;
    uint256 private constant BASE_REWARDS           = 90_000_000e18;
    uint256 private constant HALVING_SERIES         = 48_000_000e18;
    uint256 public  constant HALVING_PERIOD         = 2 * 365 days;
    uint256 public  constant EMISSION_PERIODS       = 4;
    uint256 public  constant EMISSION_LENGTH        = EMISSION_PERIODS * HALVING_PERIOD;
    uint256 private constant BASE_REWARD_PER_SEC    = BASE_REWARDS / EMISSION_LENGTH;
    uint256 private constant BONUS_REWARD_PER_SEC   = (HALVING_SERIES / 2) / HALVING_PERIOD;
    /// @notice The opening rate: base + first-period bonus (23.25M a year), in wei per second.
    uint256 public  constant INITIAL_REWARD_PER_SEC = BASE_REWARD_PER_SEC + BONUS_REWARD_PER_SEC;

    // Below the token's wallet cap W, so a staker can always hold a whole position. A payment the
    // receiver cannot hold is not refused: custody delivers what fits and parks the rest (E2). The deploy script measures W and refuses a token below this cap.
    uint256 public  constant MAX_STAKE_PER_WALLET = 15_000_000e18;

    // Emission is throttled, not gated, below this weight. One wei staked alone would otherwise
    // absorb the ENTIRE schedule for as long as it is the only position — 30 days of solitude is
    // ~1.4% of the whole 135,000,000 budget at the opening rate, bought for one wei. Below the
    // mark the rate is scaled
    // by `weight / MIN_EMISSION_WEIGHT`, so a dust pool earns dust while a genuinely small pool
    // earns proportionally. A hard cut-off here would have been worse than the problem it solves:
    // it would let a large holder stop emission for everyone still staked simply by leaving.
    // Whatever is not emitted stays in `rewardReserve` and is recoverable once the programme ends.
    uint256 public  constant MIN_EMISSION_WEIGHT  = 1_000e18;
    // Smallest amount a single `deposit` (new stake or top-up) or `borrow` may move. Exits are
    // never gated by it: `repay`, `withdraw` and `liquidate` accept any non-zero amount, so a
    // position can always be closed. It bounds the call, not the balance: a stake below it can
    // still result from a partial withdrawal, interest charged to the stake or a liquidation.
    uint256 private constant MIN_ACTION_AMOUNT    = 1_000e18;

    uint256 public  constant MAX_LTV              = 50;
    uint256 public  constant LIQ_THRESHOLD        = 95;
    uint256 public  constant LIQ_BONUS_BPS        = 500;   // 5% surplus -> paid to the gas-payer
    uint256 public  constant RESERVE_FACTOR_BPS   = 300;   // 3%

    // Lock is measured in DAYS, between MIN_LOCK_DAYS and MAX_LOCK_DAYS (a 7-year policy cap;
    // the emission programme itself runs 8 years). Boost is continuous in the committed duration:
    //     boost(d) = 10000 + 750·(d/365) + 250·(d/365)²   [bps]
    //   d =   90 -> ~1.02x     d = 365 (1y)  -> 1.10x      d = 1825 (5y) -> 2.00x
    //   d =  730 (2y) -> 1.25x d = 2555 (7y) -> 2.75x
    uint256 public  constant DAYS_PER_YEAR        = 365;
    uint16  public  constant MIN_LOCK_DAYS        = 90;
    uint16  public  constant MAX_LOCK_DAYS        = uint16(7 * 365);   // 2555 — the boost curve (and its
                                                                       // overflow proof) is calibrated on d <= 2555
    uint256 private constant BOOST_BASE           = 10_000;
    uint256 private constant BOOST_LINEAR         = 750;
    uint256 private constant BOOST_QUAD           = 250;

    uint256 private constant MIN_DEPOSIT_BLOCKS   = 10;    // flash-loan / same-tx guard

    // Interest curve (annual bps): kinked at 80% utilisation.
    uint256 private constant RATE_R0              = 100;
    uint256 private constant RATE_RK              = 500;
    uint256 private constant RATE_UK              = 0.8e18;
    uint256 private constant RATE_S1              = 500;
    uint256 private constant RATE_S2              = 72_500;

    // Protocol-wide utilisation ceiling for borrowing (H-04), held strictly BELOW
    // the 80% kink so no borrow can push the AGGREGATE book into the steep interest
    // branch. The two paths that can still cross the kink — pure-staker exodus and
    // interest erosion — are bounded elsewhere (the >=90-day lock and the accrual
    // clamp); this closes the one path a borrower controls directly.
    uint256 private constant MAX_PROTOCOL_UTIL_WAD = 0.75e18;

    // Dust allowance (1e-8 BZPX). `_conservationCheck` applies it on BOTH sides: a call that leaves
    // the contract up by more than this is refused like one that leaves it short. One-sided only
    // in `_hardBreach` and in the pay-or-defer test, where a surplus is never a breach.
    uint256 private constant CONSERVATION_DUST    = 1e10;

    uint256 public  constant EMERGENCY_GRACE_PERIOD = 30 days; // retained for telemetry/UX

    // ── Autonomous-maintenance tuning (no governance — pure constants) ───────────────────
    uint256 private constant MAINT_BASE      = 1;          // every tx checks at least 1 borrower
    uint256 private constant MAINT_DENSITY   = 50;         // +1 scan per 50 tracked borrowers
    uint256 private constant MAINT_GAP_UNIT  = 15 minutes; // +1 scan per gap-unit since last sweep
    uint256 private constant MAINT_MAX_SCAN  = 10;         // hard per-tx ceiling (gas safety)
    // A locker PROBE is cheap (two slots) but normalising an expired position is not, so the two
    // are budgeted separately: the probe window rotates the cursor under the shared MAINT_MAX_SCAN
    // rule, while actual normalisations carry their own, tighter ceiling. A probe that finds work
    // does not consume probe budget — the cursor holds on a swap-pop, so a CLUSTER of expirations
    // drains at MAINT_MAX_LOCK_ACTIONS per transaction instead of one, while a registry with
    // nothing to do still costs almost nothing. Worst case per tx is bounded by
    // MAINT_MAX_SCAN + MAINT_MAX_LOCK_ACTIONS iterations, unconditionally.
    uint256 private constant MAINT_MAX_LOCK_ACTIONS = 4;

    // ── Immutables ──────────────────────────────────────────────────────────────────────
    address public immutable bzpx;
    address public immutable treasury;       // sole, fixed destination for reserve withdrawals
    uint256 public immutable emissionStart;
    uint256 public immutable emissionEnd;

    // ── Global ledger (the terms of the Master Conservation Identity) ─────────────────────
    uint256 public totalStaked;
    uint256 public totalDebt;
    uint256 public protocolReserve;
    uint256 public rewardReserve;
    uint256 public totalEmissionFunded;     // cumulative funded, capped at TOTAL_REWARDS (incremental-safe)

    uint256 public totalBoostedEffective;   // denominator: emission rewards
    uint256 public totalBoostedPure;        // denominator: pure-yield (interest)

    // Σ max(staked_i − debt_i, 0): the aggregate POSITIVE net equity — the set that actually
    // draws from the pot in a breached `emergencyWithdraw`. This is the ONLY correct haircut
    // denominator: `totalStaked − totalDebt` nets underwater positions' negative equity in, so
    // it understates the true claims by the underwater overhang, which both over-pays early
    // exiters (draining the pot, stranding a solvent latecomer) and silently DISARMS the haircut
    // across `claims ≤ pot < totalPositiveEquity`. Maintained through the same single writer
    // `_applyBoost` as the boosted totals, so it inherits their eager, drift-alarmed discipline
    // with no new call sites; the value is public so a watchdog can re-derive Σ max(·,0) off-chain.
    uint256 public totalPositiveEquity;

    uint256 public accRewardPerShare;      // BZPX per unit of emission weight, WAD-scaled
    uint256 public accPureYieldPerShare;   // BZPX per unit of pure-yield weight, WAD-scaled
    uint256 public lastRewardTime;

    // Cumulative interest per unit of debt (WAD). Advanced by `_updateInterestIndex` BEFORE any
    // state change that can move the rate, so each slice of elapsed time is stamped with the rate
    // that actually prevailed across it. A borrower's charge is then read off the difference
    // between two checkpoints and cannot be re-priced after the fact by whoever happens to touch
    // the position.
    uint256 public accInterestPerDebt;
    uint256 public lastInterestTime;

    uint256 public totalRewardsPaid;
    uint256 public totalRewardDistributed;
    uint256 public totalInterestAccruedGlobal;
    uint256 public totalUncollectedInterest;
    uint256 public totalBadDebt;
    // What exits have debited from `totalStaked` beyond zero. The global debit of interest is
    // eager and its attribution lazy, so before an eroded borrower is attributed `totalStaked`
    // can sit below the stake the remaining positions still record; an exit then takes it to 0
    // and the rest is carried here. The attribution that later restores the eroded borrower's
    // uncollectible interest (`_accrueInterestFor`) settles this first and adds only the
    // remainder back, so `totalStaked − stakedOverdraw` is the exact signed total throughout.
    uint256 public stakedOverdraw;
    uint256 public totalLiquidations;
    uint256 public totalAutoLiquidations;   // subset of totalLiquidations carried by user txs
    uint256 public totalLockSweeps;         // expired locks normalised by the autonomous engine

    // monotonicity snapshots (telemetry)
    uint256 public lastAuditedAccReward;
    uint256 public lastAuditedAccPure;

    // ── Emergency (pull-only) ─────────────────────────────────────────────────────────────
    bool    public emergencyMode;
    uint256 public emergencyTrippedAt;

    // ── Autonomous maintenance state ──────────────────────────────────────────────────────
    address[] private _borrowers;
    mapping(address => uint256) private _borrowerIdx;  // 1-based; 0 = not tracked
    uint256 private _maintCursor;
    uint256 public  lastMaintTime;

    // Locker registry — the second maintenance window. EVERY position holding a live lock is
    // tracked here, borrower and pure staker alike, precisely because `_borrowers` cannot see a
    // debt-free position: without this registry an idle pure staker whose lock expired would keep
    // its historical multiplier in the global denominators forever (a yield misallocation, never
    // a solvency breach). An entry is created when a lock is set/extended and destroyed the moment
    // the lock is processed as expired, so the array holds ONLY live commitments plus the expired
    // ones still waiting for their (bounded, self-driving) sweep.
    address[] private _lockers;
    mapping(address => uint256) private _lockerIdx;    // 1-based; 0 = not tracked
    uint256 private _lockCursor;

    struct UserInfo {
        uint256 staked;
        uint256 debt;
        uint256 rewardDebt;
        uint256 pureYieldDebt;
        uint256 checkpointTime;     // when `_checkpoint` last rebased the reward debts: where the next settle's window starts
        uint256 interestIndex;      // checkpoint into accInterestPerDebt
        uint256 trackedBoostedEffective;
        uint256 trackedBoostedPure;
        uint256 trackedEquity;      // this position's max(staked − debt, 0); summand of totalPositiveEquity
        uint64  depositBlock;
        uint64  unlockTime;
        uint16  lockDays;     // committed lock duration in days (0 = no active lock)
    }
    mapping(address => UserInfo) private _users;
    /// @dev Emission earned but not paid because it settled under a hard breach (EMIS-DEFER).
    ///      Kept outside `UserInfo` so a liquidation that deletes the position does not erase it.
    mapping(address => uint256) private _rewardDeferred;
    /// @dev Σ interest attributed to positions (`_accrueInterestFor`), the per-position side of
    ///      `totalInterestAccruedGlobal`. Their difference U is interest already debited from
    ///      `totalStaked` but not yet from any position, i.e. exactly what leaves
    ///      `totalPositiveEquity` stale-high. The breached haircut reads it (3236).
    uint256 private _interestAttributed;
    /// @dev `totalRewardDistributed` when the emergency began; its writers (`_updateGlobal`,
    ///      `_updateInterestIndex`, the P1-C and LOCK-STALE returns in `_settlePendingRewards` and
    ///      `_settlePendingPureYield`) are frozen for the emergency, so `cancelEmergency` requires
    ///      it unchanged (3326 meta-guard). One writer is open in the halt by design: the hatch
    ///      returns the exiter's stale-weight excess of the last emission AND pure-yield window to
    ///      the reserves (`_settleEmission`, `_settlePure`) and moves this anchor by the same
    ///      amount, so the meta-guard keeps its exactness without locking the cancel behind a
    ///      solvent exit.
    uint256 private _distributedAtTrip;

    // ── Events ────────────────────────────────────────────────────────────────────────────
    event EmissionFunded     (address indexed funder, uint256 amount);
    event Deposited          (address indexed user, uint256 amount, uint256 newStake);
    /// @dev `withdraw` requires zero debt and charges no penalty, so it always emits
    ///      (amount, 0, 0, amount); the two middle fields stay in the signature.
    event Withdrawn          (address indexed user, uint256 gross, uint256 debtCleared, uint256 penalty, uint256 net);
    event Borrowed           (address indexed user, uint256 amount, uint256 totalDebt_, uint256 rateBps);
    event Repaid             (address indexed user, uint256 amount, uint256 remaining);
    event InterestAccrued    (address indexed user, uint256 interest, uint256 newStake);
    event Liquidated         (address indexed user, address indexed keeper, uint256 seized, uint256 debt, uint256 keeperBonus, uint256 leftover, uint256 uncoveredBadDebt);
    event MaintenanceSwept   (address indexed by, address indexed liquidated, uint256 keeperBonus);
    event LockSwept          (address indexed by, address indexed user, uint256 releasedBoostedEffective, uint256 releasedBoostedPure);
    event RewardClaimed      (address indexed user, uint256 amount);
    event PureYieldClaimed   (address indexed user, uint256 amount);
    event ReserveWithdrawn   (address indexed to, uint256 amount);
    event UndistributedEmissionSwept(address indexed to, uint256 amount);
    event LockSet            (address indexed user, uint256 lockDays, uint256 unlockTime, uint256 boostBps);
    event LockExpired        (address indexed user);
    event EmergencyDeclared  (address indexed by, uint256 timestamp, bool permissionless);
    event EmergencyCancelled (address indexed by, uint256 timestamp);
    event BadDebtAbsorbed    (address indexed by, uint256 fromReserve, uint256 fromCaller);
    /// @param payout what was actually transferred: net equity, after the haircut in a breach
    event EmergencyWithdrawn (address indexed user, uint256 payout);

    // ── Errors ──────────────────────────────────────────────────────────────────────────
    error Staking__ZeroAmount();
    error Staking__ZeroAddress();
    error Staking__TokenHasNoCode();
    error Staking__InsufficientStake();
    error Staking__LTVExceeded();
    error Staking__UtilTooHigh();
    error Staking__NotLiquidatable();
    error Staking__TransferFailed();
    error Staking__HasDebt();
    error Staking__NoDebt();
    error Staking__FlashLoanProtection();
    error Staking__CapExceeded();
    error Staking__LockTooShort();
    error Staking__LockTooLong();
    error Staking__NoLock();
    error Staking__CannotReduceLock();
    error Staking__StillLocked();
    error Staking__NoStake();
    error Staking__LockExceedsEmissionEnd();
    error Staking__EmissionEnded();
    error Staking__EmergencyActive();
    error Staking__EmergencyNotActive();
    error Staking__NotSelf();
    error Staking__InvariantBreached();
    error Staking__NoBreach();
    error Staking__EmissionNotEnded();
    error Staking__StaleEquity();
    error Staking__PaidIntoBreach();
    error Staking__BelowMinimum();

    /// @dev One body for the minimum of `deposit` and `borrow`; zero is refused here too.
    function _atLeastMinimum(uint256 amount_) private pure {
        if (amount_ < MIN_ACTION_AMOUNT) revert Staking__BelowMinimum();
    }

    // ── Guards ────────────────────────────────────────────────────────────────────────────
    /// @dev PER-TRANSACTION value conservation (not absolute). Snapshots both sides of the
    ///      floor-free identity (see the comment inside) before the body, and after requires the
    ///      CHANGE of one side to equal the CHANGE of the other, within dust. Any accumulated
    ///      historical drift cancels out, so a legitimate user action is NEVER reverted merely
    ///      because the global
    ///      books are a few wei off — this removes the DoS-by-invariant risk. Only a transaction
    ///      that itself leaks value (a real bug/theft) fails. This guard — running on every
    ///      value-moving tx — IS the conservation mechanism; it is intrinsic and needs no keeper
    ///      to trigger it, so every transaction it guards moves the two sides of the identity
    ///      together, to within dust (`emergencyWithdraw` and `syncEquity` sit outside it, so they
    ///      stay callable in a breach).
    ///      Absolute solvency is additionally exposed read-only via `isSolvent()` / `solvency()` /
    ///      `auditInvariants()`, and if a genuine shortfall ever does exist (e.g. a token-level
    ///      failure outside this contract) `tripBreaker()` lets anyone halt — but ONLY under that
    ///      objective on-chain breach, never on healthy state.
    modifier conserves() {
        // LIQ-01: compare the DELTA of the FLOOR-FREE Master Conservation Identity
        //   balance + totalDebt + totalBadDebt + stakedOverdraw
        //     == totalStaked + rewardReserve + protocolReserve + pendingDistribution
        // Every term is an individual non-negative state variable summed WITHOUT any
        // max(x,0)/floor, so the identity is linear in EVERY regime. The old check
        // read _owed(), which floors ledgerNet (ledgerSum vs totalDebt) and the
        // totalBadDebt netting; in terminal distress those floors made a legitimate
        // bad-debt liquidation / repay / interest accrual look like a value leak and
        // reverted it (Staking__InvariantBreached), freezing the very recovery tools
        // (liquidate/repay) exactly when they are needed. Historical drift still
        // cancels because only the CHANGE across the body is compared.
        (uint256 lhsBefore, uint256 rhsBefore) = _conservationSnapshot();
        _;
        // |Δlhs - Δrhs| with lhs = bal+totalDebt+totalBadDebt, rhs = totalStaked+RR+PR+pending.
        // Folded to two locals (lhsAfter+rhsBefore vs lhsBefore+rhsAfter, comparison inlined) to
        // keep the inlined modifier's stack footprint at/below the prior _owed()-based check —
        // this contract is near the via-IR stack/size ceiling and extra modifier locals stack on
        // top of every guarded function's own frame.
        _conservationCheck(lhsBefore, rhsBefore);
    }

    /// @dev The two halves of `conserves()`, lifted OUT of the modifier body. A modifier is
    ///      inlined into every function that wears it, and this one wears 14 — so the full
    ///      identity (two raw balance reads, eight SLOADs, two `_pendingDistribution()` calls,
    ///      the arithmetic and the revert) was emitted 14 times over, twice per site. As
    ///      functions it is emitted ONCE and each site pays a jump. This is byte-for-byte the
    ///      same check in the same order — nothing about the invariant changes — and it also
    ///      relieves the stack pressure the modifier's own comment flags, since the locals now
    ///      live in the helper's frame instead of stacking on top of every guarded function's.
    function _conservationSnapshot() internal view returns (uint256 lhsBefore, uint256 rhsBefore) {
        lhsBefore = _balance() + totalDebt + totalBadDebt + stakedOverdraw;
        rhsBefore = totalStaked + rewardReserve + protocolReserve + _pendingDistribution();
    }

    function _conservationCheck(uint256 lhsBefore, uint256 rhsBefore) internal view {
        uint256 lhs = _balance() + totalDebt + totalBadDebt + stakedOverdraw + rhsBefore;
        uint256 rhs = lhsBefore + totalStaked + rewardReserve + protocolReserve + _pendingDistribution();
        if ((lhs > rhs ? lhs - rhs : rhs - lhs) > CONSERVATION_DUST) revert Staking__InvariantBreached();
    }
    modifier whenNotEmergency() {
        _requireNotEmergency();
        _;
    }

    /// @dev Same reasoning as `_conservationSnapshot`: worn by 13 functions, so the SLOAD and the
    ///      revert were emitted 13 times. One copy, thirteen jumps.
    function _requireNotEmergency() internal view {
        if (emergencyMode) revert Staking__EmergencyActive();
    }

    /// @param cellCap_ the most one custody address may hold: the token's per-wallet cap, measured
    ///        at deployment (`type(uint256).max` for a token without one). See BlazePhoenixCustody.
    constructor(address bzpx_, address treasury_, uint256 cellCap_) {
        if (bzpx_ == address(0) || treasury_ == address(0)) revert Staking__ZeroAddress();
        // The raw token calls treat empty returndata as success (non-standard tokens return
        // nothing), and a call to an account without code also succeeds with empty returndata.
        // `conserves` would still reject every deposit (the balance never moves), so a codeless
        // token is a dead deployment rather than a theft; this makes it fail at deployment.
        // Constructor-only: no runtime bytes.
        if (bzpx_.code.length == 0) revert Staking__TokenHasNoCode();
        bzpx          = bzpx_;
        Custody.init(bzpx_, cellCap_);
        treasury      = treasury_;
        emissionStart = block.timestamp;
        emissionEnd   = block.timestamp + EMISSION_LENGTH;
        lastRewardTime = block.timestamp;
        lastInterestTime = block.timestamp;
        lastMaintTime  = block.timestamp;
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ROLE_ADMIN, msg.sender);
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  BOOST CURVE
    // ════════════════════════════════════════════════════════════════════════════════════
    /// @notice Boost (bps) for a committed lock of `lockDays_` days, continuous in duration.
    ///         boost(d) = BOOST_BASE + BOOST_LINEAR·(d/365) + BOOST_QUAD·(d/365)², integer-floored.
    /// @param  lockDays_ committed duration in days; 0 means no lock, values above MAX_LOCK_DAYS clamp
    /// @return bps multiplier in basis points, 10000 == 1.00x
    function boostByDays(uint256 lockDays_) public pure returns (uint256 bps) {
        if (lockDays_ == 0) return BOOST_BASE;
        lockDays_ = _min(lockDays_, MAX_LOCK_DAYS);
        unchecked {
            // d ≤ 2555, so every product is far below 2^256 — no overflow.
            bps = BOOST_BASE
                + (BOOST_LINEAR * lockDays_) / DAYS_PER_YEAR
                + (BOOST_QUAD * lockDays_ * lockDays_) / (DAYS_PER_YEAR * DAYS_PER_YEAR);
        }
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  ADMIN (bounded; no arbitrary-destination transfers; renounce-able)
    // ════════════════════════════════════════════════════════════════════════════════════
    /// @notice Seed the emission reserve. INCREMENTAL: may be called multiple times, but the
    ///         CUMULATIVE funded amount can never exceed TOTAL_REWARDS. This removes the
    ///         one-shot deploy risk (a wrong first amount is no longer irreversible) while still
    ///         hard-capping total emission. Conservation-safe: balance and rewardReserve rise by
    ///         the same amount.
    /// @param amount_ BZPX pulled from the caller into `rewardReserve`
    function fundEmission(uint256 amount_) external nonReentrant onlyRole(ROLE_ADMIN) conserves {
        if (amount_ == 0) revert Staking__ZeroAmount();
        if (totalEmissionFunded + amount_ > TOTAL_REWARDS) revert Staking__CapExceeded();
        // Settle the clock against the PRE-funding reserve. `_updateGlobal` caps each slice at
        // whatever `rewardReserve` holds, so a window that ran with nothing behind it accrues
        // nothing — but only if it is settled before the new funding lands. Without this, topping
        // the reserve up later retroactively pays out a window the protocol could not have paid.
        _updateGlobal();
        _pull(amount_);
        totalEmissionFunded += amount_;
        rewardReserve       += amount_;
        emit EmissionFunded(msg.sender, amount_);
    }

    /// @notice Withdraw protocol revenue to the IMMUTABLE treasury only, and only for the part of
    ///         the reserve already collected from positions. Cannot touch principal (bounded by
    ///         protocolReserve) and cannot pick a destination. Refused when the book would read a
    ///         hard breach after it.
    /// @param amount_ requested BZPX; anything above the collected part of the reserve
    ///        (`protocolReserve` less the interest not yet charged to any position) is clamped to it
    function withdrawReserve(uint256 amount_)
        external nonReentrant onlyRole(ROLE_ADMIN) whenNotEmergency conserves
    {
        if (amount_ == 0) revert Staking__ZeroAmount();
        _updateGlobal();   // read the book as of now: the elapsed interest slice moves the reserve and the claims
        // Revenue leaves only once it has been collected. The interest slice lands in the reserve
        // when the book is debited, before any position has paid it; U is that part, and the reserve
        // is what covers it if the position cannot. Read after the accrual above.
        amount_ = _min(amount_, _sub0(protocolReserve, _unattributedInterest()));
        protocolReserve -= amount_;
        _pay(treasury, amount_);
        // Revenue leaves only while every claim is covered, read AFTER it leaves: once a hidden
        // loss has pushed `totalStaked + rewardReserve` below `totalDebt`, the reserve is what
        // keeps the pot covering every claim, and taking it opens a breach on a book that read
        // solvent. A withdrawal never shrinks the deficit, so the same read refuses one out of a
        // book already in breach, where the reserve goes to `absorbBadDebt` first.
        if (_hardBreach()) revert Staking__InvariantBreached();
        emit ReserveWithdrawn(treasury, amount_);
    }

    /// @notice After the emission programme has ended, return whatever emission could never be
    ///         distributed to the treasury.
    ///
    ///         Emission is a pure function of time and the accumulator deliberately does not
    ///         advance while nothing is earning — that is what stops a latecomer harvesting a
    ///         backlog they were never exposed to, and it stays exactly as it is. The consequence
    ///         is that an empty window leaves that window's scheduled emission in `rewardReserve`
    ///         with no recipient (so does the part of a window that MIN_EMISSION_WEIGHT damps away;
    ///         the schedule itself closes at exactly TOTAL_REWARDS and leaves no tail): past
    ///         `emissionEnd` the accumulator can never advance again, `deposit` is closed, and
    ///         `withdrawReserve` is bounded by `protocolReserve`. Without this function those tokens
    ///         are owed to nobody and reachable by nobody, and `_owed()` overstates real liabilities
    ///         by that amount for the rest of the contract's life — which would distort
    ///         `collateralRatio()` and `solvency()`, the two interfaces offered as trustless
    ///         verification. A programme that stranded nothing leaves a zero residue, and the call
    ///         is then refused with `Staking__ZeroAmount`.
    ///
    ///         `_updateGlobal()` runs first so every token that is still legitimately payable is
    ///         settled into the accumulator before the remainder is treated as undistributable.
    ///         Refused when the book would read a hard breach after it. What the treasury wallet
    ///         cannot hold is parked in its name by custody (E2) and collected with claimRewards().
    function sweepUndistributedEmission()
        external nonReentrant onlyRole(ROLE_ADMIN) whenNotEmergency conserves
    {
        if (block.timestamp < emissionEnd) revert Staking__EmissionNotEnded();
        _updateGlobal();
        uint256 residue = rewardReserve;
        if (residue == 0) revert Staking__ZeroAmount();
        rewardReserve = 0;
        _pay(treasury, residue);
        // Same rule as `withdrawReserve`, read AFTER the sweep: the residue sits in `_owed()` and in
        // the pot, and once a hidden loss has pushed `totalStaked + protocolReserve` below
        // `totalDebt` it is what keeps the pot covering every claim, so taking it opens a breach on
        // a book that read solvent. A sweep never shrinks the deficit, so the same read also refuses
        // a sweep out of a book already in breach.
        if (_hardBreach()) revert Staking__InvariantBreached();
        emit UndistributedEmissionSwept(treasury, residue);
    }

    /// @notice Guardian halt of new risk: `deposit`, `borrow`, `lock` and `liquidate` stop, and the
    ///         autonomous sweep switches off so nobody is liquidated while they cannot act.
    ///         `repay`, `withdraw`, the claims and the lock pokes stay open.
    function pause()   external onlyRole(ROLE_GUARDIAN) { _pause();   }
    /// @notice Admin resume. Not available during an emergency: `cancelEmergency` comes first.
    function unpause() external onlyRole(ROLE_ADMIN) whenNotEmergency { _unpause(); }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  EMERGENCY — pull-only, no sweep
    // ════════════════════════════════════════════════════════════════════════════════════

    /// @notice Permissionless circuit-breaker — but ONLY when the blockchain itself proves
    ///         insolvency. It requires `_hardBreach()` (real BZPX balance + dust < `_owed()`), an
    ///         objective, on-chain, un-spoofable condition: nobody can lower the contract's balance
    ///         except through flows that lower `_owed()` by the same amount, and donations only
    ///         raise the balance. So this can fire only on a genuine shortfall (a real bug, a
    ///         theft, or recorded bad debt the reserve could not cover), never on healthy state. It
    ///         is also REVERSIBLE: if the reading was transient, the admin calls
    ///         `cancelEmergency()` once `_hardBreach()` clears (for bad debt, after `syncEquity`
    ///         records the loss of each underwater position and `absorbBadDebt` recapitalises
    ///         it) and the protocol resumes — so the worst a spurious
    ///         trip can do is a temporary, admin-undoable pause, not a permanent freeze. Cannot
    ///         move funds. Reverts with `Staking__NoBreach` on a solvent book. `nonReentrant`: the
    ///         book is judged, and its emergency anchor taken, between doors and never inside one.
    function tripBreaker() external nonReentrant {
        if (emergencyMode) revert Staking__EmergencyActive();
        if (!_hardBreach()) revert Staking__NoBreach();
        _enterEmergency(true);
    }

    /// @notice Discretionary halt the GUARDIAN may declare for an off-chain-discovered issue,
    ///         independent of the on-chain breach condition. Cannot move funds.
    function declareEmergency() external onlyRole(ROLE_GUARDIAN) {
        if (emergencyMode) revert Staking__EmergencyActive();
        _enterEmergency(false);
    }

    /// @dev Shared body of `tripBreaker` and `declareEmergency`.
    function _enterEmergency(bool tripped) internal {
        _updateGlobal();   // charge interest and emission up to the halt, THEN freeze both (3326)
        emergencyMode = true; emergencyTrippedAt = block.timestamp;
        _distributedAtTrip = totalRewardDistributed;
        if (!paused()) _pause();
        emit EmergencyDeclared(msg.sender, block.timestamp, tripped);
    }

    /// @notice Resume only if the hard invariant currently holds. Contract stays paused;
    ///         admin calls unpause() separately.
    function cancelEmergency() external onlyRole(ROLE_ADMIN) {
        if (!emergencyMode) revert Staking__EmergencyNotActive();
        if (_hardBreach())  revert Staking__InvariantBreached();
        // Resume both clocks at NOW so the emergency window is never charged or emitted
        // retroactively: with the flag still set, `_updateGlobal` only slides lastInterestTime and
        // lastRewardTime. If the emergency passed with no exit or fundEmission, both still sit
        // at the trip, and without this slide the first post-resume settle would pay the halt.
        _updateGlobal();
        // Meta-guard (3326): every writer of totalRewardDistributed is frozen in an emergency.
        if (totalRewardDistributed != _distributedAtTrip) revert Staking__InvariantBreached();
        emergencyMode = false; emergencyTrippedAt = 0;
        emit EmergencyCancelled(msg.sender, block.timestamp);
    }

    /// @notice Recapitalise recorded bad debt. Anyone may call it, paused or in emergency: the
    ///         protocol reserve covers first (the order every loss path already follows), then
    ///         up to `amount_` BZPX is pulled from the caller, capped at what is still uncovered.
    ///         Each covered token lowers `totalBadDebt` and raises the balance (or lowers
    ///         `protocolReserve`) by the same amount, so the identity is unchanged and `conserves`
    ///         proves it. It moves nothing out and pays the caller nothing. It reaches only
    ///         RECORDED loss: the loss of an underwater position is recorded first by `syncEquity`
    ///         (or by that position's own exit or liquidation). Once the uncovered loss is back
    ///         within the dust, `isSolvent()` reads true and `cancelEmergency` passes.
    ///         Applies the protocol reserve as last written; the reserve share of interest not
    ///         yet accrued by a transaction is not in it.
    ///         Reverts with `Staking__ZeroAmount` when nothing would be absorbed.
    /// @param amount_ the most BZPX the caller is willing to contribute after the reserve
    function absorbBadDebt(uint256 amount_) external nonReentrant conserves {
        uint256 bad = totalBadDebt;
        uint256 fromReserve = _min(bad, protocolReserve);
        uint256 fromCaller  = _min(amount_, bad - fromReserve);
        if (fromReserve + fromCaller == 0) revert Staking__ZeroAmount();
        protocolReserve -= fromReserve;
        totalBadDebt     = bad - fromReserve - fromCaller;
        if (fromCaller != 0) _pull(fromCaller);
        emit BadDebtAbsorbed(msg.sender, fromReserve, fromCaller);
    }

    /// @notice Emergency only, permissionless, moves no tokens: attributes the frozen interest of
    ///         `user_` and refreshes its tracked equity (weights unchanged), so once every borrower
    ///         is synced `totalPositiveEquity` is exact and the breached haircut can run (3236).
    ///         A position whose stake no longer exceeds its debt is written off in the same call:
    ///         its equity is zero, interest is frozen and repay is closed, so its own
    ///         `emergencyWithdraw` would pay 0 and book the same loss. The write-off closes it as
    ///         that exit does: the shortfall `debt - staked` goes to `protocolReserve` first and the
    ///         rest to `totalBadDebt`, where `absorbBadDebt` can cover it. Without it the shortfall
    ///         stays inside the floored `owed()` and no recapitalisation reaches it. A position
    ///         above water, or without debt, is only re-checkpointed.
    ///         Unlike that exit, the write-off is not the holder's choice: a credit already
    ///         deferred to the position (`pendingRewards`) stays owed to it, as after a liquidation.
    /// @param user_ the position to sync
    function syncEquity(address user_) external nonReentrant {
        if (!emergencyMode) revert Staking__EmergencyNotActive();
        _attribute(user_);
        UserInfo storage u = _users[user_];
        uint256 debt = u.debt;
        uint256 principal = u.staked;
        if (debt == 0 || principal > debt) return;
        // As `emergencyWithdraw`: equity 0 earns nothing at the live weight, so only the
        // stale-weight excess moves, mirrored on the 3326 anchor.
        uint256 d0 = totalRewardDistributed;
        _settleEmission(u);
        _settlePure(u);
        uint256 moved = d0 - totalRewardDistributed;
        if (moved != 0) _distributedAtTrip -= moved;
        // Δ(lhs) = −debt + (badDebt − covered) = −principal − covered = Δ(rhs).
        uint256 badDebt = debt - principal;
        uint256 covered = _min(badDebt, protocolReserve);
        protocolReserve -= covered;
        unchecked { totalBadDebt += badDebt - covered; }
        _debitStaked(principal);
        totalDebt = _sub0(totalDebt, debt);
        _removeBorrower(user_);
        u.staked = 0; u.debt = 0;
        _applyBoost(u, 0, 0);
        _removeLocker(user_);
        delete _users[user_];   // `_rewardDeferred` stays: emission earned before, still hers
        unchecked { ++totalLiquidations; }
        emit Liquidated(user_, msg.sender, principal, debt, 0, 0, badDebt - covered);
    }

    /// @notice During emergency, pull your OWN net equity (staked - debt). Debt is netted
    ///         against principal (collateral == borrowed asset). Interest is charged up to the
    ///         trip and frozen since; unpaid emission and pure yield are forfeited and stay
    ///         counted in `owed()` with no position to claim them (docs/KNOWN_ISSUES.md); the
    ///         stale-weight excess of the last emission window returns to `rewardReserve`. In a
    ///         breached emergency the payout is scaled pro rata (below). Closes the position entirely.
    ///         Funnels through _applyBoost, so exiting cannot leave a stale boosted "ghost"
    ///         share behind. NOT conservation-guarded, so it remains callable even while the
    ///         contract is in a breached state.
    function emergencyWithdraw() external nonReentrant {
        if (!emergencyMode) revert Staking__EmergencyNotActive();
        // Close the emission window on the weights that were actually present BEFORE this exit
        // removes its share. Without it the window since lastRewardTime is integrated later over
        // the stayers alone, and each stayer is paid the exiter's part on top of its own. The
        // exiter's own part is forfeited as before (only its stale-weight excess moves, below);
        // what changes here is who the window is divided among. Interest is frozen in emergency, so the index
        // update inside only slides the clock.
        _updateGlobal();
        _accrueInterestFor(msg.sender);   // attribute what this position already owes before exiting
        UserInfo storage u = _users[msg.sender];
        // The exiter's own emission and pure yield are forfeited (stay in distributed - paid, see
        // KNOWN_ISSUES); the stale-weight excess of its last emission window AND of its last
        // pure-yield window was never earned by anyone, so each goes back to its reserve exactly
        // as a settle would have moved it. Read before the position closes.
        // The move is measured on `totalRewardDistributed` itself and mirrored on the 3326 anchor,
        // so `cancelEmergency` still reads an exact freeze and a solvent exit never locks it.
        uint256 d0 = totalRewardDistributed;
        _settleEmission(u);
        _settlePure(u);
        uint256 moved = d0 - totalRewardDistributed;
        if (moved != 0) _distributedAtTrip -= moved;
        uint256 principal = u.staked;
        uint256 debt   = u.debt;
        // ERODED-EXIT. A borrower whose interest has outgrown its whole collateral reaches here with
        // `principal == 0 && debt > 0`. It still closes: payout 0, and the `debt > principal` branch
        // below books the debt as a loss, which is what lets `absorbBadDebt` cover it.
        uint256 payout = _sub0(principal, debt);

        // Pro-rata solvency haircut (H-05 / EMG-01/02): in a BREACHED emergency the contract may
        // hold less than it owes. Scale each exit by pot/E, where E = totalPositiveEquity =
        // Σ max(staked − debt, 0) is the aggregate of exactly the positions that draw from the pot.
        // The earlier denominator `totalStaked − totalDebt` netted underwater positions' NEGATIVE
        // equity in, understating E by the underwater overhang: it over-paid early exiters and,
        // in the band `claims ≤ pot < E`, made the `pot < claims` gate false and disarmed the
        // haircut in the very state it exists for. `eCorr` replaces this exiter's tracked term
        // (possibly stale-high, since interest freezes at the trip and the accrual above has already
        // debited its stake but not its trackedEquity) with its exact post-accrual `payout`, so the
        // denominator is exact w.r.t. this exit. EXACTNESS (3236): in an emergency interest is
        // frozen and every attribution, before the trip as after it, refreshes trackedEquity in the
        // same transaction (EQUITY-FRESH, `_attribute`), so the only stale part of E is U = global −
        // attributed interest. The haircut runs only with U within dust (else
        // `Staking__StaleEquity`, cleared by `syncEquity`); then E is the true Σ of
        // positive equity, pot/E is constant across exits up to the floor, and no payout depends
        // on the exit order on a book that is not recapitalised between them: `absorbBadDebt`
        // stays open in an emergency, and a contribution from its caller raises the pot that
        // later exits divide. Σ payouts ≤ pot in every order.
        // When solvent (pot ≥ eCorr) the branch never engages and full net equity is paid, as before.
        if (payout > 0) {
            uint256 pot   = _balance();
            // Self-corrected denominator: totalPositiveEquity − (this exiter's stale-high term) +
            // (its exact equity). eCorr ≥ payout always (the total includes u.trackedEquity as a
            // summand), so no underflow and no division by zero once payout > 0.
            uint256 eCorr = totalPositiveEquity - u.trackedEquity + payout;
            if (pot < eCorr) {
                // STALE-EQUITY (3236). The scale is exact only on a fresh book: U = global −
                // attributed interest is what keeps other positions' trackedEquity stale-high.
                // With U above dust the exit waits for `syncEquity`. Meta-guard: attributed can
                // never exceed global by more than rounding; if it does the U reading is wrong.
                uint256 g = totalInterestAccruedGlobal;
                uint256 a = _interestAttributed;
                if (g > a + CONSERVATION_DUST || a > g + CONSERVATION_DUST) revert Staking__StaleEquity();
                payout = ML.mulDiv(payout, pot, eCorr);
            }
        }

        // An under-water exit realises a loss, exactly as a liquidation does. Removing more debt
        // than collateral shrinks the `− totalDebt` term of `_owed()` with nothing to offset it,
        // so the shortfall MUST be recorded here for the identity to survive the exit:
        //     Δ(owed − totalBadDebt) = −principal − covered + debt − (badDebt − covered) = 0
        // This mirrors `_executeLiquidation`, which has always handled the same event correctly.
        if (debt > principal) {
            uint256 badDebt = debt - principal;
            uint256 covered = badDebt > protocolReserve ? protocolReserve : badDebt;
            protocolReserve -= covered;
            unchecked { totalBadDebt += (badDebt - covered); }
        }

        _debitStaked(principal);
        if (debt > 0) { totalDebt = _sub0(totalDebt, debt); _removeBorrower(msg.sender); }

        // Zero the per-user fields BEFORE the single writer: _applyBoost derives this position's
        // positive-equity contribution from u.staked/u.debt, so it must see them at their FINAL
        // (exited) value or it would re-add the exiter's equity to totalPositiveEquity instead of
        // releasing it. Mirrors _executeLiquidation, which zeroes u.debt/u.staked before its
        // _applyBoost(u,0,0). The subsequent `delete` clears trackedEquity along with the rest.
        u.staked = 0; u.debt = 0;
        _applyBoost(u, 0, 0);              // single-writer cleanup — releases boosted + positive-equity share
        _removeLocker(msg.sender);         // the position is gone; leave no ghost registry entry
        delete _users[msg.sender];
        delete _rewardDeferred[msg.sender];   // deferred emission is unpaid emission: forfeited too

        _pay(msg.sender, payout);   // payout 0 included: what custody parked for the caller leaves here (E2)
        emit EmergencyWithdrawn(msg.sender, payout);
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  USER ACTIONS — each ends by driving autonomous maintenance
    // ════════════════════════════════════════════════════════════════════════════════════

    /// @notice Stake `amount_` and commit it for `lockDays_` days. STAKING IS ALWAYS LOCKED:
    ///         every deposit sets/extends a lock between MIN_LOCK_DAYS and the decreasing
    ///         countdown cap (days remaining to the emission close, ≤ MAX_LOCK_DAYS). A
    ///         top-up may only EXTEND the existing unlock, never shorten it: if the chosen
    ///         duration would land before the current unlock, the longer existing lock is kept
    ///         and the new funds simply inherit it. Stake cannot leave before its unlock.
    ///         Closed under a hard breach.
    /// @param amount_   BZPX pulled from the caller, at least 1,000 (MIN_ACTION_AMOUNT) for a new
    ///                  stake and for a top-up; the wallet total may not exceed MAX_STAKE_PER_WALLET
    /// @param lockDays_ requested lock, MIN_LOCK_DAYS..maxLockDaysAvailable()
    function deposit(uint256 amount_, uint256 lockDays_)
        external nonReentrant whenNotPaused whenNotEmergency conserves
    {
        _atLeastMinimum(amount_);
        _checkLockBounds(lockDays_);

        UserInfo storage u = _users[msg.sender];
        if (u.staked + amount_ > MAX_STAKE_PER_WALLET) revert Staking__CapExceeded();

        // Decreasing countdown: a lock may never extend past the emission close (the getter's own
        // body, so the published maximum is the enforced one).
        if (lockDays_ > maxLockDaysAvailable()) revert Staking__LockExceedsEmissionEnd();

        // No new money into a pot that cannot cover its claims: it would only fund the shortfall.
        if (_hardBreach()) revert Staking__InvariantBreached();
        _updateGlobal();
        _autoMaintain(msg.sender);   // LOSS-FIRST: every loss this tx books precedes the settles
        _settlePendingRewards(msg.sender);
        _settlePendingPureYield(msg.sender);
        _processLockExpiry(msg.sender);

        _pull(amount_);

        u.staked      += amount_;
        u.depositBlock = uint64(block.number);
        totalStaked   += amount_;

        // Set or extend the lock — never reduce it.
        // casting to 'uint64' is safe because the sum is (now + at most 2555 days) — a unix time
        // near 2^31 seconds, nine orders of magnitude below uint64.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 newUnlock = uint64(block.timestamp + lockDays_ * 1 days);
        if (newUnlock >= u.unlockTime) {
            u.unlockTime = newUnlock;
            // casting to 'uint16' is safe because lockDays_ <= MAX_LOCK_DAYS (2555) is enforced above.
            // forge-lint: disable-next-line(unsafe-typecast)
            u.lockDays   = uint16(lockDays_);
            emit LockSet(msg.sender, lockDays_, newUnlock, boostByDays(lockDays_));
        } else {
            // The longer existing lock is kept — that semantics is deliberate and unchanged. What
            // must NOT survive is the stored duration being applied to capital that never paid for
            // it: the multiplier has to describe the commitment the INCOMING principal actually
            // gets, not one the wallet made at some earlier point with different money.
            //
            // SCOPE, precisely. This re-key fires when new principal enters. It does NOT make the
            // multiplier decay: a position that locks for seven years and never touches itself
            // again is paid at seven years for the whole term, even with 555 days left, while a
            // fresh 555-day lock is paid at 555 days. That is deliberate — the long position has
            // genuinely been illiquid the entire time and is being paid for the commitment it
            // made, amortised across its life. Making the multiplier decay with the remaining
            // term is a different (veCRV-style) design; it would require the maintenance sweep to
            // re-synchronise every live locker continuously rather than only at expiry, otherwise
            // every locked position would sit permanently over-weighted between touches.
            //
            // `unlockTime` is untouched, so nothing here shortens anybody's lock. The remainder is
            // >= lockDays_ >= MIN_LOCK_DAYS (this branch only runs when the existing unlock is the
            // later one) and <= MAX_LOCK_DAYS, so the uint16 cast cannot truncate.
            uint256 remainingDays = (uint256(u.unlockTime) - block.timestamp) / 1 days;
            // forge-lint: disable-next-line(unsafe-typecast)
            u.lockDays = uint16(remainingDays);
            emit LockSet(msg.sender, remainingDays, u.unlockTime, boostByDays(remainingDays));
        }
        _addLocker(msg.sender);   // idempotent: a shorter top-up inherits (and stays under) the live lock

        _resync(msg.sender);
        emit Deposited(msg.sender, amount_, u.staked);
    }

    /// @notice Borrow BZPX against your own stake. After this call's interest accrual, the new
    ///         total debt may not exceed MAX_LTV % of your net stake (staked − debt), and the book
    ///         may not exceed MAX_PROTOCOL_UTIL_WAD utilisation. While any debt is open the
    ///         position earns no pure yield and cannot withdraw. Closed under a hard breach.
    ///         The cap is measured on the net stake before the borrow (staked − debt), so the
    ///         total a position reaches depends on how the borrowing is sliced; a single borrow
    ///         from zero debt reaches the most.
    /// @param amount_ BZPX sent to the caller and added to its debt, at least 1,000 (MIN_ACTION_AMOUNT)
    function borrow(uint256 amount_)
        external nonReentrant whenNotPaused whenNotEmergency conserves
    {
        _atLeastMinimum(amount_);

        _updateGlobal();
        _autoMaintain(msg.sender);   // LOSS-FIRST
        // Lending out of a short pot pays the borrower at par and shrinks everyone else's share.
        if (_hardBreach()) revert Staking__InvariantBreached();
        _settlePendingRewards(msg.sender);
        _settlePendingPureYield(msg.sender);
        _processLockExpiry(msg.sender);

        UserInfo storage u = _users[msg.sender];
        if (u.debt + amount_ > _ltvCap(u)) revert Staking__LTVExceeded();   // LTV on EFFECTIVE stake
        // Aggregate cap (H-04): no single borrow may lift the WHOLE book past the
        // protocol utilisation ceiling. A caller with LTV headroom has staked
        // collateral, so totalStaked > 0 holds here — the zero-guard is defensive.
        if (totalStaked == 0 ||
            ML.mulDiv(totalDebt + amount_, WAD, totalStaked) > MAX_PROTOCOL_UTIL_WAD)
            revert Staking__UtilTooHigh();

        bool wasZeroDebt = (u.debt == 0);
        u.debt          += amount_;
        totalDebt       += amount_;
        if (wasZeroDebt) _addBorrower(msg.sender);

        _resync(msg.sender);

        _pay(msg.sender, amount_);
        emit Borrowed(msg.sender, amount_, u.debt, _interestRate());
    }

    /// @notice Repay up to `amount_` of your debt; only the outstanding debt is pulled.
    /// @dev repay is allowed under pause (a borrower must always be able to de-risk).
    /// @param amount_ the most BZPX to repay, pulled from the caller
    function repay(uint256 amount_) external nonReentrant whenNotEmergency conserves {
        if (amount_ == 0) revert Staking__ZeroAmount();

        _updateGlobal();
        UserInfo storage u = _users[msg.sender];
        if (u.debt == 0) revert Staking__NoDebt();
        _autoMaintain(msg.sender);   // LOSS-FIRST

        _settlePendingRewards(msg.sender);
        _settlePendingPureYield(msg.sender);
        _processLockExpiry(msg.sender);
        if (u.debt == 0) revert Staking__NoDebt();

        uint256 toRepay = amount_ > u.debt ? u.debt : amount_;
        _pull(toRepay);

        u.debt    -= toRepay;
        totalDebt -= toRepay;
        if (u.debt == 0) { _removeBorrower(msg.sender); if (u.staked > 0) u.depositBlock = uint64(block.number); }

        _resync(msg.sender);
        emit Repaid(msg.sender, toRepay, u.debt);
    }

    /// @notice Withdraw unlocked stake, after settling pending emission and pure yield.
    /// @dev withdraw is allowed under pause (exit), blocked under emergency (use emergencyWithdraw).
    ///      TWO hard preconditions: (1) the lock must have expired, and (2) the position must be
    ///      DEBT-FREE — a borrower must repay everything before withdrawing any stake. There is no
    ///      early-exit-with-debt path and therefore no exit penalty. A third: more than
    ///      MIN_DEPOSIT_BLOCKS must have passed since the last deposit. Closed under a hard breach.
    /// @param amount_ BZPX of stake sent back to the caller
    function withdraw(uint256 amount_) external nonReentrant whenNotEmergency conserves {
        if (amount_ == 0) revert Staking__ZeroAmount();
        UserInfo storage u = _users[msg.sender];
        if (u.debt != 0)                                         revert Staking__HasDebt();      // repay everything first
        if (block.number <= u.depositBlock + MIN_DEPOSIT_BLOCKS) revert Staking__FlashLoanProtection();
        if (u.lockDays > 0 && block.timestamp < u.unlockTime)    revert Staking__StillLocked();

        _updateGlobal();
        _autoMaintain(msg.sender);   // LOSS-FIRST
        // A full-value exit out of a pot that cannot cover every claim is first-come-first-served:
        // the first exiter takes 100% and the shortfall lands on whoever is left. Under a hard
        // breach the only fair exit is the pro-rata one, so the normal channel closes and the
        // permissionless `tripBreaker` opens `emergencyWithdraw` with its haircut.
        if (_hardBreach()) revert Staking__InvariantBreached();
        _settlePendingRewards(msg.sender);
        _settlePendingPureYield(msg.sender);
        _processLockExpiry(msg.sender);

        if (u.staked < amount_) revert Staking__InsufficientStake();

        _updateInterestIndex();      // price the elapsed slice before totalStaked moves the rate
        u.staked    -= amount_;
        // SATURATING, as `emergencyWithdraw` always was. Asymmetry found on 2026-08-19: the
        // emergency channel saturated, but `withdraw` and `liquidate` used a raw `-=`. The global
        // interest debit is EAGER over the whole book while per-user collection is LAZY, so if
        // `totalStaked` ever fell below Sigma u.staked the NORMAL exit channel would panic on
        // underflow and lock funds while the emergency one went through — the unprotected channel
        // was exactly the one everybody uses. No exploit was demonstrated: this removes the CLASS,
        // not a known bug. Cost asymmetry: saturating costs one comparison; not saturating costs
        // the last user being unable to exit.
        _debitStaked(amount_);

        _resync(msg.sender);

        _pay(msg.sender, amount_);
        emit Withdrawn(msg.sender, amount_, 0, 0, amount_);
    }

    /// @notice Pay your pending emission and pure yield, charge your interest and refresh your
    ///         weight. Closed under a hard breach.
    function claimRewards() external nonReentrant whenNotEmergency conserves {
        // Same rule as `withdraw`: no full-value payout while the pot cannot cover every claim.
        if (_hardBreach()) revert Staking__InvariantBreached();
        _updateGlobal();
        _autoMaintain(msg.sender);   // LOSS-FIRST
        _settlePendingRewards(msg.sender);
        _settlePendingPureYield(msg.sender);
        _pay(msg.sender, 0);   // E2: what custody parked for the caller is offered again, due or not
        _processLockExpiry(msg.sender);
        _resync(msg.sender);
    }

    /// @notice The debt-free claim, behind the same flash-loan delay as `withdraw`: pays pending
    ///         pure yield and pending emission. Closed under a hard breach.
    function claimPureYield() external nonReentrant whenNotEmergency conserves {
        UserInfo storage u = _users[msg.sender];
        if (u.debt != 0) revert Staking__HasDebt();
        if (block.number <= u.depositBlock + MIN_DEPOSIT_BLOCKS) revert Staking__FlashLoanProtection();
        if (_hardBreach()) revert Staking__InvariantBreached();
        _updateGlobal();
        _autoMaintain(msg.sender);   // LOSS-FIRST
        _settlePendingRewards(msg.sender);
        _settlePendingPureYield(msg.sender);
        _resync(msg.sender);
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  LOCK
    // ════════════════════════════════════════════════════════════════════════════════════
    /// @dev The static bounds `deposit` and `lock` share, in the order both always checked them.
    function _checkLockBounds(uint256 lockDays_) internal view {
        if (lockDays_ < MIN_LOCK_DAYS) revert Staking__LockTooShort();
        if (lockDays_ > MAX_LOCK_DAYS) revert Staking__LockTooLong();
        if (block.timestamp >= emissionEnd) revert Staking__EmissionEnded();
    }

    /// @notice Commit your stake for `lockDays_` days (min MIN_LOCK_DAYS, max MAX_LOCK_DAYS) to
    ///         earn a boost. A decreasing countdown caps the duration at the time remaining until
    ///         the emission close, so no lock can ever outlast emission. Commitments can only
    ///         be EXTENDED (the new unlock must be later than the current one), never shortened.
    /// @param lockDays_ new lock duration from now, MIN_LOCK_DAYS..maxLockDaysAvailable()
    function lock(uint256 lockDays_) external nonReentrant whenNotPaused whenNotEmergency conserves {
        _checkLockBounds(lockDays_);

        UserInfo storage u = _users[msg.sender];
        if (u.staked == 0) revert Staking__NoStake();
        if (block.number <= u.depositBlock + MIN_DEPOSIT_BLOCKS) revert Staking__FlashLoanProtection();

        // Decreasing countdown: the lock may never extend past the emission close.
        if (lockDays_ > maxLockDaysAvailable()) revert Staking__LockExceedsEmissionEnd();

        _updateGlobal();
        _autoMaintain(msg.sender);   // LOSS-FIRST
        _settlePendingRewards(msg.sender);
        _settlePendingPureYield(msg.sender);

        _processLockExpiry(msg.sender);   // an elapsed commitment is cleared (and de-registered) first

        // casting to 'uint64' is safe because the sum is (now + at most 2555 days) — see deposit().
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 newUnlock = uint64(block.timestamp + lockDays_ * 1 days);
        if (newUnlock <= u.unlockTime) revert Staking__CannotReduceLock();

        // casting to 'uint16' is safe because lockDays_ <= MAX_LOCK_DAYS (2555) is enforced above.
        // forge-lint: disable-next-line(unsafe-typecast)
        u.lockDays   = uint16(lockDays_);
        u.unlockTime = newUnlock;
        _addLocker(msg.sender);

        _resync(msg.sender);
        emit LockSet(msg.sender, lockDays_, u.unlockTime, boostByDays(lockDays_));
    }

    /// @notice Permissionless state resynchronisation: normalise ONE position whose commitment has
    ///         elapsed, releasing its boost weight from the global denominators. Anyone may call it
    ///         for anyone, at their own gas cost — nobody has to wait for the rotating window.
    ///         Routed through the same `lockStep` the autonomous sweep uses, so there is exactly ONE
    ///         normalisation path in the contract and no chance of the two drifting apart. Unlike
    ///         the sweep it is NOT wrapped in try/catch: the caller asked for this specific position,
    ///         so a failure is surfaced rather than silently swallowed.
    /// @param user_ a position whose lock has elapsed
    function pokeExpiredLock(address user_) external nonReentrant whenNotEmergency conserves {
        UserInfo storage u = _users[user_];
        if (u.lockDays == 0) revert Staking__NoLock();
        if (block.timestamp < u.unlockTime) revert Staking__StillLocked();
        _updateGlobal();
        _attributeFirst(user_);      // LOSS-FIRST: its own loss precedes what the sweep pays
        _autoMaintain(msg.sender);   // LOSS-FIRST; its lock window may already have normalised `user_`
        if (u.lockDays != 0) this.lockStep(user_, msg.sender);
    }

    /// @notice Batch form of `pokeExpiredLock`. Entries that are not (or no longer) expired are
    ///         SKIPPED rather than reverting, so a keeper's batch can never be griefed into failing
    ///         by one address somebody else normalised first, duplicates are harmless, and a
    ///         position the token refuses to pay costs the batch that entry and nothing more.
    ///         Reverts only if NOTHING in the list was actionable, so a no-op batch cannot be
    ///         passed off as maintenance. The list is caller-supplied and caller-funded, so its
    ///         length needs no protocol-side bound — the block gas limit is the bound, and it can
    ///         only ever cost the caller.
    /// @param users_ candidate positions; entries that are not expired are skipped
    function pokeExpiredLocks(address[] calldata users_) external nonReentrant whenNotEmergency conserves {
        _updateGlobal();
        // LOSS-FIRST: every named position's own loss is booked before the batch pays any of them.
        for (uint256 i = 0; i < users_.length; ) { _attributeFirst(users_[i]); unchecked { ++i; } }
        // Deliberately NOT `_autoMaintain`. The caller normalises expired commitments explicitly
        // and BY NAME below, so re-running the rotating LOCK window on top of that is pure
        // duplicated work — measured at 246,261 gas, 83% of this call, against 49,060 of actual
        // work. The SOLVENCY window is kept: it is unrelated to what the caller does, and it
        // is the part the protocol genuinely needs every transaction to carry. It runs FIRST
        // (LOSS-FIRST, see `_autoMaintain`): the losses it books precede the settles below.
        //
        // This is not a weakening. The passive lock sweep costs O(S / budget) transactions to
        // reach a given position (see test/SweepLatency.t.sol), and the escape hatch from that
        // latency only helps if it is cheap enough to be used. Charging 5x to duplicate the slow
        // path was a disincentive to the exact behaviour the protocol wants.
        if (!paused() && !emergencyMode) {
            uint256 b = _maintBudget();
            if (b != 0) {
                _attributeFirst(msg.sender);   // LOSS-FIRST: the caller's own loss precedes the bonus it is paid
                _sweepBorrowers(msg.sender, b);
            }
        }
        uint256 swept;
        for (uint256 i = 0; i < users_.length; ) {
            UserInfo storage w = _users[users_[i]];
            if (w.lockDays > 0 && block.timestamp >= w.unlockTime) {
                try this.lockStep(users_[i], msg.sender) { unchecked { ++swept; } } catch {}
            }
            unchecked { ++i; }
        }
        if (swept == 0) revert Staking__NoLock();
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  LIQUIDATION — permissionless, keeper-incentivised, no global iteration
    // ════════════════════════════════════════════════════════════════════════════════════
    /// @notice Liquidate `user_` when its debt is ≥ LIQ_THRESHOLD % of its stake, measured after
    ///         accruing its interest. Its pending rewards are paid out (or deferred, when the loss
    ///         this liquidation books leaves the pot short: EMIS-DEFER), its debt is cleared,
    ///         debt + LIQ_BONUS_BPS is seized from its stake (capped at the stake), the bonus goes
    ///         to the caller and any leftover stays staked for the owner. Debt the stake cannot
    ///         cover is taken from `protocolReserve` first and only the rest is booked as
    ///         `totalBadDebt`.
    ///         Self-liquidation closes the position but pays no bonus.
    /// @param user_ the position to liquidate
    function liquidate(address user_)
        external nonReentrant whenNotPaused whenNotEmergency conserves
    {
        _updateGlobal();
        _attributeFirst(msg.sender);   // LOSS-FIRST: the caller's own loss precedes the bonus it is paid
        _accrueInterestFor(user_);
        if (!_isLiquidatable(_users[user_])) revert Staking__NotLiquidatable();
        uint256 bonus = _executeLiquidation(user_, msg.sender);
        if (bonus > 0) {
            // A self-liquidation returns bonus == 0: `_executeLiquidation` keeps it in the reserve.
            _payAtPar(msg.sender, bonus);
        }
    }

    function _executeLiquidation(address user_, address keeper_) internal returns (uint256 keeperBonus) {
        UserInfo storage u = _users[user_];
        uint256 stake = u.staked;
        uint256 debt  = u.debt;

        // Settle the earned emission before zeroing, against the pot AFTER the loss this
        // liquidation books below: the settle reads the uncovered part of `debt − stake` (a
        // bad-debt seizure pays no bonus, so the reserve is untouched until then).
        _settlePendingRewards(user_);
        _settlePendingPureYield(user_);

        uint256 bonus  = ML.mulDiv(debt, LIQ_BONUS_BPS, 10_000);
        uint256 seized = debt + bonus;
        seized = _min(seized, stake);

        uint256 leftover = _sub0(stake, seized);
        keeperBonus      = _sub0(seized, debt);   // surplus -> keeper (conservation-consistent)
        // The bonus pays a third party for closing someone else's position. A borrower closing
        // its own would be paid LIQ_BONUS_BPS of its debt out of its own seized collateral,
        // turning the penalty into a refund. Self-liquidation still closes the position, but the
        // bonus stays in the protocol: Δ(totalStaked + protocolReserve) = −seized + bonus = −debt
        // = ΔtotalDebt, with the balance untouched, so the identity holds. Decided HERE, before
        // the event, so `Liquidated.keeperBonus` reports what the caller is actually paid (0).
        // R1-02: nor is a bonus paid at par into a hard breach; it stays in the reserve, as the
        // self-liquidation's does. Read before the book writes below, which leave it unchanged.
        if (keeper_ == user_ || _hardBreach()) { protocolReserve += keeperBonus; keeperBonus = 0; }

        uint256 badDebt  = _sub0(debt, stake);
        uint256 covered  = 0;
        if (badDebt > 0 && protocolReserve > 0) {
            covered = badDebt > protocolReserve ? protocolReserve : badDebt;
            protocolReserve -= covered;
        }
        uint256 uncovered = badDebt - covered;

        // saturating — see the note in `withdraw` (channel asymmetry, 2026-08-19)
        _debitStaked(seized);   // (seized - bonus == debt) offsets the borrow
        totalDebt   -= debt;
        u.debt   = 0;
        u.staked = leftover;
        _removeBorrower(user_);

        if (leftover == 0) {
            _applyBoost(u, 0, 0);
            _removeLocker(user_);
            delete _users[user_];
        } else {
            u.depositBlock = uint64(block.number);   // debt now 0 -> becomes a pure staker
            // The survivor keeps its lock and its registry entry: it is now a PURE staker, exactly
            // the class `_borrowers` can no longer see, so `_lockers` is what keeps its weight
            // honest from here on.
            _resync(user_);
        }

        if (badDebt > 0 && uncovered > 0) { unchecked { totalBadDebt += uncovered; } }
        unchecked { ++totalLiquidations; }
        emit Liquidated(user_, keeper_, seized, debt, keeperBonus, leftover, uncovered);
    }

    function _isLiquidatable(UserInfo storage u) internal view returns (bool) {
        if (u.debt == 0)   return false;
        if (u.staked == 0) return true;
        return u.debt * 100 >= u.staked * LIQ_THRESHOLD;
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  AUTONOMOUS MAINTENANCE — self-driving, gas-bounded, keeper-incentivised
    // ════════════════════════════════════════════════════════════════════════════════════

    /// @notice How many entries of a registry of size `len` the NEXT user tx will opportunistically
    ///         scan. Self-sizes with backlog pressure — more tracked entries OR more time since the
    ///         last sweep widen the window — but is hard-capped at MAINT_MAX_SCAN so per-tx gas is
    ///         always bounded. No admin, no governance: the schedule is a pure function of on-chain
    ///         state. Both maintenance windows (borrowers and lockers) are sized by this one rule.
    function _windowBudget(uint256 len) internal view returns (uint256 c) {
        if (len == 0) return 0;
        c = MAINT_BASE + len / MAINT_DENSITY;
        uint256 last = lastMaintTime;
        if (last != 0 && block.timestamp > last) {
            c += (block.timestamp - last) / MAINT_GAP_UNIT;
        }
        c = _min(c, MAINT_MAX_SCAN);
        c = _min(c, len);
    }
    function _maintBudget() internal view returns (uint256) { return _windowBudget(_borrowers.length); }
    function _lockBudget()  internal view returns (uint256) { return _windowBudget(_lockers.length); }

    /// @notice The autonomous engine. Carried by EVERY ordinary user transaction. Walks a
    ///         rotating window of borrowers from a persistent cursor: liquidates any underwater
    ///         position (surplus -> the gas-payer) and keeps every other scanned position's
    ///         interest, lock-expiry and boost weight fresh. A position the window has not reached
    ///         still weighs what its last resync recorded until it is reached, touched or poked
    ///         (docs/KNOWN_ISSUES.md); its own settle pays the live weight either way.
    ///
    ///         SAFETY — disabled while paused or in emergency, so a borrower who cannot act can
    ///         NEVER be liquidated by someone else's transaction. Bounded by `_maintBudget`, so
    ///         per-tx gas is bounded regardless of how many borrowers exist.
    ///
    ///         LOSS-FIRST — each entry runs it right after `_updateGlobal`, BEFORE its own breach
    ///         read and its own settles. The sweep books other positions' losses (attribution,
    ///         seizure); run last, it booked them after the caller had been paid at par out of a
    ///         pot that the same transaction then left short. The caller is never seized by it
    ///         (the borrower window skips the beneficiary); the lock window may normalise the
    ///         caller's own elapsed lock, the same state its own `_processLockExpiry` writes.
    ///         Inside the sweep the same order holds: the caller's own interest is attributed
    ///         first, the borrower window credits what it settles, and the lock window acts only
    ///         where its settle books no loss. The keeper bonus is the residue (KNOWN_ISSUES.md).
    function _autoMaintain(address beneficiary) internal {
        if (paused() || emergencyMode) return;
        uint256 bBudget = _maintBudget();
        uint256 lBudget = _lockBudget();
        if (bBudget == 0 && lBudget == 0) return;
        _attributeFirst(beneficiary);
        _sweepBorrowers(beneficiary, bBudget);
        _sweepExpiredLocks(beneficiary, lBudget);
        lastMaintTime = block.timestamp;
    }

    /// @dev LOSS-FIRST for a position the transaction names (its caller, a poked position): its
    ///      own uncollectible interest is booked before the sweep or the batch pays anyone at par.
    ///      A debt-free position books none and is not touched.
    function _attributeFirst(address who) internal {
        if (_users[who].debt != 0) _attribute(who);
    }

    /// @dev EQUITY-FRESH. An attribution lowers `staked`, so it refreshes the position's
    ///      positive-equity summand in the same step: weights unchanged, no checkpoint, nothing
    ///      unsettled repriced (a `_resync` here would rebase the reward debts). The one body behind
    ///      `syncEquity` and `_attributeFirst`, whose position no later step of the transaction is
    ///      bound to reach: the borrower window skips the caller, a batch skips a lock still
    ///      running, a pause carries no window, a refused `lockStep` rolls its own resync back.
    function _attribute(address user_) internal {
        _accrueInterestFor(user_);
        UserInfo storage u = _users[user_];
        _applyBoost(u, u.trackedBoostedEffective, u.trackedBoostedPure);
    }

    /// @dev Window 1 — solvency. Rotating scan of the borrower registry: liquidate anything
    ///      underwater (surplus to the gas-payer), otherwise fully poke the position.
    function _sweepBorrowers(address beneficiary, uint256 budget) internal {
        for (uint256 n = 0; n < budget; ) {
            uint256 len = _borrowers.length;
            if (len == 0) break;
            uint256 idx = _maintCursor % len;
            address who = _borrowers[idx];

            if (who == beneficiary) { unchecked { ++_maintCursor; ++n; } continue; }

            // Self-external call so a single poisoned position can NEVER revert the innocent
            // user's carrying transaction. If BZPX were ever a token that refuses to pay a
            // particular address (e.g. a blacklist) the settle/liquidation transfer to `who`
            // would revert; here that step is rolled back atomically and skipped, the cursor
            // advances so the sweep never stalls, and the user's own action still succeeds.
            // `maintStep` manages the cursor on its own success paths (held on a liquidation
            // swap-pop, advanced on a poke); only the failure path advances it here.
            try this.maintStep(who, beneficiary) {
            } catch {
                unchecked { ++_maintCursor; }
            }
            unchecked { ++n; }
        }
    }

    /// @dev Window 2 — YIELD FAIRNESS. Rotating scan of the locker registry, which is the ONLY
    ///      window that can see a debt-free position. Any entry whose commitment has elapsed is
    ///      normalised on the spot: rewards settled at the weight they were actually earned at,
    ///      then the boost released from the global denominators and the entry de-registered.
    ///      This is what stops an idle expired staker from silently drawing an oversized share of
    ///      every ongoing emission and interest distribution.
    ///
    ///      Three cursor disciplines, and none of them can stall the rotation:
    ///        • a normalised position is swap-popped out, so the cursor HOLDS (a new address now
    ///          occupies the slot) and the array is strictly shorter;
    ///        • a stale entry (lock already cleared elsewhere) is pruned the same way — the
    ///          registry is self-healing and can never accumulate dead weight;
    ///        • a still-locked entry, a lapsed borrower not yet attributed in this transaction, or
    ///          a position the token refuses to pay is simply rotated past.
    ///      TERMINATION. Every iteration either advances the cursor (consuming probe budget) or
    ///      shortens the array (consuming action budget), so the loop runs at most
    ///      `probes + MAINT_MAX_LOCK_ACTIONS` times — no branch can spin.
    function _sweepExpiredLocks(address beneficiary, uint256 probes) internal {
        uint256 acted;
        for (uint256 n = 0; n < probes && acted < MAINT_MAX_LOCK_ACTIONS; ) {
            uint256 len = _lockers.length;
            if (len == 0) break;
            uint256 idx = _lockCursor % len;
            address who = _lockers[idx];
            UserInfo storage w = _users[who];

            if (w.lockDays == 0) {
                _removeLocker(who);                                  // prune; cursor holds
                unchecked { ++acted; }
            // NO self-exclusion here, deliberately. The borrower window excludes the beneficiary
            // because liquidating your own position would pay you the keeper bonus. Normalising
            // your own elapsed commitment pays nothing — it only releases weight you are no longer
            // entitled to — so excluding the beneficiary here would let a position survive its own
            // maintenance traffic indefinitely and keep drawing an oversized share.
            // LOSS-FIRST: it acts only where its settle books no loss, a debt-free position or one
            // attributed in this transaction; another lapsed borrower is rotated past, and window
            // 1's poke or its own transaction normalises it.
            } else if (block.timestamp >= w.unlockTime && (w.debt == 0 || w.interestIndex == accInterestPerDebt)) {
                try this.lockStep(who, beneficiary) {                // removes `who`; cursor holds
                    unchecked { ++acted; }
                } catch {
                    unchecked { ++_lockCursor; ++n; }                // poisoned position -> skip
                }
            } else {
                unchecked { ++_lockCursor; ++n; }                    // still committed -> rotate on
            }
        }
    }

    /// @notice One maintenance step on a single borrower. ONLY callable by the contract itself
    ///         (from `_autoMaintain`), so it is not a public entry-point and carries no
    ///         nonReentrant of its own — it runs inside the carrying tx's reentrancy lock, while
    ///         any re-entry attempt by `who`'s token hook into a public function still hits that
    ///         lock and reverts. Being external lets `_autoMaintain` wrap it in try/catch and
    ///         isolate a single failing position without aborting the user's transaction.
    /// @param who         the borrower under the cursor
    /// @param beneficiary the gas-payer, who receives any liquidation bonus
    function maintStep(address who, address beneficiary) external {
        if (msg.sender != address(this)) revert Staking__NotSelf();

        _accrueInterestFor(who);
        if (_isLiquidatable(_users[who])) {
            uint256 bonus = _executeLiquidation(who, beneficiary);   // swap-pop removes `who` into idx
            if (bonus > 0) _payAtPar(beneficiary, bonus);
            emit MaintenanceSwept(beneficiary, who, bonus);
            unchecked { ++totalAutoLiquidations; }
            // cursor intentionally NOT advanced: the swapped-in borrower now occupies idx
        } else {
            // Full poke — identical to `who` touching their own position, so their reward
            // weight (tracked boost) never goes stale relative to their accrued stake. Its
            // settle credits instead of paying (LOSS-FIRST, `_settlePendingRewards`).
            _settlePendingRewards(who);
            _settlePendingPureYield(who);
            _resync(who);
            unchecked { ++_maintCursor; }
        }
    }

    /// @notice One lock-normalisation step on a single expired position. ONLY callable by the
    ///         contract itself (from `_sweepExpiredLocks`), for exactly the same reasons as
    ///         `maintStep`: it runs inside the carrying transaction's reentrancy lock, and being
    ///         external is what lets the sweep wrap it in try/catch so one position the token
    ///         refuses to pay cannot abort an innocent user's transaction.
    ///
    ///         It re-checks expiry itself rather than trusting the caller, so it is safe under any
    ///         future call ordering, and it is guaranteed to de-register `who` on success — which
    ///         is what makes the cursor-holds discipline in the sweep terminate.
    /// @param who         the expired position to normalise
    /// @param beneficiary the caller credited in `LockSwept` (normalisation pays nothing)
    function lockStep(address who, address beneficiary) external {
        if (msg.sender != address(this)) revert Staking__NotSelf();
        UserInfo storage u = _users[who];
        if (u.lockDays == 0)                revert Staking__NoLock();
        if (block.timestamp < u.unlockTime) revert Staking__StillLocked();

        // Settle FIRST, at the weight each part of the window was earned at: the boost up to
        // `unlockTime`, 1.00x after it (`_postUnlockAtBase`, the excess back to the reserves).
        // Then the weight itself is re-priced for the future.
        _settlePendingRewards(who);
        _settlePendingPureYield(who);

        uint256 relBE = u.trackedBoostedEffective;
        uint256 relBP = u.trackedBoostedPure;
        _resync(who);   // clears the lock, de-registers `who`, releases the excess weight
        unchecked { ++totalLockSweeps; }
        emit LockSwept(beneficiary, who,
            _sub0(relBE, u.trackedBoostedEffective),
            _sub0(relBP, u.trackedBoostedPure));
    }

    // ── Borrower registry: enables both autonomous maintenance and on-chain keeper discovery ──
    function _addBorrower(address who) internal {
        if (_borrowerIdx[who] == 0) { _borrowers.push(who); _borrowerIdx[who] = _borrowers.length; }
    }
    function _removeBorrower(address who) internal {
        uint256 idx = _borrowerIdx[who];
        if (idx == 0) return;
        uint256 len = _borrowers.length;
        if (idx != len) {
            address moved = _borrowers[len - 1];
            _borrowers[idx - 1] = moved;
            _borrowerIdx[moved] = idx;
        }
        _borrowers.pop();
        _borrowerIdx[who] = 0;
    }

    // ── Locker registry: the window that can see DEBT-FREE positions ─────────────────────────
    //  `_borrowers` is, by construction, blind to a pure staker (debt == 0) — which is precisely
    //  the class whose expired lock would otherwise never be normalised without the user acting.
    //  This registry closes that gap; it holds every position with a live commitment, and an entry
    //  is destroyed the moment `_processLockExpiry` clears the lock (from ANY path: the user's own
    //  transaction, a keeper poke, the borrower sweep, or the locker sweep).
    function _addLocker(address who) internal {
        if (_lockerIdx[who] == 0) { _lockers.push(who); _lockerIdx[who] = _lockers.length; }
    }
    function _removeLocker(address who) internal {
        uint256 idx = _lockerIdx[who];
        if (idx == 0) return;
        uint256 len = _lockers.length;
        if (idx != len) {
            address moved = _lockers[len - 1];
            _lockers[idx - 1] = moved;
            _lockerIdx[moved] = idx;
        }
        _lockers.pop();
        _lockerIdx[who] = 0;
    }

    /// @notice Number of positions with open debt (the borrower registry).
    /// @return registry length
    function activeBorrowerCount() external view returns (uint256) { return _borrowers.length; }
    /// @notice True if `who` is in the borrower registry.
    /// @param who any address
    /// @return true while `who` has open debt on record
    function isTrackedBorrower(address who) external view returns (bool) { return _borrowerIdx[who] != 0; }
    /// @notice Borrowers the next transaction's sweep will scan (`_windowBudget`).
    /// @return borrower entries to scan
    function maintenanceBudget() external view returns (uint256) { return _maintBudget(); }
    /// @notice Positions in the locker registry: live locks plus expired ones not yet swept.
    /// @return registry length
    function activeLockerCount() external view returns (uint256) { return _lockers.length; }
    /// @notice True if `who` is in the locker registry.
    /// @param who any address
    /// @return true while `who` is registered (live lock, or expired and not yet swept)
    function isTrackedLocker(address who) external view returns (bool) { return _lockerIdx[who] != 0; }
    /// @notice Locker entries the next transaction's sweep will probe (`_windowBudget`).
    /// @return locker entries to probe
    function lockSweepBudget() external view returns (uint256) { return _lockBudget(); }
    /// @notice One page of the locker registry.
    /// @param  offset first registry index
    /// @param  limit  page size
    /// @return out    the addresses in the page
    /// @return total  size of the whole registry
    function getLockers(uint256 offset, uint256 limit)
        external view returns (address[] memory out, uint256 total)
    {
        uint256 end;
        (end, total) = _lockerPage(offset, limit);
        out = new address[](end - offset);
        for (uint256 i = offset; i < end; ) { out[i - offset] = _lockers[i]; unchecked { ++i; } }
    }

    /// @dev The one page of the locker registry, walked by both readers (`getLockers` above,
    ///      `expiredLockScan` below): entries [offset, end) and the registry size, read from the
    ///      registry itself. A page that starts at or past the end, or has `limit` 0, is empty
    ///      (end == offset); no overflow for limit = max.
    function _lockerPage(uint256 offset, uint256 limit) internal view returns (uint256 end, uint256 total) {
        total = _lockers.length;
        end = offset < total ? offset + _min(limit, total - offset) : offset;
    }

    /// @notice Bounded scan of the locker registry for commitments that have elapsed but have not
    ///         been normalised yet — everything a keeper or monitor needs to quantify, and then
    ///         erase, the stale-boost backlog without any off-chain indexer.
    /// @param  offset  first registry index to inspect
    /// @param  limit   how many entries to inspect (page size; the array is unbounded, this is not)
    /// @return users   the expired-but-unswept positions found in the page — feed straight into
    ///                 `pokeExpiredLocks`
    /// @return excessBoostedEffective  emission weight those positions are still carrying ABOVE the
    ///                 1.00x baseline they are now entitled to
    /// @return excessBoostedPure       the same excess on the pure-yield (interest) denominator
    /// @return total   size of the whole registry, for paging
    function expiredLockScan(uint256 offset, uint256 limit)
        external view
        returns (address[] memory users, uint256 excessBoostedEffective, uint256 excessBoostedPure, uint256 total)
    {
        uint256 end;
        (end, total) = _lockerPage(offset, limit);
        address[] memory buf = new address[](end - offset);
        uint256 n;
        for (uint256 i = offset; i < end; ) {
            address who = _lockers[i];
            UserInfo storage u = _users[who];
            if (_lockElapsed(u)) {
                buf[n] = who;
                unchecked { ++n; }
                // `_computeBoost` already prices the expired commitment at 1.00x, so the gap to the
                // still-tracked weight IS the excess still sitting in the global denominators.
                (uint256 be, uint256 bp) = _computeBoost(u);
                if (u.trackedBoostedEffective > be) excessBoostedEffective += u.trackedBoostedEffective - be;
                if (u.trackedBoostedPure      > bp) excessBoostedPure      += u.trackedBoostedPure      - bp;
            }
            unchecked { ++i; }
        }
        users = new address[](n);
        for (uint256 i = 0; i < n; ) { users[i] = buf[i]; unchecked { ++i; } }
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  EMISSION ACCUMULATOR — deterministic (empty intervals advance the clock)
    // ════════════════════════════════════════════════════════════════════════════════════
    function _updateGlobal() internal {
        // Both accumulators advance on the same clock, and this runs first in every entry point,
        // so no settle or checkpoint can ever observe a half-advanced book.
        _updateInterestIndex();
        uint256 tbe = totalBoostedEffective;
        // Emission freezes for the emergency like interest (3326): nobody can touch a weight in
        // the halt, so a lapsed lock would keep earning at its old multiplier. The clock slides.
        if (tbe == 0 || emergencyMode) { lastRewardTime = block.timestamp; return; }   // no backlog capture
        uint256 t       = block.timestamp < emissionEnd ? block.timestamp : emissionEnd;
        if (t <= lastRewardTime) return;
        // The window's scheduled emission is the DELTA of the closed-form curve. `_emittedAt` is
        // monotone non-decreasing, so this can never underflow, and every property the linear
        // schedule had (deterministic, pure function of time, skipped windows stay in reserve)
        // carries over unchanged — only the curve's shape moved from flat to base + halving bonus.
        uint256 reward  = _windowReward(t, tbe);
        if (reward == 0) { lastRewardTime = block.timestamp; return; }
        accRewardPerShare      += ML.mulDiv(reward, WAD, tbe);
        rewardReserve          -= reward;
        totalRewardDistributed += reward;
        lastRewardTime          = block.timestamp;
    }

    /// @dev SINGLE SOURCE for the emission the window since `lastRewardTime` releases at weight
    ///      `tbe`: the closed-form delta, damped below MIN_EMISSION_WEIGHT, capped by the reserve.
    ///      Execution (`_updateGlobal`) and the quote (`_pendingReward`) both read it, so the quote
    ///      is the payment.
    function _windowReward(uint256 t, uint256 tbe) internal view returns (uint256 reward) {
        reward = _emittedAt(t) - _emittedAt(lastRewardTime);
        if (tbe < MIN_EMISSION_WEIGHT) reward = ML.mulDiv(reward, tbe, MIN_EMISSION_WEIGHT);
        reward = _min(reward, rewardReserve);
    }

    /// @dev Cumulative scheduled emission at time `x` — linear base + halving bonus, in closed
    ///      form (see the constants block). O(1): one division, two shifts, three multiplications.
    ///      Strictly increasing inside the programme: within a period it grows linearly at
    ///      `RB + (R0 >> p)`. At each 2-year turn the remainder the floored bonus rate left
    ///      behind (3,264,000 / 1,632,000 / 32,352,000 wei) is folded into the `S − (S >> p)`
    ///      term, a jump UP that keeps the bonus on the exact geometric series. The close folds
    ///      the last bonus remainder (47,712,000 wei) and the floored base's (43,776,000 wei),
    ///      so it reads exactly BASE_REWARDS + S − (S >> EMISSION_PERIODS) = TOTAL_REWARDS. The
    ///      clamp is the closed form at p = EMISSION_PERIODS with the whole base, not the
    ///      budget, so it cannot step the curve down.
    ///      `unchecked` is safe: dt < EMISSION_LENGTH (< 2.6e8 s), so RB·dt < BASE_REWARDS (9e25),
    ///      (R0 >> p)·(dt − p·PERIOD) ≤ R0·PERIOD ≤ S / 2 (2.4e25) and S − (S >> p) ≤ S (4.8e25):
    ///      the sum is < 1.7e26 < 2^88. `p·PERIOD ≤ dt` and `S >> p ≤ S`, so nothing underflows.
    function _emittedAt(uint256 x) internal view returns (uint256) {
        if (x <= emissionStart) return 0;
        if (x >= emissionEnd)   return BASE_REWARDS + HALVING_SERIES - (HALVING_SERIES >> EMISSION_PERIODS);
        unchecked {
            uint256 dt = x - emissionStart;
            uint256 p  = dt / HALVING_PERIOD;                     // 0..3 here, 4 is the clamp above
            return BASE_REWARD_PER_SEC * dt
                 + (HALVING_SERIES - (HALVING_SERIES >> p))
                 + (BONUS_REWARD_PER_SEC >> p) * (dt - p * HALVING_PERIOD);
        }
    }

    /// @notice Cumulative emission the schedule has released up to `timestamp` — the O(1)
    ///         closed form (linear base + halving bonus), exposed so anyone can verify the whole curve
    ///         on-chain for free (same ethos as `solvency()` / `collateralRatio()`).
    /// @param  timestamp any time; before the start it reads 0, after the close the final total
    /// @return cumulative scheduled emission in wei of BZPX (not what was actually paid)
    function emittedAt(uint256 timestamp) external view returns (uint256) {
        return _emittedAt(timestamp);
    }

    /// @notice The emission rate in force right now: `RB + (R0 >> p)` inside the programme, 0
    ///         after the close. The bonus halves at every 2-year turn (each period's total
    ///         exactly, its per-second rate floored); the base does not.
    /// @return wei of BZPX per second, before the MIN_EMISSION_WEIGHT throttle
    function currentRewardPerSec() public view returns (uint256) {
        if (block.timestamp >= emissionEnd) return 0;
        return BASE_REWARD_PER_SEC + (BONUS_REWARD_PER_SEC >> ((block.timestamp - emissionStart) / HALVING_PERIOD));
    }

    // ── settle (CEI: count, write debt, then pay) ─────────────────────────────────────────
    /// @dev Attributes the position's interest FIRST, so the breach read below sees the shortfall
    ///      that attribution books; a settle read before it paid at par out of the pot the same
    ///      transaction then left short. A no-op where the caller already attributed.
    function _settlePendingRewards(address user_) internal {
        _accrueInterestFor(user_);
        UserInfo storage u = _users[user_];
        uint256 due = _rewardDeferred[user_] + _settleEmission(u);
        if (due == 0) return;
        // EMIS-DEFER. Same rule as `claimRewards` and PURE-UNCOLL: no emission leaves at par while
        // the pot cannot cover every claim. Unlike pure yield, this settle sits under doors that
        // must stay open in a breach (`repay` de-risks a position; `liquidate` books the loss), so
        // it defers instead of reverting: the slice moves out of the accumulator into the
        // position's credit, which a `_resync` cannot reprice, and the first settle after the
        // breach clears pays it. Nothing is counted as paid, so `_owed()` still carries it.
        // `_hardBreach()` with the position's OWN loss on the owed side: the part of its debt its
        // stake and the reserve cannot cover, which its liquidation books as bad debt (in this
        // transaction, from `_executeLiquidation` or a maintenance sweep, or in a later one). A
        // loss raises `_owed()` by its uncovered part and leaves the balance where it is.
        // LOSS-FIRST inside the borrower window (`maintStep`): a later step of the same window can
        // still book a loss this read cannot see, so every position the window settles is
        // credited, never paid; its next own settle pays it.
        if (msg.sig == this.maintStep.selector || _balance() + CONSERVATION_DUST
            < _owed() + _sub0(_sub0(u.debt, u.staked), protocolReserve)) {
            _rewardDeferred[user_] = due; return;
        }
        _rewardDeferred[user_] = 0;
        totalRewardsPaid += due;
        emit RewardClaimed(user_, due);
        _payAtPar(user_, due);
    }

    /// @dev P1-C. What a settle PAYS of an accrued emission window: the window at the weight the
    ///      position's live equity commands under its tracked lock, not the weight of its last
    ///      resync. Interest is attributed lazily, so between touches the tracked weight is stale
    ///      high by the interest charged; the share of the window it implies was never earned.
    ///      live <= tracked by derivation: between resyncs only interest moves `staked` (down);
    ///      `debt` and `lockDays` move only in a transaction that settles first and resyncs after,
    ///      so `boostByDays(u.lockDays)` is the boost the tracked weight was built with. A lock that
    ///      lapsed inside the window is paid at that boost only up to `unlockTime` and at 1.00x
    ///      after it (`_postUnlockAtBase`, LOCK-STALE). `s` is the post-interest stake:
    ///      attributed in the settle, projected in the view, so the quote is the payment.
    function _atLiveWeight(UserInfo storage u, uint256 s, uint256 earned) internal view returns (uint256) {
        uint256 eq = _sub0(s, u.debt);
        return _postUnlockAtBase(earned, ML.mulDiv(eq, boostByDays(u.lockDays), BOOST_BASE), eq,
            u.trackedBoostedEffective,
            _emittedAt(u.checkpointTime), _emittedAt(u.unlockTime), _emittedAt(_flowEnd()));
    }

    /// @dev LOCK-STALE. A tracked weight built on a lock that has since lapsed earned its boost
    ///      only up to `unlockTime`; from there on the position was liquid, so it earned at 1.00x.
    ///      Pays `amount` (accrued at weight `tracked`) at weight `w` up to the unlock and at the
    ///      1.00x weight `base` after it: amount * (w (xu - x0) + base (x1 - xu)) / (tracked
    ///      (x1 - x0)), one rounding, in the paid amount. `x` is a clock monotone in time on which
    ///      the window's flow is linear when the denominator does not move: the closed-form curve
    ///      `_emittedAt` for emission, time for pure yield (interest has no closed form). `x0`
    ///      reads it at the last checkpoint, `xu` at the unlock, `x1` where the flow stops
    ///      (`_flowEnd`). A lock still running at the checkpoint (it would have been cleared there
    ///      otherwise) gives x0 <= xu; the clamp makes the helper total: no unlock inside the
    ///      window (xu >= x1, an empty window included) pays `w`, and a position without a lock
    ///      has w == base. w <= tracked, so nothing is paid above `amount`. The split assumes the
    ///      flow followed the clock inside the window; the settle is O(1) and stores no history,
    ///      so a denominator that moved, a reserve that ran dry or an emergency gap inside the
    ///      window is the residue (KNOWN_ISSUES.md).
    function _postUnlockAtBase(uint256 amount, uint256 w, uint256 base, uint256 tracked,
                               uint256 x0, uint256 xu, uint256 x1) internal pure returns (uint256) {
        if (xu < x0) xu = x0;
        if (xu >= x1) return ML.mulDiv(amount, w, tracked);
        return ML.mulDiv(amount, w * (xu - x0) + base * (x1 - xu), tracked * (x1 - x0));
    }

    /// @dev Where both reward flows stop: now, or the trip while an emergency freezes them, so a
    ///      quote read in the halt splits the window the accumulators actually integrated.
    function _flowEnd() internal view returns (uint256) {
        return emergencyMode ? emergencyTrippedAt : block.timestamp;
    }

    /// @dev LOCK-STALE, pure channel. A pure position is debt-free, so its stake has not moved
    ///      since the resync that built `trackedBoostedPure`: that stake is its 1.00x weight.
    ///      Caller guarantees trackedBoostedPure > 0.
    function _pureAtLiveWeight(UserInfo storage u, uint256 due) internal view returns (uint256) {
        uint256 bp = u.trackedBoostedPure;
        return _postUnlockAtBase(due, bp, u.staked, bp, u.checkpointTime, u.unlockTime, _flowEnd());
    }

    function _settlePendingPureYield(address user_) internal {
        UserInfo storage u = _users[user_];
        (uint256 due, bool window) = _settlePure(u);
        if (!window) return;
        // PURE-UNCOLL. Pure yield is credited when interest accrues, before `_accrueInterestFor`
        // learns how much of it a borrower can actually pay; an uncollectible shortfall the
        // reserve cannot cover lands in `totalBadDebt` and reads as a breach. From then on no
        // pure yield leaves at par, in any transaction, the one that booked the loss included.
        // It is CREDITED instead of reverting (W2-R1), exactly as EMIS-DEFER: the slice moves to
        // `_rewardDeferred` (unpaid, so `_owed()` still carries it) and the first settle after
        // the breach clears pays it, so the doors that resync a lock stay open in a breach.
        if (_hardBreach()) { _rewardDeferred[user_] += due; return; }
        totalRewardsPaid += due;
        emit PureYieldClaimed(user_, due);
        _payAtPar(user_, due);
    }

    // ── interest ──────────────────────────────────────────────────────────────────────────

    /// @dev Stamp the elapsed slice with the rate that prevailed across it, then move the clock.
    ///      Moves no value and touches no balance, so it is conservation-neutral and safe to call
    ///      from anywhere. It MUST be called before any write to `totalDebt` or `totalStaked`:
    ///      those are the only inputs to `_interestRate()`, so calling it first is what guarantees
    ///      the rate being stamped is the one that was actually in force for the whole slice.
    ///
    ///      Without this, a whole elapsed backlog would be priced at whatever the rate happened to
    ///      be at the instant somebody realised it — and since `borrow`, `repay` and `withdraw` all
    ///      move the rate before sweeping OTHER people's positions, the caller of a single
    ///      transaction could choose the rate at which months of somebody else's accrued interest
    ///      was charged against their collateral.
    ///      `mulDivSafe` throughout, deliberately. Utilisation is NOT bounded near the base of the
    ///      curve: the first borrow on a debt-free position already reaches 50%, and interest is
    ///      charged against collateral, so utilisation climbs on its own and can cross the 80%
    ///      kink into the steep branch. The rate can therefore become very large, and this path
    ///      sits underneath `deposit`, `borrow`, `repay`, `claim` and the maintenance sweep — it
    ///      must degrade to charging nothing rather than revert, or those entry points would
    ///      freeze exactly when the protocol is already under stress. This mirrors the saturating
    ///      arithmetic the per-user charge has always used.
    function _updateInterestIndex() internal {
        // Freeze the interest clock for the duration of an emergency. Interest is charged up to the
        // trip (tripBreaker/declareEmergency call this once, before setting the flag), then the clock
        // slides with wall time while charging nothing: borrowers cannot `repay` under emergency
        // (whenNotEmergency), so accruing across that window would bill a debt they are forbidden to
        // reduce, and would erode the haircut base while exits are in flight, leaking interest slices
        // into reward accounting the exiters forfeit. The slide keeps `cancelEmergency` resume-safe —
        // no retroactive lump on the first post-resume accrual.
        if (emergencyMode) { lastInterestTime = block.timestamp; return; }
        uint256 elapsed = block.timestamp - lastInterestTime;
        if (elapsed == 0) return;
        lastInterestTime = block.timestamp;
        uint256 debtNow = totalDebt;
        if (debtNow == 0) return;

        (uint256 delta, uint256 slice) = _interestSlice(debtNow, elapsed);
        if (slice == 0) return;   // a non-zero slice implies a non-zero delta
        // Checked on purpose (a wrapped index would silently mis-price every position; ~1e32 away).
        accInterestPerDebt += delta;
        totalStaked -= slice;

        // The pure stakers' share: the slice net of the reserve cut, under the same damper the
        // emission channel applies in `_updateGlobal`, for the same reason and with the same
        // constant: a residual denominator must not let a dust position capture the whole flow.
        // Without it a single 1-token pure position took ~97% of the protocol's interest
        // (test/fix205/PureYieldDustDenominator.t.sol). With no pure position the damper reads 0.
        // The rest is not lost: `slice` already left `totalStaked`, so the reserve cut and the
        // undistributed remainder land in `protocolReserve`, exactly as all of it would with no
        // pure position at all, and share + (slice − share) == slice keeps the identity exact.
        uint256 tbp   = totalBoostedPure;
        uint256 share = _poolShare(slice, tbp);
        if (share > 0) {
            accPureYieldPerShare   += ML.mulDiv(share, WAD, tbp);
            totalRewardDistributed += share;
        }
        protocolReserve += slice - share;
        unchecked { totalInterestAccruedGlobal += slice; }
    }

    /// @dev SINGLE SOURCE for the slice of interest the book generates over `elapsed`, used by
    ///      execution (`_updateInterestIndex`) and by the `_pendingPure` quote, so the two cannot
    ///      round differently. Caller guarantees debtNow > 0.
    function _interestSlice(uint256 debtNow, uint256 elapsed) internal view returns (uint256 delta, uint256 slice) {
        // delta: interest per unit of debt over `elapsed`, WAD-scaled (annual bps → WAD fraction,
        // then × elapsed / year). Both steps floor; `mulDivSafe` returns 0 instead of reverting.
        delta = ML.mulDivSafe(ML.mulDivSafe(WAD, _interestRate(), 10_000), elapsed, SECONDS_PER_YEAR);
        // The slice of interest the whole book generated over `elapsed`, settled NOW against the
        // denominators that existed NOW. Distribution and collection move together, so the ledger
        // never claims more than it holds:
        //     Δowed = −slice + reserveCut + toPool = 0,   Δbalance = 0
        slice = ML.mulDivSafe(debtNow, delta, WAD);
        if (slice > totalStaked) {
            // C-03 index-clamp coupling. The clamp binds (terminal distress): the global can
            // only debit `totalStaked`, so reduce the per-debt index advance to match. Otherwise
            // per-user charges (computed off the full delta) sum to MORE than was debited and the
            // shortfall reconcile in _accrueInterestFor over-restores totalStaked into a phantom
            // that re-opens clamp headroom and is paid out as unbacked yield. When the clamp does
            // NOT bind (the healthy regime) delta is used UNCHANGED, so interest is bit-identical
            // to pre-fix (no rounding drift, existing assertions unaffected). Either way
            // Σ per-user charges == the global debit.
            delta = ML.mulDiv(totalStaked, WAD, debtNow);   // 0 on sub-unit rounding: charge nothing
            // Re-derive the global debit from the FLOORED delta. `delta` above rounds down, so
            // debiting the pre-floor `slice` (== totalStaked) would remove dust the index can
            // never attribute back to any position: totalStaked lands BELOW Σ u.staked and the
            // next checked `totalStaked -= seized` (liquidate) or `-= amount_` (withdraw) hits
            // a panic underflow — re-freezing liquidation in terminal distress, the exact DoS
            // LIQ-01 exists to remove. Recomputing makes the debit ⌊debtNow·δ/WAD⌋, the same
            // rounding contract the healthy branch has always had (global debit >= Σ per-user
            // ⌊dᵢ·δ/WAD⌋, equal in the single-borrower case), so the clamp binds without ever
            // pushing the global total under what positions still hold.
            slice = ML.mulDivSafe(debtNow, delta, WAD);
        }
    }

    /// @dev SINGLE SOURCE for the part of an interest slice the pure stakers receive: the slice net
    ///      of the reserve cut, damped (`_dampPure`; 0 when tbp == 0). Execution and the
    ///      `_pendingPure` quote both read it, so they cannot round differently.
    function _poolShare(uint256 slice, uint256 tbp) internal pure returns (uint256) {
        return _dampPure(slice - ML.mulDiv(slice, RESERVE_FACTOR_BPS, 10_000), tbp);
    }

    /// @dev Pure-yield damper shared by execution and every quote: below MIN_EMISSION_WEIGHT the
    ///      distributable amount scales by tbp / MIN_EMISSION_WEIGHT, exactly as emission does.
    function _dampPure(uint256 amount, uint256 tbp) internal pure returns (uint256) {
        return tbp < MIN_EMISSION_WEIGHT ? ML.mulDiv(amount, tbp, MIN_EMISSION_WEIGHT) : amount;
    }

    function _accrueInterestFor(address user_) internal {
        _updateInterestIndex();
        UserInfo storage u = _users[user_];
        // A debt-free position simply re-checkpoints: it must never inherit index growth that
        // accumulated while it owed nothing.
        if (u.debt == 0) { u.interestIndex = accInterestPerDebt; return; }
        uint256 idxDelta = accInterestPerDebt - u.interestIndex;
        u.interestIndex  = accInterestPerDebt;
        if (idxDelta == 0) return;

        uint256 interest = ML.mulDivSafe(u.debt, idxDelta, WAD);
        if (interest == 0) return;
        // Counted whole, before the clamp: the global side debited the whole slice too (3236).
        unchecked { _interestAttributed += interest; }

        if (interest > u.staked) {
            // C-03 fix (couple the clamps). _updateInterestIndex already debited the
            // GLOBAL totalStaked by this position's FULL interest and distributed it
            // (reserveCut + toPool), but only u.staked of it is actually collectible.
            // Add the uncollectible `shortfall` BACK to totalStaked so it again equals
            // Σ u.staked — restoring honest utilisation (no death-spiral overstatement),
            // an honest _owed()/isSolvent, an honest H-05 haircut denominator, and
            // closing the withdraw() checked-underflow freeze — and record it as
            // realised bad debt, because that interest was paid out to pure stakers /
            // the reserve yet never seized from anyone. Conserves-neutral under the
            // floor-free identity: +shortfall on the RHS (totalStaked) is matched by
            // +shortfall on the LHS (totalBadDebt). totalUncollectedInterest stays as
            // telemetry of the cumulative uncollectible interest.
            // The protocol reserve absorbs the loss first, exactly as `_executeLiquidation` and
            // `emergencyWithdraw` do for the same event; only the uncovered rest is recorded as
            // bad debt (−covered on the RHS, −covered on the LHS: still conserves-neutral).
            // An exit that already overdrew `totalStaked` took this shortfall's place: settle that
            // first, so the restore cannot leave a stake nobody holds (see `stakedOverdraw`).
            uint256 shortfall = interest - u.staked;
            uint256 covered = shortfall > protocolReserve ? protocolReserve : shortfall;
            protocolReserve -= covered;
            uint256 overdrawn = _min(shortfall, stakedOverdraw);
            stakedOverdraw -= overdrawn;
            unchecked {
                totalUncollectedInterest += shortfall;
                totalStaked              += shortfall - overdrawn;
                totalBadDebt             += shortfall - covered;
            }
            interest = u.staked;
        }
        // ATTRIBUTION ONLY. The global side — totalStaked, the reserve cut and the pure-staker
        // credit — was already settled by `_updateInterestIndex` at the moment the interest
        // economically accrued. Touching them again here would double-count.
        u.staked -= interest;
        emit InterestAccrued(user_, interest, u.staked);
    }

    // ── single-writer boost + checkpoint ──────────────────────────────────────────────────

    /// @dev The lock duration a position may actually be PAID for, evaluated against the clock
    ///      rather than against stored state. Boost is the premium for illiquidity: the instant
    ///      `block.timestamp >= unlockTime` the capital is withdrawable again, so the effective
    ///      commitment is 0 days (1.00x) — whatever `lockDays` still holds in storage and whether
    ///      or not anybody has gotten around to normalising the position yet. Every weight the
    ///      protocol WRITES is derived through here, so a resync can never re-price an expired
    ///      lock at its historical multiplier. Note the bound: the TRACKED weight
    ///      (`trackedBoostedEffective`, `trackedBoostedPure`) only moves on a resync (the
    ///      position's own action, `pokeExpiredLock`, or the lock sweep). Between `unlockTime`
    ///      and that resync the settle pays the position's post-unlock window at 1.00x
    ///      (`_postUnlockAtBase`), but its stale weight still sits in the global denominators and
    ///      dilutes everybody else's rate; the excess it implies returns to the reserves, not to
    ///      them. The permissionless poke and the sweep exist to bound that window.
    function _effectiveLockDays(UserInfo storage u) internal view returns (uint256) {
        if (u.lockDays == 0) return 0;
        return block.timestamp >= u.unlockTime ? 0 : uint256(u.lockDays);
    }

    /// @dev Units: `be` and `bp` are BZPX × boost / BOOST_BASE (boost in bps, floored), i.e.
    ///      stake-denominated weights; the emission weight uses net stake, the pure weight the full
    ///      stake of a debt-free position.
    function _computeBoost(UserInfo storage u) internal view returns (uint256 be, uint256 bp) {
        uint256 boost = boostByDays(_effectiveLockDays(u));
        uint256 effective = _effective(u);
        be = effective == 0 ? 0 : ML.mulDiv(effective, boost, BOOST_BASE);
        bp = (u.debt == 0 && u.staked > 0) ? ML.mulDiv(u.staked, boost, BOOST_BASE) : 0;
    }

    /// @dev Saturating subtraction. This shape appeared inline 15 times across the contract —
    ///      exit paths, liquidation, the solvency views — and each copy re-emitted the same
    ///      branch. One copy is cheaper and, more to the point, one copy cannot drift from
    ///      itself. `unchecked` is safe by construction, not by assumption: the taken branch
    ///      is guarded by `a > b`, so `a - b` provably cannot underflow, and the checked
    ///      subtraction Solidity would otherwise emit is dead weight on every one of them.
    function _sub0(uint256 a, uint256 b) internal pure returns (uint256) {
        unchecked { return a > b ? a - b : 0; }
    }

    /// @dev The one debit of `totalStaked` on an exit (withdraw, liquidation, emergency exit).
    ///      Saturating, as the exits always were, but what the floor cuts off is carried in
    ///      `stakedOverdraw` instead of dropped, so the conservation identity stays exact.
    function _debitStaked(uint256 x) internal {
        uint256 ts = totalStaked;
        if (x > ts) { stakedOverdraw += x - ts; x = ts; }
        totalStaked = ts - x;
    }

    /// @dev Upper clamp. The `if (x > cap) x = cap;` shape appeared inline 17 times; naming it
    ///      makes the intent (a ceiling, not a guard) legible at the call site.
    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    /// @dev THE sole writer of the boosted totals AND of totalPositiveEquity. Plain checked
    ///      subtraction: each global total is exactly the sum of all tracked contributions, so it
    ///      is always >= this user's tracked value; an underflow would signal drift and (correctly)
    ///      revert. CALLER CONTRACT: u.staked and u.debt are FINAL for this tx at the call site,
    ///      because the positive-equity summand is derived from them here — every equity-changing
    ///      path already resyncs through this writer before the tx ends, so the derived value is
    ///      exact over stored state. (emergencyWithdraw's kill path zeroes u.staked/u.debt before
    ///      its _applyBoost(u,0,0) precisely so this derivation releases, not resurrects, its equity.)
    function _applyBoost(UserInfo storage u, uint256 newBE, uint256 newBP) internal {
        totalBoostedEffective = totalBoostedEffective - u.trackedBoostedEffective + newBE;
        totalBoostedPure      = totalBoostedPure      - u.trackedBoostedPure      + newBP;
        uint256 newEq = _sub0(u.staked, u.debt);
        totalPositiveEquity   = totalPositiveEquity   - u.trackedEquity           + newEq;
        u.trackedBoostedEffective = newBE;
        u.trackedBoostedPure      = newBP;
        u.trackedEquity           = newEq;
    }

    /// @dev I7: the debts round UP, in the protocol's favour. A floored debt hands the position the
    ///      dropped fraction (< 1 wei) at every resync, and with a dust denominator the accumulator's
    ///      own floor leaves no cushion to absorb it, so the sum paid could pass the sum distributed
    ///      and the last exit came up short. Rounded up, each constant-weight segment pays
    ///      floor(w·A1) − ceil(w·A0) <= w·(A1 − A0), so Σ paid <= Σ distributed per window.
    function _checkpoint(UserInfo storage u) internal {
        u.rewardDebt     = _wadUp(u.trackedBoostedEffective, accRewardPerShare);
        u.pureYieldDebt  = _wadUp(u.trackedBoostedPure,      accPureYieldPerShare);
        u.checkpointTime = block.timestamp;
    }

    function _wadUp(uint256 a, uint256 b) internal pure returns (uint256) {
        return ML.mulDiv(a, b, WAD) + (mulmod(a, b, WAD) == 0 ? 0 : 1);
    }

    /// @dev Normalise an expired lock in storage, recompute boost from current state, apply via the
    ///      single writer, re-checkpoint. Folding `_processLockExpiry` in here is what keeps stored
    ///      state and tracked weight together: every write of a boost weight in this contract goes
    ///      through `_resync`, so a position this transaction touches never leaves it carrying a
    ///      weight derived from a commitment that has already elapsed. A position no transaction
    ///      touches keeps its weight until the sweep, a poke or its own transaction reaches it, and
    ///      its settle pays the part of a window after `unlockTime` at 1.00x (`_postUnlockAtBase`).
    ///
    ///      CALLER CONTRACT: `_settlePendingRewards` / `_settlePendingPureYield` MUST have run for
    ///      `user_` first — `_checkpoint` rebases the reward debts onto the new weight, so anything
    ///      still unsettled at that moment would be silently repriced.
    function _resync(address user_) internal {
        _processLockExpiry(user_);
        UserInfo storage u = _users[user_];
        (uint256 be, uint256 bp) = _computeBoost(u);
        _applyBoost(u, be, bp);
        _checkpoint(u);
    }

    function _processLockExpiry(address user_) internal {
        UserInfo storage u = _users[user_];
        if (u.lockDays > 0 && block.timestamp >= u.unlockTime) {
            u.lockDays = 0; u.unlockTime = 0;
            _removeLocker(user_);
            emit LockExpired(user_);
        }
    }

    // ── interest curve ──────────────────────────────────────────────────────────────────
    function _interestRate() internal view returns (uint256) {
        // One curve for the book and for `simulateRate`, read at `_utilization()`. Debt with zero
        // backing is MAXIMALLY utilised, not idle: `_utilization` reports it unbounded and the curve
        // caps it at WAD, the ceiling rate, never the floor (an empty book reads 0, the floor).
        // Accrual is unaffected — the slice in _updateInterestIndex clamps to totalStaked (== 0).
        return simulateRate(_utilization());
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  MASTER CONSERVATION IDENTITY — the one equation, and its public proofs
    // ════════════════════════════════════════════════════════════════════════════════════

    /// @dev The right-hand side of the Master Conservation Identity: everything the protocol
    ///      owes to stakers, borrowers' collateral, reserves and accrued-but-unpaid rewards.
    ///      Recorded bad debt is NOT netted out: those claims are still owed, and the identity
    ///      makes `owed == balance + totalBadDebt` once every loss is recorded, so a recorded
    ///      loss above the dust reads as a breach. A loss not yet recorded (a borrower whose
    ///      accrued debt exceeds her stake before attribution books it) is read through the
    ///      floors below only in part: the read deficit is a lower bound of the real one, and
    ///      `balance + totalBadDebt + unrecordedLoss >= owed` always holds. Attribution,
    ///      liquidation or the borrower's emergency exit records it. Netting it hid an insolvency the claimants then paid first-come-first-
    ///      served: `isSolvent()` read true while the last staker could not exit.
    ///      The reserve counts net of `stakedOverdraw`: the attribution that settles an overdraw
    ///      takes it from the reserve first, so that part of the reserve is not a claim, and only
    ///      the overdraw past the reserve reads as a deficit before it is recorded.
    function _owed() internal view returns (uint256 owed_) {
        uint256 ledgerSum = totalStaked + rewardReserve + _sub0(protocolReserve, stakedOverdraw);
        uint256 ledgerNet = _sub0(ledgerSum, totalDebt);
        owed_ = ledgerNet + _sub0(totalRewardDistributed, totalRewardsPaid);
    }

    /// @dev Accrued-but-unpaid reward / pure-yield still owed to positions. paid <= distributed
    ///      by construction, so the guard never fires — it only prevents an underflow. Used by
    ///      the conserves identity so the check stays floor-free and linear in every regime.
    function _pendingDistribution() internal view returns (uint256) {
        return _sub0(totalRewardDistributed, totalRewardsPaid);
    }

    /// @dev Interest already debited from the book and not yet charged to any position (U).
    function _unattributedInterest() internal view returns (uint256) {
        return _sub0(totalInterestAccruedGlobal, _interestAttributed);
    }

    /// @dev Every payment at par leaves through here: the reward and pure settles and the keeper
    ///      bonus. Paying X at par moves the balance and `_owed()` by the same X, so a book that is
    ///      not in a hard breach before the transfer is not in one after it: the check fires only
    ///      if the transfer took more than X (a skimming token, a reentrant drain) or a pre-check
    ///      upstream was lost. `conserves` reads the first as an identity delta but not a par
    ///      payment into a standing breach, hence the distinct error (meta-guard of EMIS-DEFER,
    ///      W2-R1 and R1-02).
    function _payAtPar(address to, uint256 amount) internal {
        _pay(to, amount);
        if (_hardBreach()) revert Staking__PaidIntoBreach();
    }

    /// @dev The three token calls, each written once: a failed transfer reverts with the one
    ///      public error the callers already raised, so every call site reads and reverts as before.
    function _pay(address to, uint256 amount) internal {
        Custody.pay(to, amount);
    }

    function _pull(uint256 amount) internal {
        Custody.pull(msg.sender, amount);
    }

    function _balance() internal view returns (uint256) {
        return Custody.balance();
    }

    /// @dev The emission window of `u` since its last checkpoint, read once: what the position
    ///      earned at the live weight is returned as `due`; the stale-weight excess (P1-C) was never
    ///      earned, so it leaves the distributed side and returns to the reserve (conservation
    ///      unchanged). Two kinds of caller, one question: the settle pays `due`; the emergency
    ///      hatch and the `syncEquity` write-off forfeit it and keep only the move of the excess
    ///      (docs/KNOWN_ISSUES.md).
    function _settleEmission(UserInfo storage u) internal returns (uint256 due) {
        uint256 gross = ML.mulDiv(u.trackedBoostedEffective, accRewardPerShare, WAD);
        if (gross > u.rewardDebt) {
            uint256 earned = gross - u.rewardDebt;
            // Clamped, never checked: the live weight sits below the tracked one by derivation and
            // the excess inside the distributed side by construction, but the hatch runs on a book
            // nobody vouches for, so a broken derivation pays the accrued window and moves nothing
            // past what is booked (I4: the measured side wins; no new refusal on the last door).
            uint256 excess = _sub0(earned, _atLiveWeight(u, u.staked, earned));
            due = earned - excess;
            excess = _min(excess, totalRewardDistributed);
            rewardReserve          += excess;
            totalRewardDistributed -= excess;
            u.rewardDebt = gross;
        }
    }

    /// @dev The pure-yield window of `u` since its last checkpoint, read once: what the position
    ///      earned at the live weight is returned as `due`; the lapsed-lock excess (LOCK-STALE: the
    ///      part of the window after `unlockTime` priced at the boost) was never earned, so it
    ///      leaves the distributed side for `protocolReserve`, where every undistributed slice of
    ///      the flow lands (conservation unchanged). `window` says whether the accumulator moved
    ///      past the debt at all: the settle keeps its event shape on it. Two kinds of caller,
    ///      one question: the settle pays `due`; the emergency hatch and the `syncEquity` write-off
    ///      forfeit it and keep only the move of the excess (docs/KNOWN_ISSUES.md). Clamped as
    ///      `_settleEmission` (I4).
    function _settlePure(UserInfo storage u) internal returns (uint256 due, bool window) {
        uint256 bp = u.trackedBoostedPure;
        if (bp == 0) return (0, false);
        uint256 gross = ML.mulDiv(bp, accPureYieldPerShare, WAD);
        if (gross > u.pureYieldDebt) {
            window = true;
            uint256 earned = gross - u.pureYieldDebt;
            uint256 excess = _sub0(earned, _pureAtLiveWeight(u, earned));
            due = earned - excess;
            excess = _min(excess, totalRewardDistributed);
            protocolReserve        += excess;
            totalRewardDistributed -= excess;
            u.pureYieldDebt = gross;
        }
    }

    /// @dev hard, one-sided: contract must hold at least what it owes (minus dust).
    function _hardBreach() internal view returns (bool) {
        return _balance() + CONSERVATION_DUST < _owed();
    }

    // ── PUBLIC SOLVENCY SURFACE — anyone can verify the protocol on-chain, for free ────────

    /// @notice The single number the protocol stands behind: what it currently owes.
    /// @return every claim on the contract, recorded bad debt included (never netted)
    /// @dev A lower bound until the next sweep: a loss not yet recorded (a borrower whose accrued
    ///      debt has passed her stake) is read only in part, through the floors of `_owed()`. The
    ///      borrower window's next sweep of that position, a keeper's liquidation or her emergency
    ///      exit records it (docs/KNOWN_ISSUES.md).
    function owed() external view returns (uint256) { return _owed(); }

    /// @notice The physical BZPX the contract actually holds right now.
    /// @return the contract's BZPX balance
    function backing() external view returns (uint256) { return _balance(); }

    /// @notice TRUE iff backing >= owed (minus dust): solvent on what has been recorded.
    /// @return false exactly when `tripBreaker` would succeed (outside an emergency)
    /// @dev Reads `owed()`, a lower bound: with a loss not yet recorded it can read true while the
    ///      claims exceed the backing, until the next sweep that reaches the borrower records it.
    function isSolvent() external view returns (bool) { return !_hardBreach(); }

    /// @notice Collateralisation ratio in WAD: backing / owed. 1e18 == exactly solvent,
    ///         > 1e18 == over-collateralised (surplus), < 1e18 == under-collateralised.
    ///         Returns type(uint256).max when nothing is owed (trivially solvent).
    /// @return backing × 1e18 / owed, floored
    /// @dev The one producer of the ratio, read from the two sources itself: `solvency()` reports
    ///      this reading, not a copy of it (pinned by MorphismParity.t.sol).
    function collateralRatio() public view returns (uint256) {
        uint256 o = _owed();
        if (o == 0) return type(uint256).max;
        return ML.mulDiv(_balance(), WAD, o);
    }

    struct SolvencyReport {
        uint256 backing;             // physical BZPX held
        uint256 owed;                // _owed()
        uint256 surplus;             // backing - owed (0 if under-collateralised)
        uint256 deficit;             // owed - backing (0 if solvent)
        bool    solvent;             // backing + dust >= owed
        uint256 collateralRatioWad;  // backing * 1e18 / owed
        uint256 totalStaked;
        uint256 totalDebt;
        uint256 rewardReserve;
        uint256 protocolReserve;
        uint256 pendingDistribution; // totalRewardDistributed - totalRewardsPaid
        uint256 totalBadDebt;
        uint256 totalUncollectedInterest;
    }

    /// @notice One call, full picture: a self-contained solvency proof any wallet, dashboard or
    ///         watchdog can read without trusting the team. Mirrors the Master Conservation
    ///         Identity term-by-term so the equation can be re-derived by the caller.
    /// @return r the report; `solvent` equals `isSolvent()`
    /// @dev `owed` and `deficit` are lower bounds (see `owed()`): a loss not yet recorded can leave
    ///      `deficit` at 0 and `solvent` true until the next sweep that reaches the borrower.
    function solvency() external view returns (SolvencyReport memory r) {
        uint256 bal = _balance();
        uint256 o   = _owed();
        r.backing             = bal;
        r.owed                = o;
        r.surplus             = _sub0(bal, o);
        r.deficit             = _sub0(o, bal);
        r.solvent             = !_hardBreach();
        r.collateralRatioWad  = collateralRatio();
        r.totalStaked         = totalStaked;
        r.totalDebt           = totalDebt;
        r.rewardReserve       = rewardReserve;
        r.protocolReserve     = protocolReserve;
        r.pendingDistribution = _pendingDistribution();
        r.totalBadDebt              = totalBadDebt;
        r.totalUncollectedInterest  = totalUncollectedInterest;
    }

    /// @notice Full 5-equation diagnostic for off-chain monitors. bit0 mirrors the on-chain
    ///         guard; bit1 (Solvency) is a SOFT signal (a position may be transiently unhealthy
    ///         pre-liquidation) and is intentionally NOT part of the revert guard. bit4
    ///         (BoostBounded) reads the weights against the stake they were built on: it is set
    ///         when `totalBoostedEffective * BOOST_BASE > (totalStaked +
    ///         totalInterestAccruedGlobal) * boostByDays(MAX_LOCK_DAYS)` or `totalBoostedPure >
    ///         totalBoostedEffective`. Neither can happen on a correct book, idle or in an
    ///         emergency; the first is an upper bound that widens with the interest accrued.
    ///   bit0 Conservation  bit1 Solvency  bit2 EmissionCap  bit3 Monotonicity  bit4 BoostBounded
    /// @return violations bitmask of the five checks above; 0 means all hold
    function auditInvariants() external view returns (uint8 violations) {
        if (_hardBreach()) violations |= 1 << 0;
        // Solvency signal fires in the TERMINAL state too: totalStaked driven to 0
        // with debt outstanding is the worst case, not an unmonitored one.
        if ((totalStaked == 0 && totalDebt > 0) ||
            (totalStaked > 0 && totalDebt * 100 > totalStaked * LIQ_THRESHOLD)) violations |= 1 << 1;
        if (rewardReserve > TOTAL_REWARDS) violations |= 1 << 2;
        if (accRewardPerShare < lastAuditedAccReward || accPureYieldPerShare < lastAuditedAccPure)
            violations |= 1 << 3;
        // BIT4-CLOCK: a weight is bounded by the equity it was BUILT on (its last resync), and
        // stored stake plus all interest ever debited covers the stake of every build. Reading the
        // bound over `totalStaked` alone set the bit on a correct idle book. Sound on every clock;
        // an upper bound, not an equality. The products cannot wrap below 2^256 / 27_500 wei.
        unchecked {
            uint256 tbe = totalBoostedEffective;
            if (tbe * BOOST_BASE > (totalStaked + totalInterestAccruedGlobal) * boostByDays(MAX_LOCK_DAYS) || totalBoostedPure > tbe) violations |= 1 << 4;
        }
    }

    /// @notice Permissionless: raise the bit3 snapshots of `auditInvariants` to the current
    ///         accumulators. Never lowers them and moves no value.
    function touchAuditSnapshot() external {
        if (accRewardPerShare    > lastAuditedAccReward) lastAuditedAccReward = accRewardPerShare;
        if (accPureYieldPerShare > lastAuditedAccPure)   lastAuditedAccPure   = accPureYieldPerShare;
    }

    // ════════════════════════════════════════════════════════════════════════════════════
    //  VIEWS
    // ════════════════════════════════════════════════════════════════════════════════════
    /// @dev SINGLE SOURCE. `borrow` and every view that publishes a borrowing limit or a health
    ///      reading route through these, so a quoted maximum can never be a figure the borrow
    ///      path would reject.
    function _effective(UserInfo storage u) internal view returns (uint256) {
        return _sub0(u.staked, u.debt);
    }
    function _ltvCap(UserInfo storage u) internal view returns (uint256) {
        return ML.mulDiv(_effective(u), MAX_LTV, 100);
    }
    /// @dev The position's stake, and the book's totalStaked, as the NEXT state-changing call
    ///      would see them once it has run `_updateInterestIndex` and `_accrueInterestFor(user)`:
    ///      the same slice, the same per-debt charge, the same shortfall restore. A view that
    ///      publishes a limit or a health reading off the stored stake describes a position that
    ///      no longer exists the moment the owner acts, because every entry point accrues first.
    function _projected(UserInfo storage u) internal view returns (uint256 s, uint256 ts) {
        s = u.staked; ts = totalStaked;
        uint256 acc = accInterestPerDebt;
        uint256 elapsed = emergencyMode ? 0 : block.timestamp - lastInterestTime;
        if (elapsed > 0 && totalDebt > 0) {
            (uint256 d, uint256 sl) = _interestSlice(totalDebt, elapsed);
            if (sl > 0) { acc += d; ts -= sl; }
        }
        if (u.debt == 0) return (s, ts);
        uint256 i = ML.mulDivSafe(u.debt, acc - u.interestIndex, WAD);
        if (i > s) { ts += i - s; i = s; }
        s -= i;
    }
    /// @dev SINGLE SOURCE for the three published risk readings, all off the post-accrual stake
    ///      (`_projected`): every entry point, `liquidate` included, accrues before it acts, so a
    ///      reading off the stored stake overstates the position after any idle interval. One body
    ///      for the three getters and `getUserInfo`, so they cannot drift apart.
    ///      `maxB` is what `borrow` would accept right now: 0 while `borrow` is closed (paused,
    ///      in an emergency, or under a hard breach), otherwise the smaller of the LTV room on the
    ///      post-accrual stake and the aggregate utilisation room (H-04). The emergency is read
    ///      through the pause: `_enterEmergency` pauses and `unpause` is closed during one, so an
    ///      emergency is always paused; `borrow` keeps both modifiers. A loss of another
    ///      position that `borrow`'s own maintenance sweep records first is not visible to a view
    ///      (docs/KNOWN_ISSUES.md). borrow reverts iff
    ///      ⌊(D + a)·WAD / S⌋ > MAX_PROTOCOL_UTIL_WAD, and D + a ≤ ⌊S·MAX/WAD⌋ implies
    ///      (D + a)·WAD ≤ S·MAX, so a = ⌊S·MAX/WAD⌋ − D is accepted whenever it is at least
    ///      MIN_ACTION_AMOUNT; a room below that is published as 0.
    ///      Only a debt-free position is unconditionally healthy and never liquidatable. A position
    ///      whose stake has been consumed to zero while debt remains is the WORST state these
    ///      readings can describe, not the best: interest accrual reaches it on its own (interest
    ///      is clamped to the stake and the remainder becomes uncollected), and a `staked == 0`
    ///      guard that fired first used to report maximum health and "never" for exactly the
    ///      positions `_isLiquidatable` treats as immediately liquidatable.
    function _risk(UserInfo storage u) internal view returns (uint256 maxB, uint256 h, uint256 d) {
        (uint256 s, uint256 ts) = _projected(u);
        uint256 debt = u.debt;
        maxB = (paused() || _hardBreach()) ? 0 : _min(
            _sub0(ML.mulDiv(_sub0(s, debt), MAX_LTV, 100), debt),
            _sub0(ML.mulDiv(ts, MAX_PROTOCOL_UTIL_WAD, WAD), totalDebt));
        // A room below the minimum is no room: `borrow` refuses every amount that fits in it.
        assembly ("memory-safe") { maxB := mul(maxB, gt(maxB, sub(MIN_ACTION_AMOUNT, 1))) }
        if (debt == 0) return (maxB, WAD, type(uint256).max);
        if (debt >= s) return (maxB, 0, 0);
        h = ML.mulDiv(s - debt, WAD, s);
        if (debt * 100 >= s * LIQ_THRESHOLD) return (maxB, h, 0);
        uint256 stakeAtLiq = ML.mulDiv(debt, 100, LIQ_THRESHOLD) + 1;
        if (s <= stakeAtLiq) return (maxB, h, 0);
        uint256 daily = ML.mulDivSafe(ML.mulDivSafe(debt, _interestRate(), 10_000), 1 days, SECONDS_PER_YEAR);
        d = daily == 0 ? type(uint256).max : (s - stakeAtLiq) / daily;
    }

    /// @notice Net stake, max(staked − debt, 0), from stored state: the LTV base and the
    ///         emission-weight base.
    /// @param user_ any position
    /// @return net stake in BZPX
    function effectiveStakeOf(address user_) external view returns (uint256) {
        return _effective(_users[user_]);
    }
    /// @notice Σ max(staked − debt, 0) over all positions (`totalPositiveEquity`).
    /// @return aggregate positive equity in BZPX
    function totalEffectiveStaked() external view returns (uint256) {
        // The aggregate effective (net) stake IS the positive-equity sum: Σ max(staked − debt, 0).
        // `totalStaked − totalDebt` nets underwater positions' negative equity in and understates it
        // whenever any position is underwater — the same defect the emergency haircut carried. Reading
        // the maintained accumulator returns the honest figure to integrators and costs one SLOAD
        // instead of two-plus-arithmetic.
        return totalPositiveEquity;
    }
    /// @notice (stake − debt) / stake after the interest the next call would charge.
    /// @param  user_ any position
    /// @return h WAD-scaled; 1e18 when debt-free, 0 once debt ≥ stake
    function healthFactor(address user_) external view returns (uint256 h) {
        (, h, ) = _risk(_users[user_]);
    }
    /// @notice Linear estimate, at the current rate, of whole days until the position becomes
    ///         liquidatable.
    /// @param  user_ any position
    /// @return d 0 if already liquidatable or if less than one whole day of interest separates
    ///           the position from the threshold; type(uint256).max if debt-free or if the daily
    ///           charge rounds to 0
    function daysToLiquidation(address user_) external view returns (uint256 d) { (, , d) = _risk(_users[user_]); }
    /// @notice Annual borrow rate (bps) at the current utilisation. Reads the totals as last
    ///         written; interest accrued since the last transaction is not projected
    ///         (docs/KNOWN_ISSUES.md).
    /// @return annual rate in bps
    function currentInterestRateBps() external view returns (uint256) { return _interestRate(); }
    /// @notice totalDebt / totalStaked in WAD (not capped); type(uint256).max while debt remains
    ///         and the stake is zero. Reads the totals as last written; interest accrued since the
    ///         last transaction is not projected (docs/KNOWN_ISSUES.md).
    /// @return utilisation in WAD
    function utilizationRate() external view returns (uint256) {
        // Terminal state: debt outstanding with the stake pool consumed to zero is
        // INFINITE utilisation, not 0% — reporting 0 made maximum distress read as
        // perfect health.
        return _utilization();
    }
    function _utilization() internal view returns (uint256) {
        if (totalStaked == 0) return totalDebt > 0 ? type(uint256).max : 0;
        return ML.mulDiv(totalDebt, WAD, totalStaked);
    }
    /// @notice The largest amount `borrow` accepts from `user_` on the book as it reads right now;
    ///         0 while `borrow` is closed (paused, in an emergency, or under a hard breach) and
    ///         while the room is below the 1,000 BZPX a borrow must move. It
    ///         does not model the maintenance sweep `borrow` runs first: when that sweep books
    ///         another position's loss and leaves the book short, `borrow` reverts with
    ///         `Staking__InvariantBreached` although this read a positive amount
    ///         (docs/KNOWN_ISSUES.md).
    /// @param  user_ any position
    /// @return m min(LTV room on the projected stake, protocol utilisation room)
    function maxBorrowOf(address user_) external view returns (uint256 m) {
        (m, , ) = _risk(_users[user_]);
    }
    /// @notice How much more `user_` may deposit before MAX_STAKE_PER_WALLET. A distance to the cap:
    ///         `deposit` refuses an amount below 1,000 BZPX, so a smaller distance cannot be used.
    /// @param user_ any position
    /// @return BZPX that may still be deposited
    function remainingStakeCapacity(address user_) external view returns (uint256) {
        return _sub0(MAX_STAKE_PER_WALLET, _users[user_].staked);
    }
    /// @dev The views' one reading of an elapsed commitment still on record (`lockInfoOf`,
    ///      `hasStaleBoost`, `expiredLockScan`). `_processLockExpiry` keeps its own trigger: a
    ///      view reads the class, the processor acts on it, and the two are pinned equal by a
    ///      test (MorphismParity.t.sol), not fused.
    function _lockElapsed(UserInfo storage u) internal view returns (bool) {
        return u.lockDays > 0 && block.timestamp >= u.unlockTime;
    }
    /// @notice Lock state of a position. `lockDays` / `unlockTime` are the COMMITMENT ON RECORD;
    ///         `boostBps` is what the position is actually paid at RIGHT NOW, so once `expired` is
    ///         true it reads 10000 (1.00x) even if the stale commitment has not been swept out of
    ///         storage yet. The view can never flatter a position the maths no longer rewards.
    /// @param  user_      any position
    /// @return lockDays   committed duration on record (0 = none)
    /// @return unlockTime unlock timestamp on record
    /// @return boostBps   multiplier paid now, 10000 == 1.00x
    /// @return expired    true once the unlock has passed but the lock is still on record
    function lockInfoOf(address user_) external view returns (uint256 lockDays, uint256 unlockTime, uint256 boostBps, bool expired) {
        UserInfo storage u = _users[user_];
        lockDays = u.lockDays; unlockTime = uint256(u.unlockTime);
        boostBps = boostByDays(_effectiveLockDays(u));
        expired = _lockElapsed(u);
    }
    /// @notice The lock duration the position is PAID for right now — 0 once the unlock has passed.
    /// @param user_ any position
    /// @return days the position is paid for
    function effectiveLockDaysOf(address user_) external view returns (uint256) {
        return _effectiveLockDays(_users[user_]);
    }
    /// @notice The multiplier (bps) the position is PAID at right now. 10000 == 1.00x.
    /// @param user_ any position
    /// @return multiplier in bps
    function effectiveBoostOf(address user_) external view returns (uint256) {
        return boostByDays(_effectiveLockDays(_users[user_]));
    }
    /// @notice TRUE when a position still carries boost weight from a commitment that has already
    ///         elapsed — i.e. it is waiting for the sweep (or a poke). Its own settle pays the window
    ///         after the unlock at 1.00x; its weight still dilutes the other stakers until then.
    /// @param user_ any position
    /// @return true while expired weight is still tracked
    function hasStaleBoost(address user_) external view returns (bool) {
        UserInfo storage u = _users[user_];
        if (!_lockElapsed(u)) return false;
        (uint256 be, uint256 bp) = _computeBoost(u);
        return u.trackedBoostedEffective > be || u.trackedBoostedPure > bp;
    }
    /// @notice The longest lock (in days) that may be opened right now — the decreasing countdown:
    ///         min(MAX_LOCK_DAYS, days remaining until the emission programme closes).
    /// @return whole days; 0 when fewer than MIN_LOCK_DAYS whole days remain or after the close.
    ///         `lock` and `deposit` are also closed while paused or in an emergency.
    function maxLockDaysAvailable() public view returns (uint256) {
        if (block.timestamp >= emissionEnd) return 0;
        uint256 d = (emissionEnd - block.timestamp) / 1 days;
        d = _min(d, MAX_LOCK_DAYS);
        if (d < MIN_LOCK_DAYS) return 0;
        return d;
    }
    /// @notice Indicative pure-staker APR (bps) for a given lock duration, from current interest flow.
    /// @param  lockDays_ lock duration to price
    /// @return aprBps    annual yield in bps at today's debt, rate and weights; it moves with all three
    function pureStakerApr(uint256 lockDays_) external view returns (uint256 aprBps) {
        uint256 tbp = totalBoostedPure;
        if (tbp == 0) return 0;
        // Borrowers pay totalDebt·rate/10_000 a year; the pool keeps (1 − reserve) of it and a
        // position of stake s and boost b holds the fraction (s·b/BOOST_BASE)/tbp. Divided by s:
        //     aprBps = totalDebt·rate/tbp · b/BOOST_BASE · (1 − reserve)   (independent of s)
        // The old form divided a token/token ratio (~1e4) by WAD and returned 0 in every regime.
        uint256 base = ML.mulDiv(ML.mulDiv(totalDebt, _interestRate(), tbp), boostByDays(lockDays_), BOOST_BASE);
        // Execution damps a residual denominator; the published rate must too.
        aprBps = ML.mulDiv(_dampPure(base, tbp), 10_000 - RESERVE_FACTOR_BPS, 10_000);
    }
    /// @notice Emission credit of `user_`: the un-settled window plus any credit deferred
    ///         (`_rewardDeferred`: emission or pure yield, paid by the reward settle). A settle in
    ///         this block pays it unless the settle defers: under a hard breach, while the
    ///         position's own loss (the debt its stake and the reserve cannot cover) is uncovered,
    ///         when a loss this transaction's own maintenance sweep records first leaves the book
    ///         short, or always when the settle runs inside a borrower sweep (`maintStep`), whoever
    ///         called it (docs/KNOWN_ISSUES.md). A deferred credit stays owed and stays quoted here.
    /// @param user_ any position
    /// @return emission and deferred credit in BZPX
    function pendingRewards(address user_) external view returns (uint256) {
        return _pendingReward(user_);
    }
    /// @dev SINGLE SOURCE. Every view that publishes an entitlement routes through these two, so
    ///      the aggregate report and the standalone getters are structurally unable to disagree.
    ///      Both project the un-settled slice, so a quote read in a block equals what a claim in
    ///      that same block pays when the settle does not defer (see `pendingRewards`).
    function _pendingReward(address user_) internal view returns (uint256) {
        UserInfo storage u = _users[user_];
        uint256 deferred = _rewardDeferred[user_];   // EMIS-DEFER credit, paid by the same settle
        if (u.trackedBoostedEffective == 0 || totalBoostedEffective == 0) return deferred;
        uint256 acc = accRewardPerShare;
        uint256 t = block.timestamp < emissionEnd ? block.timestamp : emissionEnd;
        if (t > lastRewardTime && !emergencyMode) {
            // Same closed-form delta `_updateGlobal` will integrate — quote == execution.
            acc += ML.mulDiv(_windowReward(t, totalBoostedEffective), WAD, totalBoostedEffective);
        }
        uint256 g = ML.mulDiv(u.trackedBoostedEffective, acc, WAD);
        (uint256 s, ) = _projected(u);   // the stake the settle attributes before it pays (P1-C)
        return deferred + _atLiveWeight(u, s, _sub0(g, u.rewardDebt));
    }

    function _pendingPure(UserInfo storage u) internal view returns (uint256) {
        if (u.trackedBoostedPure == 0) return 0;
        uint256 acc = accPureYieldPerShare;
        // `_updateInterestIndex` charges nothing while `emergencyMode` is set (it only slides the
        // clock), so projecting a slice here would quote yield that execution never pays.
        uint256 elapsed = emergencyMode ? 0 : block.timestamp - lastInterestTime;
        if (elapsed > 0 && totalDebt > 0 && totalBoostedPure > 0) {
            // The execution's own slice, clamp re-derivation included: a bare min(slice,
            // totalStaked) skipped the floored re-derivation and over-quoted in terminal distress.
            (, uint256 slice) = _interestSlice(totalDebt, elapsed);
            // Same share and damper as execution, so the quote stays equal to what a claim pays.
            uint256 toPool = _poolShare(slice, totalBoostedPure);
            if (toPool > 0) acc += ML.mulDiv(toPool, WAD, totalBoostedPure);
        }
        uint256 gross = ML.mulDiv(u.trackedBoostedPure, acc, WAD);
        return _pureAtLiveWeight(u, _sub0(gross, u.pureYieldDebt));   // the settle's own split
    }

    /// @notice Un-settled pure yield a claim in this block would pay `user_`. Pure yield settled
    ///         under a breach is a deferred credit, quoted by `pendingRewards`.
    /// @param user_ any position
    /// @return un-settled pure yield in BZPX
    function pendingPureYield(address user_) external view returns (uint256) {
        return _pendingPure(_users[user_]);
    }
    /// @notice Everything a front end shows for one position, in one call.
    /// @param  user_              any position
    /// @return staked             stake on record; interest not yet charged is not deducted
    /// @return debt               debt on record
    /// @return effectiveStake     max(staked − debt, 0)
    /// @return maxBorrowAvailable same as `maxBorrowOf`
    /// @return health             same as `healthFactor`
    /// @return daysLeft           same as `daysToLiquidation` (whole days, rounded down)
    /// @return stakingRewards     same as `pendingRewards`
    /// @return pureYield          same as `pendingPureYield`
    /// @return rateBps            current annual borrow rate
    /// @return lockDays           committed duration on record
    /// @return unlockTime         unlock timestamp on record
    /// @return boostBps           multiplier paid now
    /// @return remainingCap       room left under MAX_STAKE_PER_WALLET
    /// @return maxDaysNow         same as `maxLockDaysAvailable`
    function getUserInfo(address user_) external view returns (
        uint256 staked, uint256 debt, uint256 effectiveStake, uint256 maxBorrowAvailable,
        uint256 health, uint256 daysLeft, uint256 stakingRewards, uint256 pureYield,
        uint256 rateBps, uint256 lockDays, uint256 unlockTime, uint256 boostBps,
        uint256 remainingCap, uint256 maxDaysNow
    ) {
        UserInfo storage u = _users[user_];
        staked = u.staked; debt = u.debt;
        effectiveStake = _effective(u);
        (maxBorrowAvailable, health, daysLeft) = _risk(u);
        rateBps = _interestRate();
        // `lockDays` / `unlockTime` report the commitment on record; `boostBps` reports what is
        // actually being paid, which drops to 1.00x the instant the unlock passes.
        lockDays = u.lockDays; unlockTime = uint256(u.unlockTime);
        boostBps = boostByDays(_effectiveLockDays(u));
        remainingCap = _sub0(MAX_STAKE_PER_WALLET, staked);
        maxDaysNow = maxLockDaysAvailable();

        stakingRewards = _pendingReward(user_);
        pureYield      = _pendingPure(u);
    }
    /// @notice The global book in one call. Reads the totals as last written; interest accrued
    ///         since the last transaction is not projected (docs/KNOWN_ISSUES.md).
    /// @return totalStaked_               global stake, net of all interest charged so far
    /// @return totalDebt_                 Σ debt
    /// @return totalBoostedEffective_     emission denominator
    /// @return totalBoostedPure_          pure-yield denominator
    /// @return utilizationWad             same as `utilizationRate`
    /// @return annualRateBps              same as `currentInterestRateBps`
    /// @return rewardReserve_             emission funded and not yet distributed
    /// @return protocolReserve_           protocol revenue held
    /// @return emissionStart_             programme start
    /// @return emissionEnd_               programme close
    /// @return rewardPerSec               same as `currentRewardPerSec`
    /// @return totalLiquidations_         liquidations so far
    /// @return totalBadDebt_              recorded loss not yet absorbed
    /// @return totalInterestAccruedGlobal_ interest charged so far
    /// @return owed_                      same as `owed`
    /// @return maxDaysNow                 same as `maxLockDaysAvailable`
    function getGlobalStats() external view returns (
        uint256 totalStaked_, uint256 totalDebt_, uint256 totalBoostedEffective_, uint256 totalBoostedPure_,
        uint256 utilizationWad, uint256 annualRateBps, uint256 rewardReserve_, uint256 protocolReserve_,
        uint256 emissionStart_, uint256 emissionEnd_, uint256 rewardPerSec, uint256 totalLiquidations_,
        uint256 totalBadDebt_, uint256 totalInterestAccruedGlobal_, uint256 owed_, uint256 maxDaysNow
    ) {
        totalStaked_ = totalStaked; totalDebt_ = totalDebt;
        totalBoostedEffective_ = totalBoostedEffective; totalBoostedPure_ = totalBoostedPure;
        utilizationWad = _utilization();
        annualRateBps = _interestRate();
        rewardReserve_ = rewardReserve; protocolReserve_ = protocolReserve;
        emissionStart_ = emissionStart; emissionEnd_ = emissionEnd; rewardPerSec = currentRewardPerSec();
        totalLiquidations_ = totalLiquidations; totalBadDebt_ = totalBadDebt;
        totalInterestAccruedGlobal_ = totalInterestAccruedGlobal; owed_ = _owed();
        maxDaysNow = maxLockDaysAvailable();
    }
    /// @notice The rate curve at any utilisation, for front ends and tests.
    /// @param  utilizationWad_ utilisation in WAD; values above 1e18 are capped
    /// @return rateBps         annual rate in bps
    function simulateRate(uint256 utilizationWad_) public pure returns (uint256 rateBps) {
        utilizationWad_ = _min(utilizationWad_, WAD);
        if (utilizationWad_ <= RATE_UK) rateBps = RATE_R0 + ML.mulDiv(utilizationWad_, RATE_S1, WAD);
        else                            rateBps = RATE_RK + ML.mulDiv(utilizationWad_ - RATE_UK, RATE_S2, WAD);
    }
}
