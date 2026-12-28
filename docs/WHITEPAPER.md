# BlazePhoenix Protocol — Technical Whitepaper

**Version 3.2.0 · August 2026**

> **Scope of this document.** This is the design write-up of the 3.2 line. The current source
> is `VERSION = "4.0.0"`, and where this text and the source differ the source wins; the V4 design
> is also described in the Technical Whitepaper v2.3, section 25 (equations E27-E42, invariants
> INV-23 to INV-31). The emission design at commit c0366cf is the staking line of the section 20 allocation table in the
> Technical Whitepaper v2.3.1 (DOI [10.5281/zenodo.24372939](https://doi.org/10.5281/zenodo.24372939)), and the solvency guard is the
> subject of *Oracle-Free Solvency by Conservation*, paper 2 of the research papers v1.0
> (DOI [10.5281/zenodo.24372935](https://doi.org/10.5281/zenodo.24372935)), which describes the contract at commit 82febb5.
> The staking contract is not deployed yet, and no address is published.

> **Security credit — BP-2026-001.** §3.3 and §4.2.1 exist because of a finding disclosed on
> 28 July 2026 by **[NetGakarot](https://github.com/NetGakarot)** ("Gakarot"): the maintenance
> sweep iterated the borrower registry only, and a pure staker (`debt == 0`) is never in it, so an
> idle staker whose lock had expired retained its historical boost in the global reward
> denominators indefinitely. Solvency was never reachable — boost is a denominator weight, never a
> claim on value — but the distribution was unfair and the incentive to re-lock was destroyed.
>
> **Security credit — BP-2026-008.** The final paragraph of §3.3 exists because of a second
> finding by the same researcher: the lock-expiry window originally excluded the transaction's
> own `beneficiary` the way the borrower window does, so a position could keep its expired boost
> alive indefinitely by being the one that carries the maintenance traffic. The exclusion is
> correct for liquidations (you must not earn the keeper bonus on yourself) and wrong for lock
> normalisation (releasing your own lapsed weight pays nothing) — the two windows now differ
> deliberately, and the difference is documented in the code.

*Document 3.2.0 covers the August 2026 terminal-distress hardening round (contract `4.0.0`):
the floor-free conservation identity (§2.2), the aggregate utilisation cap (§5.2), the
index-coupled interest clamp (§5.3), and the pro-rata emergency haircut (§7.6).*

---

## Abstract

BlazePhoenix is a single-asset staking and lending protocol for the EVM.
It introduces three properties that, to the authors' knowledge, have not previously
been combined in a deployed protocol:

1. **Per-transaction conservation enforcement** — every value-moving entry-point
   checks that the protocol's real token balance changed by the same amount as what
   the ledger says it owes, to within a 1e10-wei rounding allowance, so no transaction
   can move value the ledger does not record, rather than leaving a gap to be
   *observed after the fact*.

2. **Fully autonomous maintenance** — liquidations, interest accrual, lock expiry,
   and boost-weight synchronisation are driven entirely by ordinary user
   transactions, with a scan budget that self-sizes from a pure function of
   on-chain state. There is no keeper requirement and no governance parameter.

3. **Oracle-free lending with a public solvency read** — because collateral, borrowed
   asset, and reward token are all the same (BZPX), there is no price oracle anywhere.
   Solvency is a public, on-chain, trust-free read.

---

## 1. Background and Motivation

### 1.1 The oracle problem

Price oracles are the single largest attack surface in DeFi. Manipulation of a
Chainlink feed, a TWAP, or a spot price can drain a lending protocol in one
block. The conventional response — using multiple oracles, time-weighted
averages, or circuit-breakers — adds complexity and shifts, but does not
eliminate, the risk.

BlazePhoenix eliminates the problem at the source: by lending the same asset
that is staked, there is no cross-asset price to observe. The LTV is computed
entirely in BZPX units. No oracle, no manipulation surface.

### 1.2 The keeper problem

Most DeFi protocols require a network of off-chain keeper bots to stay healthy.
Keepers liquidate undercollateralised positions, harvest yield, and maintain
accounting accuracy. When keeper incentives misalign — during gas spikes, market
crashes, or periods of low activity — the protocol degrades. This is a systemic
liveness dependency.

BlazePhoenix removes keeper bots as a requirement. Maintenance is carried by
the organic flow of user transactions through a bounded, rotating scan.

### 1.3 The trust problem

A user interacting with a lending protocol cannot easily verify that it is
solvent. They must trust the team, the audit, or an off-chain dashboard. None
of these is trustless.

BlazePhoenix makes solvency a public, on-chain, single-call read available to
any address at any time.

---

## 2. The Master Conservation Identity

The entire accounting of the protocol is held to one identity, checked as a per-transaction
delta by `conserves` (§2.2) to within `CONSERVATION_DUST` (1e10 wei); a direct transfer to the
contract only adds to the left side:

```
balanceOf(contract) + totalBadDebt + stakedOverdraw
    =  (totalStaked − totalDebt)
     + rewardReserve
     + protocolReserve
     + (totalRewardDistributed − totalRewardsPaid)
```

The right-hand side is `_owed()`. **Solvency is `balance ≥ owed`**, read with the same
1e10-wei allowance (`isSolvent`).
`_owed()` reads every recorded loss in full. A loss not yet recorded (a borrower whose
accrued debt has outgrown her stake before attribution books it) it reads only in part,
through the floors that keep it non-negative, so the read deficit is a lower bound of the
real one and `balance + totalBadDebt + unrecordedLoss ≥ owed` always holds. The loss is
recorded when the position is attributed, liquidated or exits.
The equation is the referee, and every value-moving transaction it guards consults it (§2.2;
`emergencyWithdraw` and `syncEquity` sit outside the guard so they stay callable in a breach).

### 2.1 Term-by-term explanation

| Term | Meaning |
|---|---|
| `balanceOf(contract)` | Physical BZPX the contract holds right now (raw `staticcall`, not a ledger variable) |
| `totalBadDebt` | Recorded losses the protocol reserve could not cover (liquidation or exit with `stake < debt`, uncollectible interest). Still owed: while it exceeds the dust the protocol reads insolvent until `absorbBadDebt` recapitalises it |
| `stakedOverdraw` | What exits have debited from `totalStaked` beyond zero. Interest is debited from `totalStaked` globally at once but attributed to each position lazily, so before an eroded borrower is attributed the remaining stakes can exceed `totalStaked`; the excess is carried here and settled by that attribution. Zero in every book whose borrowers are attributed |
| `totalStaked − totalDebt` | Net principal: stakers' capital minus what has been lent out |
| `rewardReserve` | Emission funding deposited by admin but not yet distributed |
| `protocolReserve` | Revenue accrued from the reserve factor (3% of interest) |
| `totalRewardDistributed − totalRewardsPaid` | Rewards earned by stakers but not yet transferred |

### 2.2 The `conserves` modifier

Every value-moving public function — `deposit`, `borrow`, `repay`, `withdraw`,
`claimRewards`, `claimPureYield`, `lock`, `fundEmission`, `withdrawReserve` — is
wrapped in the `conserves` modifier:

```solidity
modifier conserves() {
    uint256 lhsBefore = ML.rawBalanceOf(bzpx, address(this)) + totalDebt + totalBadDebt + stakedOverdraw;
    uint256 rhsBefore = totalStaked + rewardReserve + protocolReserve + _pendingDistribution();
    _;
    // revert Staking__InvariantBreached() unless |Δlhs − Δrhs| ≤ CONSERVATION_DUST
}
```

The guard compares the delta of the Master Conservation Identity in its **floor-free
rearrangement** — every term moved to the side that keeps it a plain non-negative state
variable, summed without any `max(x, 0)`:

```
balance + totalDebt + totalBadDebt + stakedOverdraw
    =  totalStaked + rewardReserve + protocolReserve
     + (totalRewardDistributed − totalRewardsPaid)
```

This is algebraically the same equation as §2, but the arrangement matters. The public
`_owed()` view floors two of its intermediate subtractions so it can never report a negative
number. Inside the guard those floors are non-linearities: in terminal distress (interest
erosion has consumed the book) a legitimate bad-debt liquidation, repayment, or interest
accrual crosses a floor boundary and reads as a value leak — the guard would revert exactly
the recovery tools the distressed state needs. The floor-free form is linear in every regime,
so the guard never confuses distress with theft (finding LIQ-01, August 2026 hardening round).

The check is over the **delta**, not the absolute value. Formally:

```
|Δlhs − Δrhs| ≤ CONSERVATION_DUST
```

Checking the delta rather than the absolute value is critical for two reasons:

- **DoS prevention.** If the check were absolute (`balance ≥ owed`) and dust had
  accumulated historically (e.g. 1 wei from a rounding error months ago), the
  check could block every future transaction even though no real loss occurred.
  The delta check cancels historical drift algebraically.

- **Leak detection.** Any transaction that moves value in a way not reflected in
  the ledger — for example, a re-entrancy that claims rewards twice, or an
  accounting bug that credits a user without receiving tokens — will make the two
  sides of the identity diverge and revert atomically.

### 2.3 Public solvency surface

Anyone can verify the protocol on-chain at any time:

```solidity
isSolvent()          // bool: balance + dust ≥ owed
backing()            // uint256: physical BZPX held
owed()               // uint256: what the ledger says is owed
collateralRatio()    // uint256 WAD: backing / owed (1e18 = exactly solvent)
solvency()           // SolvencyReport: full picture in one call
auditInvariants()    // uint8: 5-bit health mask for monitors
```

`solvency()` returns every term of the Master Conservation Identity so any
caller can re-derive the equation independently without trusting the protocol.

`owed()`, `isSolvent()` and `solvency()` are lower bounds of the real position: a
loss not yet recorded (a borrower whose accrued debt has passed her stake) is read
only in part until the borrower window's next sweep of that position, a keeper's
liquidation or her emergency exit records it (`docs/KNOWN_ISSUES.md`).

### 2.4 The permissionless circuit-breaker

`tripBreaker()` lets any address halt the protocol — but **only** when the chain
itself proves insolvency:

```solidity
function tripBreaker() external {
    if (emergencyMode) revert Staking__EmergencyActive();
    if (!_hardBreach()) revert Staking__NoBreach();
    ...
}

function _hardBreach() internal view returns (bool) {
    return ML.rawBalanceOf(bzpx, address(this)) + CONSERVATION_DUST < _owed();
}
```

The condition `_hardBreach()` is **objective and un-spoofable**: no address can
reduce `rawBalanceOf(contract)` without going through a flow that reduces `_owed`
by the same amount (token transfers out only happen inside functions protected by
`conserves`). Donations raise the balance without raising `owed`. Therefore the
condition can be true only if the protocol has a genuine shortfall — a real bug,
theft, or token-level failure.

The breaker is also **reversible**: if the reading was transient, the admin calls
`cancelEmergency()` once `_hardBreach()` clears. The worst a spurious trip can do
is a temporary, admin-undoable pause.

---

## 3. Autonomous Maintenance

### 3.1 The scan budget

Every ordinary user transaction runs `_autoMaintain` first, right after the global
accrual and before its own breach read and its own payments: every loss the sweep books
(a borrower's interest outgrowing its stake, a seizure the reserve cannot cover) is on the
books before anything leaves at par in the same transaction (LOSS-FIRST). The order holds
inside the sweep as well: the caller's own interest is attributed before the sweep starts, the
borrower window credits what it settles instead of paying it (§3.2), and the lock window acts
only where its settle books no loss (§3.3). The one payment at par inside the borrower window is
the keeper bonus of a seizure (`docs/KNOWN_ISSUES.md`). The
number of positions it will scan is determined by `_maintBudget()`:

```
budget = clamp(
    MAINT_BASE
  + len(borrowers) / MAINT_DENSITY
  + secondsSinceLastSweep / MAINT_GAP_UNIT,
  0,
  MAINT_MAX_SCAN
)
```

| Constant | Value | Meaning |
|---|---|---|
| `MAINT_BASE` | 1 | Every transaction scans at least 1 borrower |
| `MAINT_DENSITY` | 50 | +1 scan per 50 active borrowers |
| `MAINT_GAP_UNIT` | 15 minutes | +1 scan per 15-minute idle gap |
| `MAINT_MAX_SCAN` | 10 | Hard per-tx ceiling — gas is always bounded |

This is a **pure function of on-chain state**. There are no governance parameters,
no admin knobs, no off-chain inputs. The schedule self-tunes: under heavy borrower
load or after a quiet period, the window widens automatically. Under light load it
contracts to save gas.

### 3.2 What the scan does

For each position in the window:

1. **Accrue interest** — update the position's debt for elapsed time.
2. **Check liquidatability** — if `debt * 100 ≥ stake * LIQ_THRESHOLD`, liquidate.
   - The seizure surplus (above the debt) is transferred to the user whose
     transaction carried the gas (the `beneficiary`). Liveness incentive is built in.
3. **If not liquidatable** — settle pending emission rewards and pure yield, expire
   stale locks, and resync the boost weight. A scanned position leaves the sweep at its live
   weight. One the window has not reached keeps the weight of its last resync until it is
   reached or touched; its own settle pays the live weight either way, and the difference
   stays in the reserve (`docs/KNOWN_ISSUES.md`).

Every settle in this window, the seized position's included, credits the position instead of
paying it: a later step of the same window can still book a loss, so what it settles stays owed
to the position (`pendingRewards` quotes it) and its next settlement outside this window pays it.

### 3.3 The second window: expired locks on debt-free positions

The borrower registry is, by construction, blind to a **pure staker** (`debt == 0`) — precisely the
class whose lock expiry nothing else would ever normalise. A second registry, `_lockers`, tracks
every position holding a live commitment and receives its own rotating, gas-bounded window in the
same sweep. Any entry whose commitment has elapsed is normalised on the spot:

1. **Settle first** — the window is paid at the boosted weight up to `unlockTime` and at 1.00×
   after it (`_postUnlockAtBase`); the part the lapsed boost did not earn returns to
   `rewardReserve` (emission) or `protocolReserve` (pure yield). The split reads the emission
   curve, so it is exact where the window's flow followed it; otherwise it stays between the
   1.00× share and the lapsed share (§4.2.1).
2. **Release** — `_processLockExpiry` clears the lock, `_resync` recomputes the weight at 1.00×
   through the single writer, and the entry is de-registered.

A locker *probe* costs two storage slots; a normalisation does not. The two are therefore budgeted
separately — probes rotate the cursor under the shared `MAINT_MAX_SCAN` cap, normalisations carry
their own tighter `MAINT_MAX_LOCK_ACTIONS` ceiling — and a probe that finds work does not consume
probe budget, because the cursor holds on the swap-pop. A *cluster* of simultaneous expirations
therefore drains several per transaction, while a registry with nothing to do costs almost nothing.
Worst case per transaction is `MAINT_MAX_SCAN + MAINT_MAX_LOCK_ACTIONS` iterations, unconditionally.

`expiredLockScan(offset, limit)` measures the outstanding backlog on-chain with no indexer;
`pokeExpiredLock(user)` and `pokeExpiredLocks(users)` let anyone clear it at their own gas cost.

The window acts only where its settle books no loss (LOSS-FIRST, §3.1): on a debt-free position,
or on a borrower whose interest the transaction has already attributed (the caller's own, and a
poked position's, are attributed before the sweep). It rotates past any other lapsed borrower,
which the borrower window, its own transaction or a poke normalises. `pokeExpiredLock` and
`pokeExpiredLocks` attribute the positions they name before they pay any of them.

Unlike the borrower window, this window **does not skip the transaction's own beneficiary**,
and the asymmetry is deliberate (BP-2026-008). The borrower sweep excludes the beneficiary
because liquidating your own position would pay you the keeper bonus. Normalising your own
elapsed commitment pays nothing — it only releases weight the position is no longer entitled
to — so excluding the beneficiary here would let an active user keep their expired boost alive
indefinitely *precisely by being the one whose transactions carry the maintenance*.

### 3.4 Failure isolation

Each per-borrower step runs through an internal self-external call (`maintStep`, callable
only by the contract itself) wrapped in `try/catch`. If a single position cannot be processed —
for example, if the BZPX token refused to pay a specific borrower — that step is rolled back
atomically and skipped, the cursor advances so the sweep never stalls, and **the innocent
user's own transaction still succeeds**. A poisoned position can never become a denial-of-service
vector against the rest of the protocol. (See §7.7 for the token assumption this defends.)

### 3.5 Why this is sufficient

A position becomes liquidatable only after interest has eroded `stake` to within
`LIQ_THRESHOLD` (95%) of `debt`. The kinked interest rate — 150% APR at full
utilisation (`RK + 0.2 × S2` = 500 + 14,500 bps; the 725%-per-unit figure is the
slope `S2`, not a reachable rate) — is the aggressive case: a position at the
maximum `d = S/3` ceiling erodes to the threshold in roughly sixteen months.
At normal rates (3–5% APR) the same position has decades of runway.

In all cases, organic user traffic will scan the position well within any
reasonable liquidation window, given that the scan window widens proportionally
to idle time.

---

## 4. Mandatory Locked Staking

### 4.1 Lock mechanics

Every deposit requires a lock duration in days:

```solidity
deposit(uint256 amount, uint256 lockDays)
```

- **Smallest deposit or top-up:** 1,000 BZPX
- **Minimum:** 90 days
- **Maximum:** 2555 days (7 years)
- **Countdown cap:** `min(MAX_LOCK_DAYS, daysUntilEmissionEnd)` — no lock can
  outlast the 8-year emission window. The programme runs 8 years and the maximum lock is 7, so
  the countdown starts to bind at the end of the first year; the full 2555 days is available
  only during year 1
- **Extends-only:** a top-up may only push the unlock later, never earlier

There is no liquid staking mode.

### 4.2 Boost curve

The lock duration grants a multiplicative boost on reward weight:

```
boost(d) = 10000 + 750·(d/365) + 250·(d/365)²   [basis points]
```

| Lock | Boost |
|---|---|
| 90 days | ~1.020× |
| 1 year | 1.100× |
| 2 years | 1.250× |
| 5 years | 2.000× |
| 7 years | 2.750× |

The quadratic term accelerates reward for long commitments. The curve is
continuous — any day count between 90 and 2555 is valid.

#### 4.2.1 Boost is the price of illiquidity, and it expires on time

The multiplier is compensation for capital the holder **cannot withdraw**. The instant
`block.timestamp >= unlockTime` that capital is liquid again, so the effective commitment is
0 days and the multiplier is 1.00× — regardless of whether stored state has been updated yet:

```solidity
function _effectiveLockDays(UserInfo storage u) internal view returns (uint256) {
    if (u.lockDays == 0) return 0;
    return block.timestamp >= u.unlockTime ? 0 : uint256(u.lockDays);
}
```

Every weight the protocol writes is derived through this function, and every settle pays the part
of a window after `unlockTime` at 1.00× (`_postUnlockAtBase`), so a lapsed commitment is not paid
its historical multiplier for the time after it lapsed. The public views agree:
`lockInfoOf().boostBps` and `getUserInfo().boostBps` report what a position is **paid** at and read
`10000` the moment a lock lapses, while `lockDays` / `unlockTime` continue to report the commitment
on record.

The settle split, the §3.3 sweep and the permissionless pokes each do a different part. The split
prices the lapsed position's own payout at 1.00× from `unlockTime`, whenever it is touched. It
reads the emission curve (time, for pure yield), so where the flow inside a window did not follow
the curve (an emergency halt, a reserve that ran dry, a book that moved, a position that is a
large part of its own denominator) the split is approximate: never above the lapsed share, never
below the 1.00× share, and the rest stays in the reserve. The sweep,
the pokes and the position's own transaction remove its lapsed weight from the reward
denominators; `_resync`, the sole path by which any boost weight is ever written, processes expiry
itself. Between the unlock and that normalisation, positions whose lock is still running share each
window with the lapsed weight and are paid slightly less; the difference stays in the reserve.
Removing the weight at the exact instant needs per-day expiry buckets, which do not fit the
EIP-170 size limit (`docs/KNOWN_ISSUES.md`).

### 4.3 Withdrawal requires full repayment

```solidity
if (u.debt != 0) revert Staking__HasDebt();
```

A position cannot be partially withdrawn while carrying debt. There is no
early-exit-with-penalty path. This removes the incentive to attack the protocol
through partial collateral withdrawal and simplifies the solvency proof.

---

## 5. Lending

### 5.1 Oracle-free LTV

Because collateral and borrowed asset are both BZPX, the Loan-to-Value ratio
needs no price feed:

```
maxBorrow = (staked − currentDebt) × MAX_LTV / 100
```

`MAX_LTV = 50%`. Borrowing is on *effective* stake (net of existing debt).
The cap is measured on the net stake before the borrow (staked − debt), so the
total a position reaches depends on how the borrowing is sliced; a single
borrow from zero debt reaches the most.

A borrow moves at least 1,000 BZPX, so the smallest stake that can borrow is
2,000 BZPX, and 2,000 plus three times the debt once a debt is open. `repay`
and `withdraw` take any amount above zero.

### 5.2 Interest rate model

The protocol uses a kinked interest rate curve:

```
if utilisation ≤ 80%:  rate = R0 + util × S1/WAD
else:                   rate = RK + (util − 0.80) × S2/WAD
```

| Parameter | Value |
|---|---|
| `R0` (base rate) | 1% APR |
| `RK` (kink rate) | 5% APR |
| `S1` (slope below kink) | 5% per unit utilisation |
| `S2` (slope above kink) | 725% per unit utilisation |

Above 80% utilisation the rate rises steeply, incentivising repayment and
disincentivising further borrowing.

#### 5.2.1 Aggregate utilisation cap

`borrow()` additionally reverts (`Staking__UtilTooHigh`) whenever the **aggregate** book after
the borrow would exceed `MAX_PROTOCOL_UTIL_WAD = 75%` — deliberately below the 80% kink. No
act of borrowing, by anyone, can push the whole protocol into the steep interest branch; that
branch remains reachable only through interest erosion over time, which is the scenario it
exists to price. This is defence in depth on top of the per-position LTV bound (§5.1): the
individual bound limits a position, the aggregate cap limits the book. When a repayment brings
utilisation back under the cap, borrowing headroom reopens for every participant — the cap is
a property of the aggregate, not a per-account penalty.

#### 5.2.2 Telemetry never understates distress

If interest erosion ever drives `totalStaked` to zero with debt still outstanding, the naive
utilisation reading (`debt/staked`) is undefined, and an earlier revision reported that
terminal state as floor rate, 0% utilisation, and no invariant violation. The views now
report maximum distress as maximum distress: `utilizationRate` and `getGlobalStats` read
utilisation as `type(uint256).max`, the rate is `simulateRate` of that same reading (which caps
its input at 100%, `WAD`), so it reads the ceiling of the curve, and `auditInvariants` raises
its aggregate-distress bit. No UI reading the published surface can understate the real rate
(`test/fix1102/TerminalDepletionDoors.t.sol`).

### 5.3 Interest accrual

Interest reduces the borrower's `staked` balance (not a separate debt counter).
Accrual is driven by a global per-debt index, `accInterestPerDebt`: each elapsed
window is stamped with the rate its starting state reads (the index is advanced
**before** any write that could move the rate, so no transaction re-prices a window
already elapsed; a book that transacts often picks up the rise of utilisation sooner,
see `docs/KNOWN_ISSUES.md`), the whole book's slice is
debited from `totalStaked` in the same step, and each position is later charged its
share of the index growth it lived through:

```
δ     = rate × elapsed / SECONDS_PER_YEAR          (index advance, WAD)
slice = ⌊totalDebt × δ / WAD⌋                       (global debit)
interest_i = ⌊debt_i × Δindex_i / WAD⌋              (per-user charge, on touch)
```

Of the interest collected:
- **3% reserve factor** → `protocolReserve` (admin can withdraw to immutable treasury)
- **97%** → distributed to pure stakers (debt-free positions) as `accPureYieldPerShare`

Distribution and collection move in the same atomic step, so the ledger never
claims more than the contract holds.

#### 5.3.1 The terminal-distress clamp is coupled to the index

The global debit can never exceed what remains: `slice` is clamped to `totalStaked`.
The hardening round showed that the clamp is only sound if the **index advance is
re-derived from the clamped slice** (`δ = ⌊slice × WAD / totalDebt⌋`) and the debit
then re-derived from that floored `δ` again. Uncoupled, the per-user charges (computed
off the full `δ`) sum to more than was globally debited; re-floored only once, the
rounding dust is debited globally but attributable to no position, `totalStaked` lands
below `Σ staked_i`, and the next liquidation hits a checked underflow — re-freezing
recovery in exactly the state it exists for. With both re-derivations,
`Σ per-user charges == global debit` in every regime, and the healthy (non-clamped)
path is bit-identical to the original arithmetic.

When a single position's charge exceeds its remaining stake, the position pays what
it has and the uncollectible shortfall is recorded as `totalBadDebt` while being
restored to `totalStaked` (finding C-03) — keeping `totalStaked == Σ staked_i` true,
which the utilisation reading, the solvency views, and the emergency haircut (§7.6)
all depend on. The floor-free `conserves` identity (§2.2) is what lets this
reclassification pass the guard: `+shortfall` on `totalBadDebt` (left side) matches
`+shortfall` on `totalStaked` (right side).

### 5.4 Liquidation

A position is liquidatable when:

```
debt × 100 ≥ stake × LIQ_THRESHOLD   (LIQ_THRESHOLD = 95)
```

The liquidator (or the beneficiary of an autonomous sweep) receives a 5% bonus
above the debt amount, seized from collateral:

```
seized      = min(debt + bonus, stake)
keeperBonus = seized − debt
leftover    = stake − seized
```

Any shortfall (`debt > stake`) is first covered by `protocolReserve`, with the
remainder recorded as `totalBadDebt`.

---

## 6. Emission

### 6.1 Schedule — 8-year emission: a linear base plus a biennial-halving bonus, closed-form O(1)

**One contract, on Base only.** Staking is one deployment of this contract, on Base only, with
135,000,000 BZPX of emission. Its `TOTAL_REWARDS` cap on `fundEmission` bounds what it can emit:
no more than 135,000,000 BZPX. Everything in this section describes that one contract.

```
TOTAL_REWARDS          = 135,000,000 BZPX                     (the fundEmission cap)
BASE_REWARDS           = 90,000,000 BZPX                     (the linear base, flat over the programme)
HALVING_SERIES         = 48,000,000 BZPX                     (the series S the bonus is cut from)
HALVING_PERIOD         = 2 × 365 days
EMISSION_PERIODS       = 4
EMISSION_LENGTH        = EMISSION_PERIODS × HALVING_PERIOD   (2,920 days: the programme closes after 8 years)
INITIAL_REWARD_PER_SEC = base rate + first-period bonus rate ≈ 0.7373 BZPX/s   (23.25M per year)
```

The emission has two parts. The **base** is 90M spread evenly over the 8 years, 11.25M per year,
and it never changes. The **bonus** is 45M cut into four 2-year periods; period `p` (0-indexed)
emits `(S / 2) >> p`, so the bonus is 24M, 12M, 6M and 3M (12M, 6M, 3M and 1.5M per year): it halves
every two years (biennial halving). Only the bonus halves; the total rate does not. The bonus
periods sum to 45M **exactly by construction**: `S − (S >> 4) = 48M − 3M = 45M`, and with the base
`BASE_REWARDS + S − (S >> 4) = 90M + 48M − 3M = 135M = TOTAL_REWARDS`.

| Years | Base per year | Bonus per year | Total per year | Per 2-year period | Cumulative at the end |
|---|---|---|---|---|---|
| 1–2 | 11.25M | 12M | 23.25M | 46.5M | 46.5M |
| 3–4 | 11.25M | 6M | 17.25M | 34.5M | 81M |
| 5–6 | 11.25M | 3M | 14.25M | 28.5M | 109.5M |
| 7–8 | 11.25M | 1.5M | 12.75M | 25.5M | 135M |

Cumulative emission is a closed form — one division, two shifts, three
multiplications; no loop, no oracle, no exp/log:

```
emitted(t) = RB · dt + (S − (S >> p)) + (R0 >> p) · (dt − p·PERIOD),
dt = t − start,     p = ⌊dt / PERIOD⌋,     RB = BASE_REWARDS / EMISSION_LENGTH,
R0 = (S / 2) / PERIOD     (clamped at BASE_REWARDS + S − (S >> 4) = 135M from year 8 on)
```

The accumulator integrates the **delta** of this curve per window, so every
property of the previous linear schedule (determinism, no backlog capture,
skipped windows staying in reserve) carries over unchanged. The curve is
exposed on-chain as `emittedAt(timestamp)` so anyone can verify it for free.

The programme hard-closes after 4 full periods (8 years) at exactly `TOTAL_REWARDS`, with no
tail: the bonus steps down at the end of years 2, 4 and 6, and the rate steps from 12.75M per year
to zero at year 8, and from there real yield (borrow interest) carries on. The per-second rates
are floored, and the remainders are folded into the curve as upward steps of dust: 3,264,000,
1,632,000 and 32,352,000 wei of bonus at the three turns, then 47,712,000 wei of bonus and
43,776,000 wei of base at the close, so the curve is strictly increasing inside the programme and
reads exactly `TOTAL_REWARDS` at the close, to the wei. What the schedule could not
distribute (windows with an empty or throttled pool, or frozen by an emergency) is recoverable to
the treasury via `sweepUndistributedEmission`, pro-protocol, never pro-user, and only
while the contract still reads solvent after the sweep: a residue the pot needs to cover what it
owes stays in the pot.

Why a base plus a halving bonus: a flat schedule ends abruptly at its full rate, and the
mercenary-capital exodus at linear cliffs is well documented. A pure halving in four 2-year
periods would put 72M of the 135M in the first two years and 9M in the last two. The linear base
holds the first period at 46.5M and the last at 25.5M (23.25/12.75 ≈ 1.82x), so the schedule is front-loaded
without being starved at the end, and the close steps down from 12.75M a year, against 23.25M a year
at the opening.

Rewards are distributed pro-rata to `totalBoostedEffective` (stake × boost,
net of debt) via the standard accumulator pattern.

`fundEmission` is **incremental**: the admin may call it multiple times, and a running counter
`totalEmissionFunded` is hard-capped at `TOTAL_REWARDS`. This removes the one-shot deploy risk
(a wrong first amount is no longer irreversible) while still bounding total emission. Each call is
conservation-safe — the contract's balance and `rewardReserve` rise by the same amount.

### 6.2 Deterministic emission (no backlog capture)

When `totalBoostedEffective == 0` (no stakers), the accumulator is not updated
but `lastRewardTime` **is** advanced:

```solidity
if (tbe == 0 || emergencyMode) { lastRewardTime = block.timestamp; return; }
```

A latecomer who stakes after an empty period receives zero rewards for that
period. The emission that passed during the empty window stays in `rewardReserve`
and is not paid later: each window releases exactly the curve's own delta
(`_windowReward`), never the reserve itself. What stays is recoverable to the
immutable treasury after the close through `sweepUndistributedEmission`. This
prevents the incentive to wait for backlog accumulation.

---

## 7. Security Properties

### 7.1 No oracle attack surface

The protocol has no price feed. There is nothing to manipulate.

### 7.2 No admin sweep of principal

`withdrawReserve()` is bounded by `protocolReserve` and can only send to the
**immutable** `treasury` address. The admin cannot access staked principal. The
withdrawal is refused when the contract would read breached after it: once interest has
outgrown what the borrowers' stakes hold, the reserve can be what still covers every claim.
The book is accrued to the current block first, so the cap and the breach read are those of
now, not of the last transaction that touched it.

### 7.3 Reentrancy

Every function that transfers tokens carries OpenZeppelin's `nonReentrant`;
`maintStep` and `lockStep` accept only the contract itself, so they run only
inside a guarded entry point.
All token settlements follow CEI (Checks-Effects-Interactions): the debt/credit
is written to storage before the token transfer.

### 7.4 Flash-loan guard

A minimum of `MIN_DEPOSIT_BLOCKS = 10` blocks must pass between a deposit (or
a repayment that clears debt) and a withdrawal, claim, or lock operation. This
prevents same-transaction or same-block flash-loan attacks. The flash-loan
delay restarts whenever a position's debt returns to zero: on a full `repay`
and on a liquidation that leaves a remainder.

### 7.5 Single-writer boost accounting

`_applyBoost` is the **only** function that writes to `totalBoostedEffective` and
`totalBoostedPure`. It uses plain checked arithmetic:

```solidity
totalBoostedEffective = totalBoostedEffective
                      - u.trackedBoostedEffective
                      + newBE;
```

If `totalBoostedEffective < u.trackedBoostedEffective`, the subtraction reverts.
This is the correct behaviour: it would mean the global total has drifted below
a single user's contribution, which is impossible in correct operation. A revert
here signals a real bug, not a DoS.

### 7.6 Emergency paths

Two halt paths exist:

| Path | Trigger | Restriction |
|---|---|---|
| `declareEmergency()` | GUARDIAN discretion | Any off-chain reason |
| `tripBreaker()` | `_hardBreach()` proven on-chain | Objective insolvency only |

Both are **pull-only**: `emergencyWithdraw()` returns a user's net equity
(`staked − debt`), scaled down pro-rata when the pot cannot cover every claim.
No admin can sweep funds. Recorded bad debt is recapitalised by anyone through
`absorbBadDebt(amount)` (protocol reserve first, then the caller's tokens, capped at
the loss); once the breach clears the admin may cancel the emergency.

A position whose accrued debt has outgrown its stake has no net equity: its emergency exit
pays nothing, closes the position and records the debt beyond the stake as bad debt. Every
open position can therefore be closed by its own exit, and once every exit has run and
`absorbBadDebt` has recapitalised the recorded loss, the contract reads solvent with no raw
transfer into it.

While the contract reads breached, emission is not paid at par from the short pot by the
paths that stay open (`repay`, `liquidate`, the lock pokes): the amount a position earned is
kept as a deferred credit, still shown by `pendingRewards`, and paid by the first settlement
after the breach clears. A settlement reads the breach after the position's own loss: it
attributes the position's interest first, and counts the part of the position's debt that its
stake and the reserve cannot cover, which a liquidation records as bad debt. So a transaction that
opens a breach through the paid position's own loss (its interest outgrowing its stake, or its
liquidation, direct or by a maintenance sweep) defers that position's emission too. The
maintenance sweep runs before the caller's settlement, so a loss it books on another position
is read the same way: the caller of the transaction that books it is paid no emission or pure
yield at par.

In a **breached** emergency the contract may physically hold less than the sum of
net equities. Paying full equity first-come-first-served would let early exiters
drain the pot and leave late (and pure) stakers with nothing. `emergencyWithdraw`
therefore scales the payout by the physical pot when — and only when — a real
shortfall exists:

```
payout = equity × pot / claims        (iff pot < claims)
```

where `pot` is the contract's raw balance and `claims` is the sum of remaining net
equities. The fraction is **exit-order invariant** on a book whose pot does not increase
between exits (neither `absorbBadDebt` nor `fundEmission`): each exit removes `payout` from the pot and `equity` from the claims, so
`pot/claims` is unchanged for everyone who follows — no advantage to racing the exit queue.
`absorbBadDebt` and `fundEmission` both stay open in an emergency, and either raises the
pot that later exits divide, so a pot increase between two exits pays the later one more. In solvent operation `pot ≥ claims`,
the scale factor is ≥ 1, and every exit pays full equity exactly as before.

Accrued-but-unpaid rewards, including any emission deferred under a breach, are
**forfeited** on an emergency exit (the hatch does no reward maths by design). The forfeited amount remains inside the `totalRewardDistributed −
totalRewardsPaid` term of `owed()`, so post-emergency the ledger *overstates* what it owes —
i.e. the error is in the **conservative direction**: the protocol can only look *less* solvent
than it really is, never more. The corresponding tokens stay in the contract as unclaimable
surplus backing: no function pays them out (`sweepUndistributedEmission` reaches only
`rewardReserve`), and in a breached emergency they stay in the `pot` the haircut divides
(`test/fix1102/EmergencyForfeitStaysOwed.t.sol`).

`cancelEmergency()` requires ADMIN role and that `_hardBreach()` is currently
false. This prevents cancelling while the breach still exists.

### 7.7 Token assumption (deploy invariant)

The protocol assumes BZPX is a **standard, well-behaved ERC-20**:

- **No receiver blacklist / freeze.** A token that can refuse to pay a specific address (USDC-style)
  could otherwise make a borrower un-liquidatable on the direct keeper path. The autonomous path
  is already defended (the `maintStep` try/catch isolates such a position — §3.2), but the direct
  `liquidate(user)` path would revert for the keeper.
- **No transfer pause that can trap the protocol.**
- **No fee-on-transfer / rebasing.** The conservation identity assumes the amount sent equals the
  amount received. A fee-on-transfer token would break the `Δbalance == Δowed` equality.
- **No reentrancy beyond what `nonReentrant` covers.** Transfer hooks are tolerated (every public
  entry-point is `nonReentrant`), but a token actively designed to corrupt accounting is out of scope.

BZPX itself is outside the scope of this repository (`docs/KNOWN_ISSUES.md`), so these properties
are listed as explicit deploy invariants, for BZPX and for any fork or re-deployment against a
different asset.

---

## 8. Mathematical Notation Summary

| Symbol | Solidity | Description |
|---|---|---|
| B | `rawBalanceOf(bzpx, address(this))` | Physical balance |
| S | `totalStaked` | Sum of all staked amounts |
| D | `totalDebt` | Sum of all borrowed amounts |
| RR | `rewardReserve` | Unfunded emission |
| PR | `protocolReserve` | Protocol revenue |
| RD | `totalRewardDistributed` | Cumulative emission distributed |
| RP | `totalRewardsPaid` | Cumulative rewards paid out |
| BD | `totalBadDebt` | Recorded liquidation losses |
| O | `_owed()` | `S − D + RR + PR + (RD − RP) − BD` |

**Conservation (floor-free form, as enforced by `conserves`):**
`B + D + BD = S + RR + PR + (RD − RP)` — every term a plain non-negative state
variable; the guard compares the delta of the two sides (§2.2)

**Solvency:** `B + DUST ≥ O`

**Breach:** `B + DUST < O`

---

## 9. Test Coverage

The protocol is tested by two complementary suites:

### 9.1 Offline real-EVM harness

`test/run.mjs` — runs on Node.js using `@ethereumjs/vm` (no Foundry, no network):

- **80 checks across 18 scenarios**
- Boost curve exact values
- Mandatory lock (min, max, countdown cap)
- Extends-only top-up
- Per-wallet cap
- LTV boundary (exact limit and above)
- Withdraw requires debt == 0
- Flash-loan guard
- Interest accrual over 91 days
- Direct liquidation
- Autonomous liquidation (triggered by third-party tx)
- Emission distribution
- No-backlog capture (latecomer receives 0 for empty period)
- Emergency (declare → emergencyWithdraw → net equity)
- tripBreaker only on insolvency
- Access control (admin, guardian, anonymous)
- Standalone lock extension and expiry
- Solvency across a long mixed sequence

### 9.2 Foundry fuzz + invariant suite

`test/BlazePhoenixStaking.t.sol`:

- **12 unit tests** mirroring the JS suite (incl. incremental funding cap)
- **6 stress tests**:
  - `test_stress_gasExhaustion_maintMax` — fuzz: budget ≤ `MAINT_MAX_SCAN`, deposit gas bounded
  - `test_stress_timegap_budgetCap` — fuzz: budget clamped across 0..365-day gaps
  - `test_stress_solvency_maxKinkUtilization` — solvency + repayability under high utilisation
  - `test_stress_reentrancy_maliciousToken` — `nonReentrant` blocks a reentrant borrow hook
  - `test_stress_blacklist_maintenanceResilient` — a blacklisted borrower cannot DoS the sweep
  - `test_stress_lockerRegistryFlood_boundedAndSelfDraining` — fuzz: a 20..60-deep expired locker
    backlog keeps per-tx gas bounded and drains from organic flow alone
- **Hardening regressions** — `HardeningH04_UtilCap.t.sol` (LTV-first revert ordering, the
  exact 75% boundary borrow landing and one token more refusing, headroom reopening on another
  borrower's repay) and `HardeningH05_EmergencyHaircut.t.sol` (pro-rata haircut engages only on
  a real shortfall, exit-order invariance, solvent exits unchanged). The terminal-distress
  clamp coupling (§5.3.1) is pinned by the JS attack suite's single-window self-liquidation
  scenarios, whose odd-ratio books (1,000,000/499,000) exercise the rounding-dust path that
  exactly-dividing books cannot reach.
- **BP-2026-001 regression** — `test_StaleBoost_*` (Foundry) and `test/boost.mjs` B1..B10 (JS).
  B1 uses only the v3.0.0 ABI, so it runs verbatim against the vulnerable contract and fails there
  on the reported divergence itself (idle:active yield ratio 1.25× and a 2.25M denominator, against
  the corrected 1.00× and 2.0M) rather than on a missing function.
- **7 invariants** under random action sequences (Foundry's invariant runner, with the
  configuration in `foundry.toml`):
  - `invariant_solvent` — `isSolvent()` always true
  - `invariant_conservationBit` — bit 0 of `auditInvariants()` never set
  - `invariant_boostBounded` — bit 4 of `auditInvariants()` never set: boosted denominators within `(stake + interest accrued) × maxBoost / base`, the pure one within the effective one
  - `invariant_backingCoversOwed` — `backing + dust ≥ owed` always
  - `invariant_everyLiveCommitmentIsTracked` — no live lock escapes the locker registry (a lock the
    engine cannot see is the original stale-boost bug returning)
  - `invariant_lockRegistryHasNoDuplicates` — the registry is a set, not a bag
  - `invariant_staleBoostExcessIsBounded` — transiently stale weight stays inside the
    `stake × maxBoost` envelope

**Result:** on the merge of pull request #32 the Foundry suite ran 427 tests green in CI, and the
nine real-EVM suites of 9.1 gate the same build.

---

## 10. Deployment Parameters

| Parameter | Value |
|---|---|
| Solidity | 0.8.28 |
| Optimiser | enabled, 200 runs |
| viaIR | required (stack depth) |
| Licence | BUSL-1.1, Change Date 2030-06-01 |

**Constructor arguments:**

```solidity
constructor(address bzpx_, address treasury_, uint256 cellCap_)
```

- `bzpx_` — the BZPX token address (immutable after deploy)
- `treasury_` — sole destination for protocol reserve withdrawals (immutable)
- `cellCap_` — the most one custody address may hold: the token's per-wallet cap, read from the
  token at deployment (`type(uint256).max` for a token without one)

`script/Deploy.s.sol` launches the contract in two runs, one that creates and one that pays. The
first, `Deploy`, creates the contract and then names the roles:
1. It grants `GUARDIAN_ROLE`, which can call `pause()` and `declareEmergency()`. The constructor
   grants it to nobody.
2. It grants `ADMIN_ROLE` and `DEFAULT_ADMIN_ROLE` to a second wallet. The wallet that deploys has
   both from the constructor.

`Deploy` moves no BZPX and approves none. The address it created is then written in the script, in
`launched()`. The second run, `FundTranche`, calls `fundEmission(amount)` with the first tranche, at
most the token's per-wallet cap. It pays only the contract that `launched()` names, and only if no
role is missing in it. `ReadBack` signs nothing: after each run it reads the contract from the
network and compares it with the parameters.

Funding is **incremental**: `FundTranche` pays each later tranche too, with cumulative funding
hard-capped at 135,000,000 BZPX. The emission clock starts in the block that creates the contract.

---

## 11. Licence

BUSL-1.1. See [LICENSE](../LICENSE).

On **2030-06-01** the Licensed Work converts to **GNU General Public License v2.0
or later**. Until that date, the Additional Use Grant permits use for any purpose
other than offering a competing staking, lending, or liquidity-mining service to
third parties.
