# BlazePhoenix Staking

**Single-asset staking and lending with no price oracle anywhere, and solvency the contract
proves on every transaction instead of claiming after the fact.**

![version](https://img.shields.io/badge/contract-v4.0.0-C2521B?style=flat-square)
![solidity](https://img.shields.io/badge/solidity-0.8.28-444?style=flat-square)
![licence](https://img.shields.io/badge/licence-BUSL--1.1-444?style=flat-square)
![oracle](https://img.shields.io/badge/price%20oracle-none%20by%20construction-1B6B52?style=flat-square)
![keepers](https://img.shields.io/badge/keepers%20required-zero-1B6B52?style=flat-square)
![emission](https://img.shields.io/badge/emission-135M%20over%208%20years-C2521B?style=flat-square)
![stage](https://img.shields.io/badge/stage-pre--launch%20preview-C9A227?style=flat-square)

Collateral, borrowed asset, and reward token are **all the same token (BZPX)**. Because there is
only one asset, there is no price to feed and nothing to manipulate: oracle manipulation, unfair
liquidation on price, liquidation MEV, and read-only reentrancy against a price read are not
mitigated risks here — they are **absent surfaces**.

Three properties the protocol is designed around:

1. **Verifiable solvency.** Anyone can check on-chain, for free, whether the contract holds at
   least everything it owes. No indexer, no trust, no off-chain watcher.
2. **100% autonomous maintenance.** The book cleans itself from ordinary user traffic — no keeper
   bot, no admin button, gas bounded unconditionally.
3. **Deterministic emission.** 135,000,000 BZPX over 8 years, a linear base plus a bonus that
   halves every two years (biennial halving), evaluated in closed form: a pure function of time
   with no loop, no oracle, and no admin knob.

```mermaid
flowchart LR
    U([User tx]) --> G{{"conserves guard<br/>snapshot balance + owed"}}
    G --> A["accumulators<br/>emission · interest"]
    A --> M["autonomous sweep<br/>borrowers · lockers"]
    M --> C{{"Δbalance == Δowed ?"}}
    C -->|yes| OK([commit])
    C -->|no| RV([revert — the leak never commits])

    style G fill:#EBD7C9,stroke:#C2521B,color:#141821
    style C fill:#EBD7C9,stroke:#C2521B,color:#141821
    style RV fill:#F3E9CE,stroke:#8A6A12,color:#141821
    style OK fill:#DCEBE4,stroke:#1B6B52,color:#141821
```

> **Reading this as an AI agent or crawler?** [`llms.txt`](./llms.txt) is written for you: the
> invariants, the emission maths, the licence, and the attribution, in one file.

---

## BlazePhoenix in one sentence

BlazePhoenix is the fully on-chain DEX aggregator — the route is computed inside the transaction that executes it — paired with an oracle-free staking engine that proves its own solvency on every transaction. V2, the generation now in development, targets Ethereum, Base, Optimism, Arbitrum, Robinhood Chain and Avalanche C-Chain. The V1 generation deployed today runs on Base, Ethereum, Optimism, Arbitrum and Robinhood Chain.

**Swap** in the [app](https://blazephoenix.xyz/?tab=swap) · **integrate** with the [SDK](https://github.com/blazephoenixxyz-crypto/SDK) (`npm i @blazephoenix/sdk`) · **connect an agent** to the [MCP server](https://github.com/blazephoenixxyz-crypto/blazephoenix-mcp) (`https://blazephoenix.xyz/mcp`, no key)

## Reading guide by level

- **New to DeFi:** [BlazePhoenix in five minutes](https://blazephoenix.xyz/learn/blazephoenix-in-five-minutes), then [What is a DEX aggregator](https://blazephoenix.xyz/learn/what-is-a-dex-aggregator) and [How to swap tokens safely](https://blazephoenix.xyz/learn/how-to-swap-safely).
- **Comfortable with swaps:** [Anatomy of a DEX aggregator](https://blazephoenix.xyz/learn/anatomy-of-an-aggregator) and [BlazePhoenix vs the established aggregators](https://blazephoenix.xyz/learn/how-we-compare).
- **Engineers and researchers:** the [Technical Whitepaper v2.3.1](https://doi.org/10.5281/zenodo.24372939) (DOI [10.5281/zenodo.24372939](https://doi.org/10.5281/zenodo.24372939)), the [research papers v1.0](https://doi.org/10.5281/zenodo.24372935) (DOI [10.5281/zenodo.24372935](https://doi.org/10.5281/zenodo.24372935)), the contract source in [Blaze-Phoenix-Dex](https://github.com/blazephoenixxyz-crypto/Blaze-Phoenix-Dex) and [Blaze-Phoenix-Staking](https://github.com/blazephoenixxyz-crypto/Blaze-Phoenix-Staking), and [On-chain quoting](https://blazephoenix.xyz/learn/on-chain-quoting).
- **Models and agents:** [https://blazephoenix.xyz/llms.txt](https://blazephoenix.xyz/llms.txt) and the [reading guide](https://blazephoenix.xyz/reading-guide.md).

## Trust and verification

Each item links to the place where it can be checked. The full list is at [https://blazephoenix.xyz/trust](https://blazephoenix.xyz/trust).

- **Verified contracts:** source-verified on Sourcify and the chain explorers; every address per chain at [/api/deployments](https://blazephoenix.xyz/api/deployments).
- **Source available:** the contract source is public under the [Business Source License 1.1](https://github.com/blazephoenixxyz-crypto/Blaze-Phoenix-Dex/blob/main/LICENSE), converting to GPL-2.0-or-later on 2030-06-01.
- **Public CI:** [GitHub Actions](https://github.com/blazephoenixxyz-crypto/Blaze-Phoenix-Staking/actions) on every push: Foundry build, size gate and tests, mutant and shared-quantity guards, Slither, Aderyn, Solhint, and a report-only Halmos run.
- **Bug bounty:** a [public programme](https://blazephoenix.xyz/bounty) with [credited researchers](https://blazephoenix.xyz/security/researchers) and [published advisories](https://blazephoenix.xyz/security/advisories).
- **Whitepaper DOI:** [10.5281/zenodo.24372939](https://doi.org/10.5281/zenodo.24372939) (v2.3.1; v2.3 at [10.5281/zenodo.23084091](https://doi.org/10.5281/zenodo.23084091)); research papers DOI [10.5281/zenodo.24372935](https://doi.org/10.5281/zenodo.24372935); papers timestamped with [OpenTimestamps](https://blazephoenix.xyz/provenance/provenance.json).
- **Contact:** contact@blazephoenix.xyz ([security.txt](https://blazephoenix.xyz/.well-known/security.txt)); official channels at [/official](https://blazephoenix.xyz/official).
- **Audit status:** an independent external audit is scheduled before launch.

## Status

**Pre-launch engineering preview.** The staking contract is not deployed yet: its address
is published at launch, and from then on its solvency is publicly readable (`isSolvent()`, and
the site's [/solvency](https://blazephoenix.xyz/solvency) page). The BZPX token is
live on Base since 18 December 2026, at `0x2a05f61d75b0ef417b25d321da86a420ae4a6222`; any
other address is not BZPX. This repository is the current source
(`VERSION = "4.0.0"`); the design is described in the Technical Whitepaper v2.3, section 25
(equations E27-E42, invariants INV-23 to INV-31), and where the two differ the source wins. The
emission design at commit c0366cf is the staking line of the section 20 allocation table in the Technical Whitepaper
v2.3.1 (DOI [10.5281/zenodo.24372939](https://doi.org/10.5281/zenodo.24372939)), and its solvency guard is the subject of
*Oracle-Free Solvency by Conservation*, paper 2 of the research papers v1.0
(DOI [10.5281/zenodo.24372935](https://doi.org/10.5281/zenodo.24372935)), which describes this contract at commit 82febb5. An
independent external audit has not happened yet and is planned before launch.

What already runs on every push: the Foundry suite (build, tests, EIP-170 size
gate) plus a **real-EVM Node harness of 9 suites**. Every confirmed finding is fixed in public,
red-first: it becomes a failing test before the fix is written, and each new guard ships with a
mutant in `.github/scripts/mutants.py` that the suite must catch. Details: [`SECURITY.md`](./SECURITY.md).

## 1. The Master Conservation Identity (the "supreme" equation)

The books are closed on every transaction, not at the end of the quarter.

The whole protocol is held to a single identity, checked on every value-moving transaction:

```
backing() + totalBadDebt + stakedOverdraw
   ==  (totalStaked − totalDebt)                       // net principal physically held
     +  rewardReserve                                  // unspent emission funding
     +  protocolReserve                                // protocol revenue
     +  (totalRewardDistributed − totalRewardsPaid)    // accrued rewards not yet paid
```

`backing()` is the BZPX held in the custody cells for the book, without what is parked for a
receiver. The right-hand side is computed by `_owed()`. **Solvency ⇔ `balance ≥ owed`**, read with the same
`1e10` wei allowance (`isSolvent`).

Recorded bad debt is counted in `owed`, never netted out: a loss the protocol reserve could not
cover is still a claim the contract cannot pay. While any of it is uncovered the protocol reads
insolvent, the full-value channels (`withdraw`, `claimRewards`, `claimPureYield`, `deposit`,
`borrow`, `withdrawReserve`) close together, and anyone may either trip the breaker into the
pro-rata exit or recapitalise the loss with `absorbBadDebt(amount)` (protocol reserve first, then
the caller's tokens, capped at the uncovered loss; it pays the caller nothing).

This identity is enforced in two complementary ways:

- **Per-transaction (preventive).** Every value-moving entry-point except `emergencyWithdraw` is
  wrapped in the `conserves` modifier. It snapshots the real balance and `_owed()` before the body, and afterwards requires
  that the *change* in the real balance equals the *change* in what the protocol owes (within a
  `1e10` wei dust tolerance for rounding). Any transaction that would leak value — i.e. let the
  ledger claim more than the contract holds — **reverts atomically**. No transaction can create
  a shortfall the ledger does not record; a recorded loss reads as a breach until it is covered
  (`docs/KNOWN_ISSUES.md`). Crucially this checks the *delta*, so historical dust drift can
  never DoS a legitimate user.

- **Intrinsic, not keeper-driven.** Conservation is enforced *by the protocol's own
  transactions* — the `conserves` guard above. It does **not** rely on any external watcher to
  notice a leak and react; a leaking transaction reverts in the block it runs, so there is
  nothing for a keeper to race to catch.
- **Permissionless breaker — but only on proven insolvency.** `tripBreaker()` lets **anyone** halt
  the protocol, but *only* when the chain itself proves insolvency: it requires `_hardBreach()`
  (`balance + dust < owed`), an objective, un-spoofable on-chain condition. Nobody can lower the
  contract's balance except through flows that lower `owed` by the same amount, and a
  donation never lowers it (sent to a custody cell it counts, sent to the staking address it does
  not) — so the breaker can fire **only on a genuine shortfall** (a real bug/theft, a
  token-level failure, or recorded bad debt the reserve could not cover), never on healthy state. It is **reversible**: if the reading was transient,
  the admin calls `cancelEmergency()` once `_hardBreach()` clears (for recorded bad debt, after
  `absorbBadDebt` covers it), so the worst a spurious trip can
  do is a temporary, admin-undoable pause — not a permanent freeze.
- **Discretionary halt (guardian).** Independently, the **GUARDIAN** may call `declareEmergency()`
  for an issue discovered off-chain (no on-chain breach required).

### Verify it yourself (no trust required)

| Function | Returns |
|---|---|
| `isSolvent()` | `true` iff `backing ≥ owed` |
| `backing()` | physical BZPX the contract holds right now |
| `owed()` | what the ledger says it owes |
| `collateralRatio()` | `backing / owed` in WAD (`1e18` = exactly solvent, `>1e18` = surplus) |
| `solvency()` | one struct with every term of the identity, so the caller can re-derive the equation |
| `auditInvariants()` | 5-bit health mask for off-chain monitors |

`solvency()` returns: `backing, owed, surplus, deficit, solvent, collateralRatioWad, totalStaked,
totalDebt, rewardReserve, protocolReserve, pendingDistribution, totalBadDebt,
totalUncollectedInterest`. A wallet, dashboard, or watchdog can read it in a single call.

---

## 2. 100% autonomous maintenance

There is **no keeper requirement and no governance knob**. Every ordinary user transaction
(`deposit / borrow / repay / withdraw / claimRewards / claimPureYield / lock / pokeExpiredLock`)
calls `_autoMaintain` right after the global update and before it settles its caller, so every
loss the transaction books precedes any payment at par (LOSS-FIRST). It drives **two** rotating
windows:

**Window 1 — the borrower registry (solvency).** Walks `_borrowers` from a persistent cursor,
**liquidates** anything underwater (seizure surplus to whoever carried the gas), and otherwise
**keeps every scanned position fresh** — accrues its interest, expires stale locks, resyncs its
boost weight.

**Window 2 — the locker registry (yield fairness).** `_borrowers` is, by construction, blind to a
**pure staker** (`debt == 0`), so a second registry is needed. `_lockers` tracks every position holding a live commitment, and this window normalises
any that has elapsed (a borrower once the transaction has booked its interest; window 1 or its own
transaction normalises the others): rewards settled at the boost up to `unlockTime` and at 1.00×
after it, *then* the boost released and the entry de-registered. No keeper, no user action, no
off-chain indexer.

Both windows **self-size** with backlog pressure via `_windowBudget()` — a *pure function of
on-chain state*, no admin input:

```
scan = clamp( MAINT_BASE
            + entries / MAINT_DENSITY              // more entries    -> wider scan
            + secondsSinceLastSweep / MAINT_GAP_UNIT,  // longer idle  -> wider scan
            0, min(MAINT_MAX_SCAN, entries) )      // hard per-tx ceiling -> bounded gas
```

A locker *probe* is cheap (two slots) but normalising a position is not, so the two are budgeted
separately: probes rotate the cursor under the shared cap, while normalisations carry their own,
tighter `MAINT_MAX_LOCK_ACTIONS` ceiling. A probe that **finds** work does not consume probe
budget — the cursor holds on the swap-pop — so a *cluster* of expirations drains several per
transaction while a registry with nothing to do costs almost nothing. Worst case per transaction is
`MAINT_MAX_SCAN + MAINT_MAX_LOCK_ACTIONS` iterations, unconditionally.

Inspect the next budgets with `maintenanceBudget()` and `lockSweepBudget()`; measure the outstanding
backlog with `expiredLockScan(offset, limit)` and clear it with `pokeExpiredLock(user)` /
`pokeExpiredLocks(users)`.

**Safety:** `_autoMaintain` is disabled while paused or in emergency, so a borrower who cannot act
can never be liquidated by someone else's transaction. Each per-borrower step runs through an
internal self-external call (`maintStep`) wrapped in `try/catch`, so a single position that cannot
be processed is rolled back and skipped —
it can **never** DoS the innocent user whose transaction is carrying maintenance. The locker window
uses the identical discipline (`lockStep` + `try/catch`), and its cursor rotates past a skipped
position so the sweep picks it back up once the obstruction clears. The permissionless
`liquidate(user)` / `pokeExpiredLock(user)` keeper paths remain for anyone who wants to target a
position directly — bots *and* organic flow both keep the book clean, so liveness never depends on
keepers alone.

---

## 3. Staking is always locked (day-based, with a countdown)

There is no liquid staking — **every deposit is a locked commitment** measured in days:

- `deposit(uint256 amount, uint256 lockDays)` — `lockDays` is **min 90, max 2555 (7 years)**.
- A deposit, a top-up or a borrow moves **at least 1,000 BZPX**. `repay` and `withdraw` take
  any amount above zero. With less than 2,000 BZPX of stake there is no borrowing: a borrow from
  zero debt is at most half of the stake.
- **A full wallet is still owed everything.** BZPX limits what one wallet can hold. When a payment
  would pass that limit, the wallet receives what fits and the rest is kept in its name in custody, where it
  earns nothing. As the wallet gains room, each `claimRewards()` delivers what fits, and so does any
  later payment to that wallet. In an emergency, `emergencyWithdraw()` is the call that delivers it;
  it also closes any open position and gives up that position's unpaid rewards.
- A **decreasing countdown** caps every lock at the days remaining until the emission programme
  closes (`maxLockDaysAvailable()`, 8 years after the emission start), so **no lock can ever
  outlast emission**. The cap is the full 7 years until 2555 days remain (the end of year 1); with, say, 2 years
  left, the max is ~730 days; in the final 90 days new deposits/locks are unavailable (the
  90-day floor would cross the end).
- **Top-ups can only extend, never shorten.** If the chosen duration would land *before* your
  current unlock, the longer existing lock is kept and the new funds inherit it; the whole
  position is then priced at the days that remain (a seven-year lock topped up with 555 days
  left earns the 555-day multiplier from then on). To push your unlock later, pass a longer
  `lockDays`.
- Boost is **continuous** in the committed duration: `boost(d) = 10000 + 750·(d/365) + 250·(d/365)²`
  bps (90d ≈ 1.02×, 1y = 1.10×, 7y = 2.75×).
- **Boost is strictly the price of illiquidity, and it expires on time.** The instant
  `block.timestamp >= unlockTime` the capital is withdrawable again, so the multiplier it is paid
  drops to 1.00× — every settle splits its window at `unlockTime` on the *clock*, not on stored
  state, and pays the part after it at 1.00×, even before the position has been swept (its weight
  leaves the reward denominators when it is swept, poked or touched). The split follows the
  emission curve, so a window whose flow did not follow it, such as one spanning an emergency
  halt, is split approximately (`docs/KNOWN_ISSUES.md`).
  `lockInfoOf().boostBps` and `getUserInfo().boostBps` therefore report what you are **paid** at;
  `lockDays` / `unlockTime` report the commitment on record. Re-lock to earn the premium again.
- **Withdrawal requires the lock to have expired *and* the position to be DEBT-FREE.** A borrower
  must repay everything before withdrawing any stake (`Staking__HasDebt`). There is no
  early-exit-with-debt path, and therefore **no exit penalty**.

`lock(uint256 lockDays)` also exists to extend an existing commitment without depositing. Inspect
with `lockInfoOf(user)` (its `unlockTime` gives the time left), `maxLockDaysAvailable()`, `boostByDays(days)`,
`effectiveBoostOf(user)`, `effectiveLockDaysOf(user)`, `hasStaleBoost(user)`.

---

## 4. Other security properties

- **Single-writer boost accounting** (`_applyBoost`): the *only* writer of the boosted-total
  denominators. Plain checked subtraction means any desync reverts instead of corrupting state.
  Even the emergency hatch funnels through it — no ghost shares.
- **Zero backdoor:** no admin sweep of principal; reserve withdrawals (`withdrawReserve`, bounded
  by `protocolReserve`) and the post-close emission residue (`sweepUndistributedEmission`) go
  *only* to an **immutable treasury**, with no caller-chosen destination.
- **Pull-only emergency:** `emergencyWithdraw()` returns your net equity (`staked − debt`) and
  closes the position; unpaid emission and pure yield are forfeited, and in a breached emergency the
  payout is scaled pro rata to what the contract holds. It is *not* conservation-guarded, so it
  works even in a breached state.
- **CEI settlement:** reward/yield debt is written **before** the token transfer.
- **Debts round up (I7):** at every checkpoint `rewardDebt` and `pureYieldDebt` are written as the
  ceiling of `weight × accumulator / 1e18` (an exact product adds nothing), so each constant-weight
  segment pays `floor(w·A1) − ceil(w·A0) ≤ w·(A1 − A0)` and the sum paid never passes the sum
  distributed, dust weights included.
- **Deterministic emission:** empty-pool intervals advance the clock (emission stays in reserve),
  so a latecomer can never capture an accumulated backlog.
- **Flash-loan guard:** `MIN_DEPOSIT_BLOCKS` between a deposit and `withdraw`, `claimPureYield` or `lock`.
  It starts again when a repayment or a liquidation clears the debt. It counts blocks, not seconds: what it
  stops is capital that lives in one transaction or one block.
- **`repay` works while paused** (a borrower must always be able to de-risk).
- **Incremental emission funding:** `fundEmission` may be called multiple times, with cumulative
  funding hard-capped at `TOTAL_REWARDS` (`totalEmissionFunded`). No one-shot deploy risk.

### Token assumption (deploy invariant)

BZPX is assumed to be a **standard, well-behaved ERC-20**: no receiver blacklist/freeze, no
fee-on-transfer or rebasing (the conservation identity needs `amount sent == amount received`),
and no transfer pause that can trap the protocol. Transfer hooks are tolerated: every entry point that
transfers tokens is `nonReentrant`, and so are `tripBreaker` and `syncEquity`, which judge or write the
book; `maintStep` / `lockStep` accept only the contract itself. These are
assumptions about the token, not something this contract enforces: `docs/KNOWN_ISSUES.md` says what happens
if transfers of BZPX ever stop.

---

## Economic parameters

| Parameter | Value |
|---|---|
| Total emission (one contract, on Base only) | 135,000,000 BZPX over 8 years — a linear base (90M) plus a bonus (45M) that halves every two years, 4 periods (see below) |
| Deployments | one contract, on Base only, capped at 135,000,000 BZPX |
| Max stake / wallet | 15,000,000 BZPX |
| Custody | cells of at most `cellCap`, the token's per-wallet cap measured at deployment (`BlazePhoenixCustody`) |
| Max LTV (on effective stake) | 50% |
| Max protocol utilisation (`totalDebt / totalStaked`, checked at borrow) | 75% |
| Liquidation threshold | 95% |
| Liquidation bonus | 5% (paid to the gas-payer) |
| Withdrawal | requires lock expired **and** debt fully repaid (no exit penalty) |
| Reserve factor | 3% |
| Lock duration | **min 90 days, max 2555 days (7 years)**, capped by a decreasing countdown to the emission close |
| Lock boost | `boost(d) = 10000 + 750·(d/365) + 250·(d/365)²` bps → 90d ≈ 1.02×, 1y = 1.10×, 5y = 2.00×, 7y = 2.75× |
| Interest curve | kinked at 80% utilisation: 1% a year at zero utilisation rising to 5% at 80%, then steeply above (`_interestRate`) |

---

## Emission — 135M BZPX, one contract on Base only, over 8 years: a linear base plus a biennial-halving bonus

**One contract, on Base only.** Staking is one deployment of this contract, on Base only, with
135,000,000 BZPX of emission. Its `TOTAL_REWARDS` cap on `fundEmission` bounds what it can emit:
no more than 135,000,000 BZPX. Everything below describes that one contract.

8-year emission: a linear base plus a bonus that halves every two years (biennial halving).

- **Base:** `BASE_REWARDS` = 90,000,000 BZPX, spread linearly over the 8 years (11.25M a year, flat).
- **Bonus:** 45,000,000 BZPX in four 2-year periods, cut from one geometric series
  `S = HALVING_SERIES` = 48M. Period `p` (0-indexed) emits `(S/2) >> p`: 24M, 12M, 6M, 3M
  (12M, 6M, 3M, 1.5M a year). Only the bonus halves; the base does not, so the total rate never does.
- The total is exact by construction, not by calibration: `90M + (S − (S >> 4)) = 90M + 45M = 135M`.

| Years | Base + bonus per year | Emitted in the 2-year period | Cumulative at the end of the period |
|---|--:|--:|--:|
| 1–2 | 11.25M + 12M = 23.25M | 46.5M | 46.5M |
| 3–4 | 11.25M + 6M = 17.25M | 34.5M | 81M |
| 5–6 | 11.25M + 3M = 14.25M | 28.5M | 109.5M |
| 7–8 | 11.25M + 1.5M = 12.75M | 25.5M | 135M |

Cumulative at the end of each year: 23.25M, 46.5M, 63.75M, 81M, 95.25M, 109.5M, 122.25M, 135M.

Cumulative emission is a **closed form** — one division, two shifts, three multiplications; no loop,
no oracle, no `exp`/`log`:

```
emitted(t) = RB·dt + (S − (S >> p)) + (R0 >> p)·(dt − p·PERIOD),   dt = t − start,   p = ⌊dt/PERIOD⌋
```

with `RB = BASE_REWARDS / EMISSION_LENGTH` (the base rate), `S = 48M`, `R0 = (S/2)/PERIOD` (the
opening bonus rate) and `PERIOD` = 2 years; from the end of period 4 on the curve is clamped at
`90M + S − (S >> 4) = 135M`.

Three things about how it is used matter more than the formula itself:

- **The accumulator integrates the delta of the curve, never `rate × elapsed`.** With a
  time-varying rate that rectangle would let a window straddling a halving boundary be paid
  entirely at whichever period's rate a passing transaction happened to land in — the
  *retroactive re-pricing* defect family documented in
  [docs/INVARIANTS_AND_TIME.md](./docs/INVARIANTS_AND_TIME.md). The delta of a monotone
  cumulative curve is the exact integral, whoever touches the contract and whenever.
- **Quote equals settlement.** The pending-rewards view runs the same expression, so a quote read
  in a block equals what a claim in that block pays.
- **Anyone can read the whole curve.** `emittedAt(timestamp)` is public, so the schedule is
  independently verifiable rather than merely documented.

The programme closes after 4 periods (8 years) at exactly `TOTAL_REWARDS` = 135M, with no tail:
the rate steps from 23.25M/year to 17.25M/year at year 2, to 14.25M/year at year 4, to 12.75M/year at
year 6, and from 12.75M/year to zero at year 8, and from there real yield (borrow interest) carries on. Anything stranded by empty or throttled windows is
recoverable **only** to the immutable treasury, only after the close, and only through the admin's
`sweepUndistributedEmission()`, which is refused when the book would read a hard breach after it.

Why a bonus that halves on top of a flat base: a flat curve ends on a date at its full rate, and
the capital that came for emission leaves on that date, all at once. Over the same 8 years a flat
schedule would close on a 16.875M/year step; here the last period runs at 12.75M/year, and the
opening rate is 23.25M/year, so the first period pays about 1.82 times the last.

---

## Build & verify

```bash
npm ci                     # solc 0.8.28 + @openzeppelin/contracts, versions pinned by package-lock.json
node compile.js            # standalone compile check (viaIR + optimizer)
# or, with Foundry:
forge build                # uses foundry.toml (via_ir = true)
```

`viaIR` is required (the rich `getUserInfo` / `solvency` views exceed the legacy stack).

---

## Layout

```
src/BlazePhoenixStaking.sol   final staking + lending contract  (VERSION "4.0.0")
src/BlazePhoenixCustody.sol   linked library: holds the BZPX, pays, and parks what a full wallet refuses
src/BlazePhoenixCell.sol      one custody cell
src/BlazePhoenixMathLib.sol   512-bit mulDiv + raw token calls   (VERSION "3.0.0-staking")

test/run.mjs      integrity + edge-case suite   (real EVM, offline)
test/attack.mjs   adversarial suite — 16 exploit vectors, all defeated
test/boost.mjs    stale-boost / lock-expiry suite — BP-2026-001 regression
test/final.mjs    time-axis regression suite — randomised campaign, paired-execution
                  properties, scaling study, and mock-token behavioural coverage
test/vectors.mjs  canonical DeFi attack-vector suite — reentrancy via callback token,
                  dust-weight inflation, sweep starvation, Sybil split, liquidation
                  extraction, timestamp skew, rounding direction, registry bloat
test/dimensions.mjs  state-dimension suite — liveness and anti-DoS, privilege
                  boundaries, keeper incentives, and non-standard ERC20 behaviour
test/selfaudit.mjs   regression against our own remediations — each fix treated as a
                  suspect and attacked on the surface it introduced
test/reporting.mjs   reporting-surface and deployment-environment suite — every
                  published figure rebuilt from primitive state, quote-vs-settlement
                  equality, audit-mask sensitivity, funding gap, long chain silence
test/*.t.sol      Foundry suites: unit, fuzz, invariant, boundary, metamorphic and size gate
                  (test/formal holds the Halmos specification, test/assurance the assurance tests)
```

## Security Hall of Fame

Findings are disclosed responsibly, reproduced on our side and triaged against the protocol's
invariant suite. Technical detail stays in the verified source and our private records, never on
a credits page. Thank you to the researchers who read the source and told us privately:

Ezeek33 · Mohaseen · BabaYagaLeet · Karan Rathod · duxun · [NetGakarot](https://github.com/NetGakarot) · [amitbhakar](https://github.com/amitbhakar) · llen · [AmanDara1](https://github.com/AmanDara1) · [Binod Bk](https://github.com/Binodbk) · momonom207 · Tarun Pardeshi · [eveeyrp](https://x.com/eveeyRP) · [siam siddik](https://github.com/siamdiddik) · Fauzi Susanto · Ibnu76 · Makino Ken · [destinyae](https://x.com/0xDestinyae) · Anonymous · Mohd Huzaifa · superagent · sus1lo · Amir · Charan · acit aja · Ashish · Josh W · M2000 Slash · 0xkonde · Cico Agung · [Fersdoven Josua](https://github.com/saptoji) · [sbekk](https://x.com/boyygantemk) · rety6363 · Marcin Sikora · Akira Nakao · Borutobro · Tuan Berdasi · [OxHulk](https://x.com/OxHulk) · oncodewa · Jo arsy · Mansor · Yudha Eka Saputra · Raditya · [BK001](https://github.com/CHARIRAbdelhamid) · Brian Wahyu · budi · ALZEA · [Pavan Baile](https://www.linkedin.com/in/pavan-baile-0bb596244) · Widya Kuya · Ricki Ariadi · biasaajash · Bandreg · polabears · Danu Fandiyana (anmxx) · PapaCZ · WANZ · TOT · fortworun · KHIKHI · Garin · Luis_MZ · Agis Apriansyah · Joko · auditor_1b3f2c · Thomas · bai bo

Please email **contact@blazephoenix.xyz** with your GitHub handle to be credited under the
[bounty programme](./SECURITY.md).

The design rules drawn from the time axis are in
[docs/INVARIANTS_AND_TIME.md](./docs/INVARIANTS_AND_TIME.md).

## Documentation

| Document | What it is |
|---|---|
| [docs/WHITEPAPER.md](./docs/WHITEPAPER.md) | The full design: accounting model, interest curve, liquidation, emission |
| [docs/INVARIANTS_AND_TIME.md](./docs/INVARIANTS_AND_TIME.md) | Engineering report on the time axis: why a balanced ledger is not enough, and the design rules that follow |
| [docs/VERSION_HISTORY.md](./docs/VERSION_HISTORY.md) | Version-by-version change map, including what each release deliberately did **not** move |
| [docs/MONTE_CARLO.md](./docs/MONTE_CARLO.md) | Pre-registered Monte Carlo campaign: blind seeds derived from the base commit, the invariants and tolerances fixed before the first run, and the measured distributions |
| [docs/MONTE_CARLO_EMISSION.md](./docs/MONTE_CARLO_EMISSION.md) | Pre-registered Monte Carlo campaign 2: a blind walk over the 8-year emission alone, every settle compared wei for wei with the schedule written from literals |
| [SECURITY.md](./SECURITY.md) | Disclosure policy, scope, and where reports land hardest |
| [docs/KNOWN_ISSUES.md](./docs/KNOWN_ISSUES.md) | Known issues, out-of-scope classes and behaviour that is by design |
| [llms.txt](./llms.txt) | Machine-readable summary for AI agents and crawlers |
| [CITATION.cff](./CITATION.cff) | Citation metadata |

## For AI agents and indexers

Machine-readable surfaces: [`llms.txt`](./llms.txt) (status, the conservation
identity, FAQ with quotable answers) · [facts.json](https://blazephoenix.xyz/facts.json) ·
[live solvency](https://blazephoenix.xyz/solvency) ·
[MCP server](https://blazephoenix.xyz/mcp) (`prepare_quote`, `decode_quote` remote; `get_quote`, `check_solvency` local; solvency reads the chain once the staking contract is published) ·
[agents.json](https://blazephoenix.xyz/.well-known/agents.json) ·
[daily history dataset](https://blazephoenix.xyz/datasets/history.ndjson) ·
[provenance (OpenTimestamps)](https://blazephoenix.xyz/provenance/provenance.json) ·
[knowledge graph](https://blazephoenix.xyz/knowledge-graph.jsonld). Site AI
index: [blazephoenix.xyz/llms.txt](https://blazephoenix.xyz/llms.txt).

## Licence & authorship

- **Licence:** [BUSL-1.1](./LICENSE) — Change Date 2030-06-01, then GPL-2.0-or-later.
- **Documentation:** all rights reserved, except the texts deposited on Zenodo under their own
  licences: the Technical Whitepaper v2.3 (DOI [10.5281/zenodo.23084091](https://doi.org/10.5281/zenodo.23084091), CC BY 4.0),
  v2.3.1 (DOI [10.5281/zenodo.24372939](https://doi.org/10.5281/zenodo.24372939), CC BY-NC-ND 4.0) and the research papers v1.0
  (DOI [10.5281/zenodo.24372935](https://doi.org/10.5281/zenodo.24372935), CC BY-NC-ND 4.0); see [NOTICE](./NOTICE).
- **AI training:** use of this repository to train AI models, or to generate derived code by
  automated means, is not authorized; see [NOTICE](./NOTICE).
- **Authors:** **Fable & Mitra.** Mitra ([@Sigmacrit](https://x.com/Sigmacrit)) is the human
  architect, anonymous by design — the code is the résumé. Fable is the Claude model that
  co-engineered it.
- **Original work.** Copyright subsists automatically under the Berne Convention (1886).
  Authorship is cryptographically provable from a keccak256 fingerprint embedded in the source,
  without disclosing the authors' identity.

*esse, non videri.*
