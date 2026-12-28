# Version history & completeness map

This file tracks exactly what changed across the three versions so nothing is silently lost
between them.

## Summary

| Version | Contract | MathLib | Theme |
|---|---|---|---|
| v1 | `1.1.0` | `1.0.0-staking` | Feature-rich; offline audit only; admin sweep + admin liquidation |
| v2 | `2.1.0` | `2.0.0-staking` | Security core: on-chain conservation guard, permissionless liquidation, no backdoor |
| v3 | `3.0.0` | `3.0.0-staking` | v2 core **+** fully autonomous maintenance **+** public solvency proofs |
| v3.1 | `3.1.0` | `3.0.0-staking` | v3 **+** lock expiry priced against the clock **+** the locker maintenance window |
| **v4 (final)** | **`4.0.0`** | **`3.0.0-staking`** | v3.1 **+** final tokenomics: 90M 8-year emission (linear base plus a biennial-halving bonus), closed-form O(1) |
| **v4 hardened** | **`4.0.0`** | **`3.0.0-staking`** | v4 **+** terminal-distress round: floor-free `conserves`, index-coupled clamp, 75% aggregate util cap, pro-rata emergency haircut, honest telemetry |
| **v4 135M** | **`4.0.0`** | **`3.0.0-staking`** | v4 hardened **+** the emission moves to 135M over the same 8 years and the same curve; one contract, on Base only |
| **v4 custody** | **`4.0.0`** | **`3.0.0-staking`** | v4 135M **+** BZPX held in cells under the token's per-wallet limit, 15M BZPX per staker, payments a full wallet cannot take are kept for it; the launch is two runs of one script |

v3 = **v2 base**, with the two requested additions and the useful UX views that v2 had dropped
from v1 re-added.

---

## A deposit or a borrow moves at least 1,000 BZPX (December 2026)

Before any deployment and with `VERSION` unchanged. `deposit` (a new stake or a top-up) and `borrow`
refuse an amount below 1,000 BZPX with a new error, `Staking__BelowMinimum`. Zero is one of those
amounts: `deposit(0)` and `borrow(0)` reverted with `Staking__ZeroAmount` and now revert with
`Staking__BelowMinimum`.

- `repay`, `withdraw`, `lock`, `liquidate` and `emergencyWithdraw` have no minimum. `repay(0)` and
  `withdraw(0)` still revert with `Staking__ZeroAmount`.
- `maxBorrowOf`, and `maxBorrowAvailable` in `getUserInfo`, publish 0 when the room is below 1,000 BZPX.
  `remainingStakeCapacity` still publishes the distance to the wallet limit as it is.
- The minimum is a private constant, `MIN_ACTION_AMOUNT`. It bounds the call, not the balance: a
  partial `repay` or `withdraw` can leave less.

`docs/KNOWN_ISSUES.md` says what follows for a small stake and for a wallet near its limit. New:
`test/fix1125/MinimumActionAmount.t.sol` (where the minimum is) and
`test/attack/MinimumActionAttack.t.sol` (what it cannot be used for). Runtime: 24,573 bytes, 3 under
the EIP-170 limit.

## The deploy script funds in tranches and names every role (December 2026)

Before any deployment. This part changes no contract; the custody below does. BZPX lets an ordinary wallet hold 2.5 % of
the supply (25M), so the old `script/Deploy.s.sol`, which asked one wallet for the whole 135M, could
not run with the live token; its test was green because the mock token had no limit. The script is
now three steps: `Deploy` (the contract, the guardian and a second admin wallet; it moves no BZPX
and approves none), `FundTranche` (one tranche, the first one too, checked against the wallet's
balance, the token's limit and the days of emission it leaves in the reserve) and `ReadBack` (signs
nothing: reads the contract from the network and compares it with the parameters).
`GUARDIAN_ADDRESS`, `ADMIN_ADDRESS` and `FUNDED_TOTAL_BZPX` are new, and a missing parameter stops
each step by its name.

Two lines of the script are filled in by a commit each: `launcher()`, the wallet that launches,
before the first run, and `launched()`, the contract `Deploy` created, before the first tranche. No
step goes on while `launcher()` is empty, and `FundTranche` pays only the contract `launched()`
names, once no role is missing in it.

More things stop a step before it signs: an address that is not written with the capitals of its
checksum, one that is the token's own, code in the wallet that launches when it is the one that
signs, and another contract of that wallet that already holds a tranche. `FundTranche` shows what
the signing wallet holds and how much more the token lets it receive: one wei sent there by a
stranger is enough for the token to refuse a transfer of the whole limit.

New: `test/DeploySteps.t.sol` (39 tests on a mock that enforces the limit; 37 of them are written to
run on the live token too, `test/fork/DeploySteps.fork.t.sol`), `test/DeployParameters.t.sol` (the
environment) and, with the older ones on the emission pin, 107 mutants of the script in
`.github/scripts/mutants.py`. `test/assurance/RenounceOrder.t.sol` gives up every role in the two
orders, and `test/deep/LongTailExits.t.sol` holds the figures `docs/KNOWN_ISSUES.md` gives for a
loan nobody touches for decades.

## Custody in cells, for a token that limits what a wallet holds (December 2026)

Before any deployment and with `VERSION` unchanged. BZPX lets an ordinary address hold 2.5 % of the
supply (25M), and the staking has to hold more than that. Its BZPX now lives in cells, each holding at
most `cellCap`:

- `src/BlazePhoenixCustody.sol`, a linked library, fills the top cell, opens the next one when it is
  full, and pays from the top down. `src/BlazePhoenixCell.sol` is one such address: it approves the
  staking when it is created, and no function of it moves a token.
- The constructor takes a third argument, `cellCap_`, the token's per-wallet cap at deployment
  (`type(uint256).max` for a token without one). `backing()` is the sum of the live cells, less what is
  set aside for a receiver or belongs to nobody.
- A payment that the receiver's wallet cannot hold no longer refuses the exit. What fits is delivered
  and the rest is kept in the receiver's name, to be collected with `claimRewards`, or with
  `emergencyWithdraw` while an emergency is active. That second way closes the position that is left and
  gives up its unpaid rewards; if the emergency is cancelled, `claimRewards` works again. The
  events of an exit give the whole amount; `Parked` gives what is still kept for the receiver.
- `MAX_STAKE_PER_WALLET` moves from 30,000,000 to 15,000,000 BZPX, below the token's limit, so that a
  whole position fits in a wallet with that much room. In one with less, the rest is kept as above.
- `tripBreaker` and `syncEquity` are `nonReentrant`: the book is never judged in the middle of a transfer.

The emission, the interest and the liquidation rules do not change. `docs/KNOWN_ISSUES.md` says what a
plain transfer to the staking address or to a cell does. New: `test/livetoken/`, `test/deep/` and
`test/fork/`, which run the contract on a mock with the token's limit and, with an RPC, on the live BZPX.

## The emission moves to 135M over the same 8 years (December 2026)

Revised 2026-12-09, before any deployment and with `VERSION` unchanged. The budget moves from 90M
to **135M BZPX**, deployed as **one contract, on Base only**. The shape is unchanged: a linear
base plus a bonus that halves every two years, four 2-year periods, closed-form O(1), no tail.
Every term is 1.5 times the 90M one:

- `TOTAL_REWARDS` = 135,000,000e18, `BASE_REWARDS` = 90,000,000e18 (11.25M a year),
  `HALVING_SERIES` = 48,000,000e18; the bonus is `S − (S >> 4)` = 45M, paid as 24M, 12M, 6M
  and 3M per period (12M, 6M, 3M and 1.5M a year).
- Base plus bonus is 23.25M a year in years 1–2, 17.25M in years 3–4, 14.25M in years 5–6 and
  12.75M in years 7–8: 46.5M, 34.5M, 28.5M and 25.5M per period. The first-to-last ratio stays 31/17.
- Rates, floored: `RB` = 356,735,159,817,351,598 wei/s, `R0` = 380,517,503,805,175,038 wei/s,
  `INITIAL_REWARD_PER_SEC` = 737,252,663,622,526,636 wei/s.
- Folds: the floored bonus rate leaves 3,264,000 / 1,632,000 / 32,352,000 wei at the three
  2-year turns (`R0` is even but not divisible by 4, so the third and fourth periods floor half a
  wei and three quarters of a wei a second more); the close folds the last bonus remainder
  (47,712,000 wei) and the floored base's (43,776,000 wei), so `emittedAt` reads exactly 135M at
  the end.
- The `unchecked` bound in `_emittedAt` is now < 1.7e26 < 2^88.

No logic, storage, ABI or event changes: three constants, the comments that quote them,
`script/Deploy.s.sol` (`EMISSION` = 135,000,000e18) and the mutant targets. Every pinned value
in the suites was recomputed from the closed form and re-pinned; the campaign replicas
(`EmissionCurveGap`, `ResidueDecomposition`) assert relations at the same coordinates instead of
re-pinned literals: the gap is 3/2 of the 90M maximiser to 2e9 wei, and the residue decomposes
to within DUST.
New: `test/assurance/Emission135MEdges.t.sol` (17 tests: t = 0, 1 s, each turn ±1 s, the close,
t ≫ 8 years, the funding cap −1/+1 wei per entry point, partial funding, same-block actions,
the 2555/2556-day lock edge, 1 wei, the minimum weight, a sweep that lists every failure and a
seeded walk, `E135_SEED`/`E135_STEPS`).

Measured: the full suite passes, 618 of 618 tests in 90 suites (the default `E135_SEED=20261209`,
`E135_STEPS=120`), and the Node real-EVM harness passes 9 of 9 suites. Runtime: 24,476 bytes, 100
under the EIP-170 limit.

## Bit 4 of `auditInvariants` reads the boost bound that holds on every clock (November 2026)

No ABI change; the meaning of one public view changes. Bit 4 compared the boosted weights with
`totalStaked x maxBoost`. The global interest debit lowers `totalStaked` at once, while a
position's weights keep the equity of its last resync, so the bit read set on a correct idle
book (60 max-boost borrowers, 30 and 60 years, accumulator equal to the sum of the tracked
weights). It now reads
`totalBoostedEffective * BOOST_BASE > (totalStaked + totalInterestAccruedGlobal) * boostByDays(MAX_LOCK_DAYS)`
or `totalBoostedPure > totalBoostedEffective`: stored stake plus all interest ever debited covers
the stake of every build, so the bit cannot read set on a correct book, idle, after an
attribution that no resync follows, or in an emergency after `syncEquity`. It is an upper bound,
not an equality, and it widens with the interest accrued (`docs/KNOWN_ISSUES.md`).

Pinned by `test/hardening/AuditBit4Clock.t.sol` (11 tests: the bit stays clear when unattributed
interest exceeds the debt at 30 and 60 years, on the carrier, emergency and fuzz books; the guard
fires one wei above the bound with and without interest accrued).

Measured: `auditInvariants` costs 1,977 gas more (one more cold read and one `boostByDays`).
Runtime: 24,574 bytes, 2 under the EIP-170 limit (24,561 before: 13 bytes for the bound).

---

## The batch poke books its caller's loss before the window it carries (November 2026)

No ABI change. `pokeExpiredLocks` carries the borrower window with its caller as the beneficiary
of every seizure the window makes, and that window reads `_hardBreach()` before it pays the
keeper bonus at par. The batch attributed the positions it names, not its caller: a caller whose
own interest had run past its stake was paid the bonus out of a pot that its own loss, booked by
its next transaction, left short. `pokeExpiredLocks` now runs `_attributeFirst(msg.sender)` right
before `_sweepBorrowers`, the order `_autoMaintain` already keeps for every other entry
(LOSS-FIRST): the caller's own loss is booked first, the window's seizures read it, and the bonus
stays in `protocolReserve`. A caller without debt is not touched; the lock window is still not
re-run (the batch normalises by name). `liquidate`, the direct seizure, books its caller's own
loss the same way before it seizes: `_attributeFirst(msg.sender)` right after `_updateGlobal`,
so the `_hardBreach()` the bonus is read against includes it.

Pinned by `test/hardening/MaintenanceBeforePayment.t.sol`
(`test_LOSSFIRST_theCarriersOwnLossIsBookedBeforeTheBatchPokesSeizureBonus`, red at `df0b092`;
`testFuzz_LOSSFIRST_everyBatchShapeBooksTheCarriersLossBeforeTheSeizureBonus` over every shape of
the batch, names, order and duplicates, read from the event order and the seizure's
`keeperBonus`; and the control `test_LOSSFIRST_documents_aDebtFreeCarriersBatchPokeIsStillPaidTheSeizureBonus`,
green before and after; `test_LOSSFIRST_theCarriersOwnLossIsBookedBeforeItsOwnLiquidationsBonus`,
red at `2ad030d`, with its control `test_LOSSFIRST_documents_aDebtFreeKeepersLiquidationIsStillPaidTheBonus`).
Two entries in the mutant register pair the attributions; the two entries that pin the order and
the clock of the batch were re-targeted to the new text.

Measured: a debt-free caller's batch costs 236 gas more when it names the caller and 2,236 more
when it does not (one cold read of the caller's debt); a batch that carries no borrower window
costs the same; a borrower's batch books the attribution its next transaction would have booked.
A debt-free keeper's `liquidate` costs 2,236 gas more (the same cold read of the keeper's debt).
Runtime: 24,561 bytes, 15 under the EIP-170 limit (24,543 before: 9 bytes for the batch, 9 for
`liquidate`).

---

## An attribution refreshes the position's equity (November 2026)

No ABI change. `totalPositiveEquity`, the denominator of the pro-rata emergency haircut, is the sum
of every position's `trackedEquity`, and `_applyBoost` is the one writer of both. A settle reaches
it through `_resync`. An attribution that no settle follows now reaches it too: `_attribute`
charges the position's interest (`_accrueInterestFor`) and refreshes its summand at unchanged
weights, and it is the body of `syncEquity` and what `_attributeFirst` runs for the caller of
`pokeExpiredLock` and for every position `pokeExpiredLocks` names. The property, EQUITY-FRESH:
when a transaction ends, the accumulator is the sum of the stored `max(staked − debt, 0)`, before
an emergency and after every `syncEquity` and every exit inside one, so a breached haircut pays
each exit `equity · pot / Σ equity` in every exit order. The refresh moves no weight, no reward
debt and no checkpoint, and adds no revert. The refresh sits at the caller of the attribution and
not in `_accrueInterestFor`, whose other callers already reach `_applyBoost` in the same
transaction (`SHARED_QUANTITIES.md`, `trackedEquity`).

Pinned by `test/hardening/AttributionRefreshesEquity.t.sol` (twenty-one tests; seventeen are red at
`9731e05`, the other four are the controls and the walks through the two emergency doors, green
there by design): `trackedEquity` and the accumulator are read against raw storage after each poke
door (the caller, a self-named batch, a batch under a guardian pause, twelve borrowers past the
window, a refused `lockStep`, the second either side of the unlock, a borrower with no lock of its
own by each door), and every exit order is paid the oracle after a trip at the same timestamp.
Two stateful campaigns in `test/InvariantsFullSurface.t.sol` check the accumulator against the
stored sum after every call, one over ordinary traffic and one that enters an emergency and exits
through it (256 runs of 500 calls each by default). Seven entries in the mutant register pair
these readings.

Measured: a borrower's own `deposit`, `borrow`, `repay`, `claimRewards` and `lock` cost 2,238 gas
more; `pokeExpiredLock` called by a borrower, 13,838 more; `pokeExpiredLocks` over thirteen named
positions, twelve of them borrowers, 44,456 more. `withdraw`, `claimPureYield` and `liquidate`,
and every call by a debt-free caller with the borrower sweep it carries, cost the same as before.
Runtime: 24,543 bytes, 33 under the EIP-170 limit (24,538 before).

## Reward debts round up; attack suite (November 2026)

No ABI change. `_checkpoint` now rounds `rewardDebt` and `pureYieldDebt` up (`_wadUp`), in the
protocol's favour. A floored debt handed the position the dropped fraction (< 1 wei) at every
resync, and with a dust denominator the accumulator's own floor left nothing to absorb it. Rounded
up, each constant-weight segment pays floor(w·A1) − ceil(w·A0) ≤ w·(A1 − A0), so the sum paid in a
window stays within the sum distributed. Pinned by `test/attack/DebtRoundsUp.t.sol` (eight tests,
red at `1f54743` with the debts floored; one of them pins that an exact product is not bumped),
with four mutants; the register row is in `SHARED_QUANTITIES.md`.

The same round adds `test/attack/`: `EmissionAttack.t.sol` (eleven tests),
`EmissionShareInvariant.t.sol` (two) and `HookTokenReentrancy.t.sol` (a hook token that re-enters
every external door of the contract from inside its transfer), and
`test/hardening/EmissionResidueOrigin.t.sol` (six tests: where the emission left in `rewardReserve`
comes from, and that only the admin's `sweepUndistributedEmission` reaches it, only to the treasury,
only after the close). The deploy script funds its own amount, pinned to the deployed
`TOTAL_REWARDS()`, and any difference fails the run in simulation (`test/DeployEmissionPin.t.sol`,
five tests, four mutants). A further mutant pins the keeper bonus of a seizure to the seized
equity. The mutation harness reports a mutant whose tree does not compile as a void verdict, never
as INERT. The 90M schedule is described under v4 below; the solvency views read as lower bounds
under the next entry.

Measured in CI on the merge of pull request #32: 427 Foundry tests green, 235 mutant targets found
by `check_targets.py`, runtime 24,538 bytes, 38 under the EIP-170 limit of 24,576.

## Losses before payments inside the sweep (November 2026)

No ABI change. LOSS-FIRST put every loss the maintenance sweep books ahead of the caller's own
payments, but not ahead of the sweep's own. The borrower window paid each position it settled as
it went, so a position settled early in the window was paid out of a pot that a later step of the
same window left short; the lock window, which runs after it, could pay one position and then
attribute a lapsed borrower's loss; and the caller's own interest was attributed only after the
sweep had paid. Now the caller's interest, and that of the positions `pokeExpiredLock` and
`pokeExpiredLocks` name, is attributed before anything is paid; the borrower window credits what
it settles (`_rewardDeferred`, paid by the position's next settlement outside the window); and the
lock window acts on a lapsed borrower only once its interest is attributed. The keeper bonus of a
seizure is still paid inside the window (`docs/KNOWN_ISSUES.md`). Pinned by
`test/hardening/MaintenanceBeforePayment.t.sol` (seventeen tests, red at `35dc558`; two replay one
transaction in every order of the borrower registry and of the batch, and each user is paid the
same in all of them; an eighteenth documents the keeper bonus, capped at the seized equity, that
the window still pays at par) and `test/fix1102/SelfCarrierNormalisation.t.sol`, with fourteen
mutants. The solvency views now say they are lower bounds (NatSpec only): `owed()`, `solvency()`
and `isSolvent()` read a loss not yet recorded only in part, and can read solvent with no deficit
until the borrower window reaches the position (`docs/KNOWN_ISSUES.md`); pinned by
`test/hardening/UnbookedLossReadIsALowerBound.t.sol`, with a fifteenth mutant; the same two books
run again with the emission reserve live at the breach, where the read nets it with the protocol
reserve and the caller's emission is deferred with her pure yield, with two more mutants.
Runtime: 24,489 bytes, 87 under the EIP-170 limit (24,299 before).

## One reading per question (November 2026)

No ABI change, no behaviour change. Three readings that each view wrote for itself are now one
primitive each, the view being the only coordinate: the page of the locker registry
(`_lockerPage`, read by `getLockers` and `expiredLockScan`), the elapsed commitment on record
(`_lockElapsed`, read by `lockInfoOf`, `hasStaleBoost` and `expiredLockScan`) and backing over owed
(`solvency()` reports `collateralRatio()`). `_processLockExpiry` keeps its own trigger: the views
read the class, the processor acts on it, and a test pins the two equal
(`test/hardening/MorphismParity.t.sol`, three tests, five mutants). The full suite gives the same
verdict on every test before and after. Runtime: 24,299 bytes, 277 under the EIP-170 limit
(24,545 before).

## Lapsed locks earn 1.00x from `unlockTime` (November 2026)

No ABI change. A lock that lapsed between two touches used to be paid its boost for the whole
window up to its next settle. Every settle and every quote now split an accrued window at
`unlockTime`: the part before it at the boost, the part after it at 1.00x (`_postUnlockAtBase`),
read on the emission curve for emission and on time for pure yield. What the lapsed boost did not
earn returns to `rewardReserve` (emission) or `protocolReserve` (pure yield) and leaves
`totalRewardDistributed`, so the identity is unchanged. Inside an emergency the split reads the
trip time, where both flows stopped (`_flowEnd`), so a quote read during the halt stays at its
value at the trip. `UserInfo.lastAccrueTime` is renamed `checkpointTime` (written only by
`_checkpoint`): it marks where the next settle's window starts. Three internal helpers now hold
bodies that were written twice: `_windowReward` (the emission of a window, with the
minimum-weight damper and the reserve clamp; `_updateGlobal` and the quote), `_poolShare` (the
pure share of an interest slice; the index update and the quote) and `_checkLockBounds` (the
static bounds of `deposit` and `lock`). Runtime: 24,545 bytes, 31 under the EIP-170 limit
(24,507 before). The split is exact where the flow inside the window followed its clock;
`docs/KNOWN_ISSUES.md` states and measures where it is not.

## v4 pre-deployment surface trim (October 2026)

v4 is not deployed yet, so its ABI can still shrink without breaking a caller. Seven views that
nothing reads (no test, script, SDK, MCP server or website call) were removed to return 831 bytes
of runtime under the EIP-170 ceiling. Each is derivable from state that stays public:

| Removed | Read instead |
|---|---|
| `timeSinceEmissionStart()` | `block.timestamp - emissionStart()` |
| `timeUntilEmissionEnd()` | `emissionEnd() - block.timestamp` (0 once past) |
| `emissionProgress()` | `emittedAt(block.timestamp) * 1e18 / TOTAL_REWARDS()` (WAD; the removed view returned exactly `1e18` from `emissionEnd` on) |
| `timeUntilUnlock(address)` | `unlockTime` from `lockInfoOf(address)` |
| `borrowerAt(uint256)`, `getBorrowers(uint256,uint256)` | `activeBorrowerCount()`, `isTrackedBorrower(address)`, and the `Borrowed`/`Repaid` events |
| `lockerAt(uint256)` | `getLockers(offset, limit)` |

### Uncovered bad debt is owed (October 2026)

`_owed()` used to subtract `totalBadDebt`, so a loss the protocol reserve could not cover left
`isSolvent()` reading true while claims exceeded the backing; exits were then paid
first-come-first-served. It now counts the loss: the protocol reads insolvent, the full-value
channels (`withdraw`, `deposit`, `borrow`, `claimRewards`, `claimPureYield`, `withdrawReserve`)
close together, anyone may trip the breaker into the pro-rata exit, and anyone may recapitalise
the loss with the new `absorbBadDebt(uint256)` (reserve first, capped at the loss, pays the
caller nothing). New event: `BadDebtAbsorbed(address indexed by, uint256 fromReserve, uint256 fromCaller)`.

---

## v4 hardened — the terminal-distress round (August 2026)

An internal adversarial pass (devil's-advocate review, two independent skeptics) plus one
external disclosure, all in the regime the original suites under-visited: **interest erosion
carried to the end of the book**. No contract version bump — same ABI, same economics in every
healthy state; every change below only alters what happens when `totalStaked` approaches or
reaches exhaustion, or what the published telemetry says there.

- **LIQ-01 — floor-free `conserves`.** The guard now compares the delta of the identity in the
  rearrangement `balance + totalDebt + totalBadDebt == totalStaked + RR + PR + pending`, with
  no `max(x,0)` anywhere. The old `_owed()`-based check crossed its floors in terminal distress
  and reverted legitimate bad-debt liquidations, repayments and accrual — freezing the recovery
  tools exactly when they were needed.
- **C-03 — per-user clamp reconcile.** When a position's accrued charge exceeds its remaining
  stake, the uncollectible shortfall is restored to `totalStaked` and recorded as
  `totalBadDebt`, keeping `totalStaked == Σ u.staked` (honest utilisation, honest solvency,
  honest haircut denominator, no withdraw underflow freeze).
- **Index-coupled clamp.** When the global slice clamp binds, the per-debt index advance is
  re-derived from the clamped slice, and the global debit re-derived from the floored index
  advance — `Σ per-user charges == global debit` in every regime. The healthy path is
  bit-identical to pre-fix. (Three commits: the coupling, the bind-only restriction after both
  CI suites caught healthy-regime rounding drift, and the floor-dust re-derivation after the JS
  attack suite caught a checked-underflow re-freeze on non-dividing books.)
- **H-04 — aggregate utilisation cap.** `borrow()` reverts past 75% aggregate utilisation,
  below the 80% kink: no borrow can push the whole protocol into the steep branch.
- **H-05 — pro-rata emergency haircut.** In a breached emergency, `emergencyWithdraw` scales
  payouts by `pot/claims` (exit-order invariant); solvent operation pays full equity unchanged.
- **Honest telemetry.** `utilizationRate`/`getGlobalStats`/`auditInvariants`/the rate function
  clamp utilisation to WAD and report the terminal state as maximum distress, never as floor
  rate + 0% utilisation + no violation.
- **BP-2026-008 (external, NetGakarot).** The lock-expiry window no longer inherits the
  borrower window's self-exclusion: normalising your own expired boost pays nothing, so
  skipping the beneficiary only let an active user keep an expired boost alive with their own
  traffic.

Regression anchors: `HardeningH04_UtilCap.t.sol`, `HardeningH05_EmergencyHaircut.t.sol`, and
the JS attack suite's single-window self-liquidation on a non-dividing book (1,000,000/499,000)
for the rounding-dust path. Foundry 57/57 across 10 suites; Node harness 9/9 suites green.

---

## v4 — final tokenomics: the 8-year emission (linear base plus a biennial-halving bonus)

The only economic change: the schedule moves from **180M linear over 7 years** to **90M over
8 years: a linear base plus a bonus that halves every two years (biennial halving)**. The base is
60M, flat over the 8 years (7.5M/year). The bonus is 30M in four 2-year periods of 16M, 8M, 4M
and 2M (8M, 4M, 2M and 1M per year), cut from the series S = 32M, and
`S − (S >> 4) = 30M` by construction, so `BASE_REWARDS + S − (S >> 4) = 90M = TOTAL_REWARDS`.
Base plus bonus is 15.5M/year in years 1–2, 11.5M in years 3–4, 9.5M in years 5–6 and 8.5M in
years 7–8: 31M, 23M, 19M and 17M per 2-year period. Only the bonus halves; the total does not.
Chosen over the linear schedule because a flat curve ends in a cliff at its full rate
(documented mercenary-capital exodus at linear ends), and over a pure halving because that would
put 48M of the 90M in the first two years and 6M in the last two; the linear base holds the first
period at 31M and the last at 17M (31/17 ≈ 1.82x). From the close, the real-yield regime
(borrow interest + DEX fee-share) carries on.

Revised 2026-11-06, before launch and with `VERSION` unchanged: the first v4 cut emitted 180M on
a biennial halving (8 two-year periods, 16 years, a 180M >> 8 = 703,125 BZPX tail the schedule
never emitted). The budget moved to 90M; the closed form now reads a series constant of its own
(`HALVING_SERIES`) instead of the budget, and the accumulator and the sweep are unchanged.

Revised 2026-11-12, before any deployment and with `VERSION` unchanged: the v4 schedule moved
from "10 years, two 5-year halving periods" to "8 years: linear base plus a bonus that halves
every two years". The budget (90M per contract) and the Master Conservation Identity are
unchanged.

Mechanics:

- Cumulative emission is **closed-form O(1)** — one division, two shifts, three multiplications;
  no loop, no oracle, no exp/log:
  `emitted(t) = RB·dt + (S − (S >> p)) + (R0 >> p)·(dt − p·PERIOD)`, `dt = t − start`,
  `p = ⌊dt/PERIOD⌋`, `RB = BASE_REWARDS / EMISSION_LENGTH`, `R0 = (S/2) / PERIOD`.
- `_updateGlobal` integrates the **delta** of that curve per window, replacing the flat
  `REWARD_PER_SEC × elapsed` term. Everything else in the accumulator is untouched.
- The programme **hard-closes after 4 periods (8 years)** at exactly `TOTAL_REWARDS` = 90M,
  with no tail; anything stranded by empty windows is recoverable via the pre-existing
  `sweepUndistributedEmission`, pro-protocol.
- Rounding is always pro-protocol: the curve never reads above the exact rational line. The
  remainders the floored per-second rates leave (2,176,000 / 1,088,000 / 544,000
  wei of bonus at the three turns; 31,808,000 wei of bonus and 197,376,000 wei of base at the
  close) fold into the curve as upward steps of dust, keeping the bonus on the exact series and
  the total exactly `TOTAL_REWARDS` at the close.

Surface changes:

- Constants: `EMISSION_PERIOD` / `REWARD_PER_SEC` → `BASE_REWARDS`, `HALVING_SERIES`,
  `HALVING_PERIOD`, `EMISSION_PERIODS`, `EMISSION_LENGTH`, `INITIAL_REWARD_PER_SEC` (the opening
  rate: base plus first-period bonus).
- New view `emittedAt(timestamp)` exposes the curve for free on-chain verification (same ethos
  as `solvency()`); `emissionProgress()` now reports emitted/TOTAL (the curve, not the clock).
- `MAX_LOCK_DAYS` stays 2555 — now a policy cap (the boost curve and its overflow proof are
  calibrated on d ≤ 2555), no longer equal to the programme length. `maxLockDaysAvailable()`
  stays pinned at 2555 until fewer than 2555 days remain to the 8-year close, that is, from the
  end of the first year.

**Untouched, verified by the existing suites:** the Master Conservation Identity and the
`conserves` guard, deterministic no-backlog-capture emission (empty windows advance the clock;
their emission strands in `rewardReserve`, recoverable), the `MIN_EMISSION_WEIGHT` throttle, CEI
settlement, the autonomous maintenance engine, and the whole lock/boost model.

---

## v3.1 — BP-2026-001: stale boost persistence in pure stakers

> **Reported by [NetGakarot](https://github.com/NetGakarot) ("Gakarot"), 28 July 2026.**
> The finding, the root-cause analysis, the game-theoretic argument that boost is strictly the
> price of illiquidity, and the first half of the remediation (real-time expiry evaluation inside
> `_computeBoost`) are all his. v3.1 is his report, implemented — with the propagation half added
> so the correction reaches idle positions too. Full credit to NetGakarot for the disclosure.

### The finding

`_autoMaintain` iterated `_borrowers` and nothing else. A **pure staker** (`debt == 0`) is never in
that array, so once such a position's lock expired, `_processLockExpiry` was never reached unless the
user personally transacted or someone paid gas to `pokeExpiredLock` them. Meanwhile `_computeBoost`
read `u.lockDays` straight from storage without consulting the clock. Result: an idle staker whose
lock lapsed kept its historical multiplier (e.g. 1.25x) in `totalBoostedEffective` /
`totalBoostedPure` indefinitely, drawing an oversized share of every ongoing emission and interest
distribution at the expense of stakers who were still committed.

**Solvency was never affected** — `TOTAL_REWARDS`, `rewardReserve` and the `conserves` guard bound
every payout, and boost is a *denominator weight*, never a claim on value. The damage was purely
distributional, and it destroyed the incentive to re-lock: holding liquid tokens retained boosted
yield, so committing capital bought nothing.

### The correction, on two axes

Either axis alone is insufficient, which is why v3.1 implements both:

**(a) Derivation** — `_effectiveLockDays()` evaluates expiry against `block.timestamp`, and every
boost in the protocol is derived through it. No code path can re-price an elapsed commitment at its
historical multiplier, whatever storage still says. *Alone, this only re-prices a position somebody
already touched — which an idle staker never is.*

**(b) Propagation** — a `_lockers` registry tracks every position holding a live commitment, giving
the autonomous engine a second gas-bounded rotating window that **can** see debt-free positions. The
global denominators shed expired weight with nobody touching the idle position. *Alone, this would
leave the stale multiplier re-derivable in the window between expiry and sweep.*

`_resync` now folds `_processLockExpiry` in, so stored state and tracked weight are structurally
unable to diverge: every boost write in the contract goes through it.

### Properties preserved (non-negotiable)

- **Master Conservation Identity** — untouched. Boost never appears in `_owed()`; the sweep settles
  through the same CEI path as any claim, so balance and `_owed()` move together.
- **Single-writer boost** — `_applyBoost` remains the only writer of both totals.
- **No confiscation** — the sweep settles the boosted backlog *before* it releases the weight.
  Everything earned while the commitment was live was earned at the boosted weight and is paid at it;
  only the future is re-priced.
- **Bounded gas** — the probe window shares the `MAINT_MAX_SCAN` cap; normalisations carry their own
  tighter `MAINT_MAX_LOCK_ACTIONS` ceiling. Worst case per tx is
  `MAINT_MAX_SCAN + MAINT_MAX_LOCK_ACTIONS` iterations, unconditionally.
- **No new DoS surface** — a poisoned position (a token that refuses to pay it) is isolated by the
  self-external `lockStep` + try/catch exactly as `maintStep` is, and the cursor rotates past it.

### Surface added

`pokeExpiredLocks(address[])`, `expiredLockScan(offset,limit)`, `hasStaleBoost(user)`,
`effectiveLockDaysOf(user)`, `effectiveBoostOf(user)`, `activeLockerCount()`, `lockerAt(i)`,
`isTrackedLocker(who)`, `getLockers(offset,limit)`, `lockSweepBudget()`, `totalLockSweeps()`,
`lockStep(who,beneficiary)` (self-only), and the `LockSwept` event.

`lockInfoOf().boostBps` and `getUserInfo().boostBps` now report what a position is **paid** at, not
what its stale storage claims — they read `10000` the instant a lock lapses. `lockDays` / `unlockTime`
still report the commitment on record.

### Regression coverage

`test/boost.mjs` (B1–B10) pins both axes. **B1 uses only the v3.0.0 ABI**, so it runs verbatim
against the vulnerable contract, where it fails on the reported divergence itself — idle:active
yield ratio `12500` (1.25x) and a `2.25M` denominator against the corrected `10000` and `2.0M` —
rather than on a missing function. The Foundry suite adds fuzzed expiry, a locker-flood stress
scenario, and three structural invariants, the load-bearing one being
`invariant_everyLiveCommitmentIsTracked`: a live lock that escapes the registry is a lock the engine
can never normalise, i.e. the original bug returning.

---

## What v3 keeps from v2 (the security core)

- `conserves` per-transaction value-conservation guard on every value-moving entry-point.
- `_owed()` Master Conservation Identity; `_hardBreach()` (objective on-chain insolvency check used
  by `tripBreaker`, `cancelEmergency` and the public views).
- Single-writer boost accounting (`_applyBoost` / `_computeBoost` / `_resync` / `_checkpoint`).
- Permissionless, keeper-incentivised `liquidate(user)`.
- Immutable `treasury`; `withdrawReserve` cannot pick a destination; **no principal sweep**.
- Pull-only emergency (`tripBreaker` / `declareEmergency` / `cancelEmergency` / `emergencyWithdraw`);
  **no `sweepRemaining` backdoor**.
- CEI settlement (`rewardDebt` written before transfer).
- Deterministic emission (`tbe == 0` advances the clock).
- `repay` callable while paused; `withdraw` callable while paused, blocked under emergency.

## Staking is mandatorily locked; withdraw requires repay-all (changed from v1/v2)

In v1/v2 staking was liquid and the lock was an *optional* boost add-on. v3 makes **all staking a
locked commitment**, and changes the exit rule:

- **Mandatory lock on deposit.** `deposit(uint256 amount)` → `deposit(uint256 amount, uint256
  lockDays)`. Every deposit sets/extends a lock; there is no unlocked stake. `lockDays` is **min 90,
  max 2555 (7 years)**, capped by the decreasing countdown (`maxLockDaysAvailable()`), so no lock
  outlasts the 7-year emission. Top-ups may only EXTEND: a chosen duration that would land before
  the current unlock keeps the longer existing lock (new funds inherit it).
- **Withdraw requires lock-expired AND debt-free.** `withdraw` now reverts with `Staking__HasDebt`
  unless `debt == 0` — a borrower must repay everything before withdrawing any stake. Lending
  (`borrow`) is unchanged and allowed against locked collateral.
- **Removed the early-exit-with-debt path** and its penalty: `EARLY_EXIT_FEE_BPS` is deleted and the
  `Withdrawn` event's `debtCleared` / `penalty` fields are now always 0 (signature kept).

## Lock model: day-based with a countdown (changed from v1/v2 tiers)

v1/v2 used discrete year-tiers (`lockTier` 1..6, `boostByTier`). v3 replaces them with a
**day-denominated** commitment:

- A **decreasing countdown** (`maxLockDaysAvailable()`) caps each lock at the days remaining to the
  7-year emission end, so a lock can never outlast emission.
- Boost is continuous: `boostByDays(d) = 10000 + 750·(d/365) + 250·(d/365)²` bps (90d ≈ 1.02×,
  1y = 1.10×, 7y = 2.75×). Note the **max boost rose from 2.35× (6y tier) to 2.75× (7y)**, since
  the cap is now the full emission window.
- `UserInfo.lockTier (uint8)` → `UserInfo.lockDays (uint16)`. The standalone `lock(uint256
  lockDays)` remains, for extending a commitment without depositing. Commitments may only be
  extended. New errors `Staking__LockTooShort` / `Staking__LockTooLong` / `Staking__NoLock` replace
  `Staking__InvalidTier`. Views `maxLockTierAvailable()` → `maxLockDaysAvailable()`; `lockInfoOf` /
  `getUserInfo` / `getGlobalStats` / `pureStakerApr` now speak days; `LockSet` carries `lockDays`.

## Circuit breaker: permissionless, but strictly insolvency-gated

`tripBreaker()` (from v2) is **kept** and is **permissionless**, but fires **only when the chain
proves insolvency** — it requires `_hardBreach()` (`balance + dust < owed`), an objective,
un-spoofable condition that is impossible on healthy state (a donation never lowers the balance; nothing
lowers it except flows that lower `owed` equally). It is **reversible**: the admin's
`cancelEmergency()` requires `_hardBreach()` to have cleared, so a transient trip is an
admin-undoable pause, never a permanent freeze. Conservation itself remains enforced *intrinsically*
by the `conserves` guard on every value-moving tx — the breaker is a backstop for a real shortfall
(e.g. a token-level failure outside this contract), not the primary mechanism, and it is never
needed in normal operation. `declareEmergency()` (GUARDIAN, discretionary, off-chain issues) sits
alongside it. `liquidate(user)` and the autonomous sweep stay permissionless because that is
*liquidation* (position health), not the conservation breaker.

## What v3 ADDS (the request)

- **`_autoMaintain` on every user entry-point** — including the ones v2 missed
  (`claimPureYield`, `lock`, `pokeExpiredLock`). v2 only swept on deposit/borrow/repay/withdraw/
  claimRewards.
- **Adaptive, governance-free maintenance budget** `_maintBudget()` — a pure function of borrower
  count and time-since-last-sweep, hard-capped at `MAINT_MAX_SCAN`. Replaces v2's admin-tuned
  `maintPerTx` / `setMaintPerTx` (removed) so the engine is 100% autonomous.
- **Public solvency surface:** `isSolvent()`, `backing()`, `owed()`, `collateralRatio()`,
  `solvency()` (full struct), `maintenanceBudget()`.
- `totalAutoLiquidations` counter and `lastMaintTime` for telemetry.

## What v3 re-adds from v1 (UX views v2 had dropped)

- `timeSinceEmissionStart()`
- `timeUntilEmissionEnd()`
- `timeUntilUnlock(address)`
- `pureStakerApr(...)` (now takes lock-days instead of a tier)
- `getBorrowers(offset, limit)` paginated (v2 only had `borrowerAt(i)`)

## What v1 had that is intentionally NOT in v3 (and why)

| v1 item | Why dropped |
|---|---|
| `sweepRemaining(address)` admin principal sweep | Backdoor; removed in v2, stays removed. |
| `adminLiquidate(address)` | Replaced by permissionless `liquidate()` + autonomous sweep. |
| `runMaintenance()` / `adminMaintenance()` | Maintenance is now carried automatically by user txs. |
| `nextCheckTime` per-user scheduling + `_scheduleNextCheck` | Autonomous sweep scans the rotating list directly; per-user scheduling no longer needed. The adaptive budget handles backlog instead. |
| `MAINTENANCE_MIN/MAX/USER_CAP`, `LOAD_GAP_UNIT` | Superseded by `MAINT_BASE/DENSITY/GAP_UNIT/MAX_SCAN`. |
| Separate `FullLiquidated` / `SoftLiquidated` / `BadDebtCovered` events | Unified into one `Liquidated(...)` event carrying every field, plus `MaintenanceSwept`. |
| `emergencySwept`, `EMERGENCY_GRACE_PERIOD` enforcement | No sweep exists; grace constant kept only for UX/telemetry. |

## MathLib

`3.0.0-staking` is byte-for-byte the same maths as `2.0.0-staking` (which added `rawBalanceOf`
over `1.0.0-staking`). `rawBalanceOf` is what lets the contract read its own physical balance for
the conservation guard and the public solvency views. No functional change vs v2; version bump
only, to track alongside the contract.

---

## Conservation through liquidation (proof sketch)

`_autoMaintain` and `liquidate` must not break `conserves`. They don't, because every sub-step
preserves the identity:

- **Paying a user their pending reward `due`:** balance `−due`; `owed` `−due` (via
  `totalRewardsPaid += due`). Net zero.
- **Healthy liquidation (no bad debt):** `Δ(totalStaked − totalDebt) = −bonus`, and `bonus` is
  paid to the keeper, so balance `−bonus`. Net zero.
- **Liquidation with bad debt:** `Δ(totalStaked − totalDebt) = +badDebt`,
  `ΔprotocolReserve = −covered`, `ΔtotalBadDebt = +(badDebt − covered)`; sum into `_owed()` = 0,
  and no tokens move (keeper bonus is 0). Net zero.

So each maintenance step is conservation-neutral, and the wrapping `conserves` guard on the outer
user action always passes.
