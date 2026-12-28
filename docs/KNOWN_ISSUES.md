# Known issues, out of scope and by design

This page lists behaviour of the staking engine that is deliberate, limits that are accepted and
documented, and areas outside the scope of the security programme. A report that only restates an
entry below is not awarded, unless it shows an impact beyond what the entry describes. Reporting
rules, scope and awards are in [`SECURITY.md`](../SECURITY.md) and at
<https://blazephoenix.xyz/bounty>.

## By design

- **Recorded bad debt reads as insolvency until it is recapitalised.** A loss the protocol reserve
  cannot cover is booked in `totalBadDebt` and stays counted in what the contract owes, so
  `isSolvent()` returns false and the full-value channels close until `absorbBadDebt` covers it.
  The reserve is consumed before a loss is booked; what reaches it afterwards (an interest slice,
  the pure yield a lapsed boost did not earn, settled by the lock sweep that runs after the
  borrower sweep) is not netted against the booked loss on its own. `absorbBadDebt` applies the
  reserve first, and anyone may call it with `amount_ = 0` to do only that.
  Emission and pure yield deferred under a breach stay owed to their position and are paid by
  that position's first settlement after the breach clears. A position closed by a liquidation or
  by the `syncEquity` write-off keeps that credit and claims it the same way; only the holder's own
  `emergencyWithdraw` forfeits it (`test/hardening/WriteOffKeepsDeferredCredit.t.sol`). The deferred credit has one quote,
  `pendingRewards`, whichever channel it came from; `pendingPureYield` quotes the un-settled
  share only, and the two sum to what a claim pays when the settle does not defer. The settle
  defers instead of paying under a hard breach, while the position's own loss (the debt its stake
  and the reserve cannot cover) is uncovered, when a loss the claim's own maintenance sweep
  records first leaves the book short, and always when the settle runs inside a borrower sweep
  (`maintStep`), whoever called it; the quote does not say which, and the credit stays owed to
  the position. Documented in `README.md` (section 1),
  `docs/WHITEPAPER.md` (section 2.1) and `src/BlazePhoenixStaking.sol` (contract header and the
  EMIS-DEFER comment in `_settlePendingRewards`).
- **An emergency exit forfeits unpaid rewards.** `emergencyWithdraw` returns net equity, closes the
  position and forfeits unpaid emission and pure yield. Using it is the holder's choice: an
  emergency starts only from an on-chain breach or a guardian decision, and the admin can cancel it
  once no breach remains, after which a holder who did not exit claims as usual. The forfeited
  amount stays in the contract, counted in `totalRewardDistributed - totalRewardsPaid` (a term of
  `owed()`) with no position left to claim it: `sweepUndistributedEmission` reaches only
  `rewardReserve`, and no function pays it out. The stale-weight excess of the exiter's last window
  (the part a settle returns to `rewardReserve` under LOCK-STALE) is not part of the forfeit: the
  hatch reads the window through the same `_settleEmission` the settle uses and moves that excess
  to the reserve, where `sweepUndistributedEmission` reaches it; the hatch mirrors that move on the
  3326 anchor, so `cancelEmergency` stays reachable after solvent exits. Measured on the Monte Carlo
  maximiser (6,10,144): 54,900,704.53 BZPX forfeited by the one holder that exited, 3,697,561.14
  BZPX of stale-weight excess returned to the reserve by the hatch, and 26,494,901 wei not
  decomposed further (`test/montecarlo/ResidueDecomposition.t.sol`).
  The forfeited pure yield is read the same way: the hatch runs `_settlePure`, the helper the pure
  settle uses, so the lapsed-lock excess of the last pure-yield window returns to `protocolReserve`
  (`test/fix1112/HatchReturnsPureStaleExcess.t.sol`), and only the earned pure yield is forfeited. In a breached emergency the forfeit stays in the balance
  the haircut divides among the exits. The exit moves `backing()` and `owed()` by the same amount,
  so the identity holds and `owed()` reads high by the forfeits, never low. Documented in `README.md`
  (sections 1 and 4), `src/BlazePhoenixStaking.sol` (NatSpec of `emergencyWithdraw`) and
  `test/fix1102/EmergencyForfeitStaysOwed.t.sol`.
- **A breached emergency exit waits until the book is fresh.** In an emergency whose pot is short
  of the positive equity, `emergencyWithdraw` pays `equity · pot / Σ equity` and refuses
  (`Staking__StaleEquity`) while interest already debited from the book has not reached its
  positions. `syncEquity(user)`, permissionless and callable only in an emergency, attributes one
  position; the exit attributes the exiter's own. Once every borrower is attributed the exits go
  through, and what each is paid does not depend on the order of the exits on a book that is not
  recapitalised between them: `absorbBadDebt` stays open in an emergency, and a contribution from
  its caller raises the pot that later exits divide. On a sound book the
  exit pays net equity in full and does not wait. Documented in `src/BlazePhoenixStaking.sol`
  (`emergencyWithdraw`, `syncEquity`, `_attribute`) and
  `test/hardening/AttributionRefreshesEquity.t.sol`
  (`test_EQUITYFRESH_EMG_everySyncAndEveryExitLeavesTheAccumulatorAtTheStoredSum`: sync, refused
  exit, sync, three exits;
  `test_EQUITYFRESH_control_aTripOneSecondAfterThePokeStillWaitsForTheSync`;
  `testFuzz_EQUITYFRESH_EMG_aPokeBeforeTheTripNeverMakesAPayoutDependOnTheExitOrder`: the exit
  orders).
- **The borrower sweep credits what it settles.** The borrower window of the maintenance sweep
  settles every position it reaches, a seized one included, and credits the emission to the
  position instead of paying it: a later step of the same window can still book a loss, and
  LOSS-FIRST puts every loss on the books before anything leaves at par in that transaction. The
  credit stays owed (a term of `owed()`), `pendingRewards` quotes it, and the position's first
  settlement outside that window that does not defer pays it, `claimRewards` included: under a
  hard breach, or while the position's own loss is uncovered, that settlement defers again (the
  deferral conditions above). A position seized in full keeps its credit. Like any unpaid emission, `emergencyWithdraw` forfeits it. Documented in
  `docs/WHITEPAPER.md` (sections 3.1 and 3.2), `src/BlazePhoenixStaking.sol`
  (`_settlePendingRewards`, `maintStep`) and `test/hardening/MaintenanceBeforePayment.t.sol`.
- **Batch lock pokes take a list of any length.** `pokeExpiredLocks` takes a list that the caller
  supplies and pays for, so the protocol sets no cap on its length; the block gas limit bounds it,
  and an oversized batch reverts only the caller's own transaction. Entries that are not expired
  are skipped. Documented in `src/BlazePhoenixStaking.sol` (NatSpec of `pokeExpiredLocks`) and
  `docs/WHITEPAPER.md` (section 3.3).
- **Privileged roles act within their documented powers.** The guardian may pause new risk or
  declare an emergency at its discretion, with no cooldown; while paused, liquidations stop and
  interest keeps accruing, and `repay` stays open. The admin resumes the protocol and cancels an
  emergency once no breach remains. Neither role can move principal. Findings that need a role
  holder to use these powers as designed are out of scope. Documented in `README.md` (sections 1
  and 4) and `src/BlazePhoenixStaking.sol` (NatSpec of `pause`, `declareEmergency` and
  `cancelEmergency`).
- **`effectiveStakeOf` reads stored state.** It returns net stake as last written and does not
  project interest accrued since the position was last touched; `maxBorrowOf` is the projected
  limit that `borrow` accepts, and it reads 0 while `borrow` is closed (paused, in an
  emergency, or under a hard breach) or the room is below the 1,000 BZPX a borrow must move. It
  does not model the maintenance sweep that `borrow` runs first (`_autoMaintain`, LOSS-FIRST): when that sweep books another position's loss and
  leaves the book short, a `borrow` in the same block reverts with `Staking__InvariantBreached`
  although `maxBorrowOf` read a positive amount. `utilizationRate`, `currentInterestRateBps` and
  `getGlobalStats` read the book's totals the same way: as last written, without the interest
  accrued since the last transaction. Documented in `src/BlazePhoenixStaking.sol` (NatSpec of
  `effectiveStakeOf`, `maxBorrowOf`, `utilizationRate`, `currentInterestRateBps` and
  `getGlobalStats`).
- **Interest is priced at the rate its window starts with.** The interest index accrues in O(1):
  the window since the last update of the book is charged at the rate its starting utilisation
  reads, with no integral of the curve across the window. A book that transacts often follows the
  rate its falling stake raises; an idle one keeps its starting rate until the next transaction.
  A busy book is therefore charged slightly more, never more than the whole period at the final
  rate. Measured with 7.425M BZPX borrowed against 16M staked, over one year: 246,510.00 BZPX of
  interest with no transaction in between, 247,521.02 BZPX with one a day. Documented in
  `docs/INVARIANTS_AND_TIME.md` (R1) and `test/fix1102/InterestStaleWeight.t.sol`.
- **Emission a window does not release is not handed to later windows.** Each window releases
  only the delta of the emission curve over that window (`_windowReward`), damped while the boosted
  weight is below `MIN_EMISSION_WEIGHT` and capped by `rewardReserve`. A window with no weight, or
  one inside an emergency, releases nothing and the clock moves on. What is not released stays in
  `rewardReserve`; after `emissionEnd` only the admin can move it, only to the treasury, with
  `sweepUndistributedEmission`, which first settles everything still payable and is refused in an
  emergency or when the book would read a hard breach after it. Documented in
  `src/BlazePhoenixStaking.sol` (`_updateGlobal`, `_windowReward`, `sweepUndistributedEmission`),
  `README.md` (section 4 and Emission), `docs/WHITEPAPER.md` (section 6.2) and
  `test/hardening/EmissionResidueOrigin.t.sol`.

## Accepted and documented limits

- **The constructor names no guardian.** Until an admin grants `GUARDIAN_ROLE`, `pause` and
  `declareEmergency` revert for everybody. In `script/Deploy.s.sol`, `Deploy` grants it in the run
  that creates the contract, and stops when `GUARDIAN_ADDRESS` is missing. That run is several
  transactions and moves no BZPX: one cut before the grant leaves a contract with no guardian and
  with no BZPX, and `FundTranche`, the step that pays, refuses a contract that lacks one of the
  roles. Documented in `script/Deploy.s.sol` (header); tested in `test/DeploySteps.t.sol`.
- **The token must be a standard ERC-20.** The design assumes no fee on transfer, no rebasing, no
  receiver blacklist and no transfer pause; a fee-on-transfer token is rejected by the
  conservation guard. Reports that rely on a token breaking these assumptions are outside the
  design. Documented in `README.md` (Token assumption) and `docs/INVARIANTS_AND_TIME.md`
  (Asset boundary).
- **A lapsed lock keeps its boosted weight in the reward denominators until it is touched.** From
  `unlockTime` the position's own payout follows 1.00x: every settle splits its window at the
  unlock, on the emission curve for emission and on time for pure yield, pays the part after it at
  1.00x (`_postUnlockAtBase`), and returns the part its lapsed boost did not earn to the reserve
  that funded it (`rewardReserve` for emission, `protocolReserve` for pure yield). Its weight
  leaves the global denominators when the position is touched: by its own transaction, by the
  lock sweep that every transaction carries (a borrower whose interest the transaction has not
  attributed by the borrower sweep instead: the lock sweep passes over it, so that its settle books
  no loss after the sweep has paid), or by the permissionless `pokeExpiredLock` and
  `pokeExpiredLocks`. Until then, positions whose lock is still running share each window with
  that weight and are paid slightly less; while the flow follows the clock the split uses, the
  difference stays in the reserve and is not paid to the lapsed position. Measured with ten
  lapsing positions beside a seven-year staker: 164.19 BZPX
  less for the staker with one transaction a day (every lapsed weight normalised within
  43,200 s), 22,278.90 BZPX with no traffic at all.
  The split reads the curve, not the accumulator, so it is exact only where the flow inside the
  window followed the curve over an unchanged book. A book that shrank inside the window, a
  reserve that ran dry, an emergency halt (nothing flowed while the curve moved on) or a position
  that is a large part of its own denominator (normalising it would have shrunk the denominator
  too) moves the split. Pure yield is split on time, so debt that changes inside the window moves
  it too: interest that only began after the unlock is still paid at the lapsed boost for the
  share of the window that came before it. The payout stays between the 1.00x share and the
  lapsed share it replaces, and what is not paid stays in the reserve. Measured: a single
  730-day position left untouched to
  the end of the programme collects 117,300,000 of the 135,000,000 BZPX emitted, and the other
  17,700,000 stay in `rewardReserve`; a 90-day lock that lapses inside a 30-day halt collects
  5,077,812.31 BZPX instead of 5,095,890.41. Normalised at `unlockTime`, the same positions collect
  everything. Removing the weight at the exact instant needs per-day expiry buckets, which do not
  fit the EIP-170 size limit. Documented in `src/BlazePhoenixStaking.sol` (`_postUnlockAtBase`,
  `_flowEnd`, `_resync`), `docs/INVARIANTS_AND_TIME.md` (section 2 and R3),
  `test/fix1102/LockExpiryStaleWeight.t.sol`, `test/assurance/DeliveryIndex.t.sol` and
  `test/fix1027/StaleQuantityFamily.t.sol`.
- **A borrower's weight follows its interest when it is touched.** Interest lowers a borrower's
  net stake continuously, while its tracked weight keeps the equity of its last resync until a
  transaction reaches it: its own, or the borrower sweep that every transaction carries. Its own
  settle pays the live weight and returns the stale excess to `rewardReserve`; until the resync,
  debt-free positions share each window with the stale weight and are paid slightly less.
  Measured over one year with an idle 15M position at 7.425M of debt beside a 1M debt-free position:
  the debt-free position collects 2,711,370.26 BZPX of emission when nothing else transacts and
  2,751,090.27 BZPX when it claims daily. Documented in `src/BlazePhoenixStaking.sol`
  (`_autoMaintain`, `_atLiveWeight`) and `test/fix1102/InterestStaleWeight.t.sol`.
- **Bit 4 of `auditInvariants` is an upper bound, not an equality.** A position's weight keeps
  the equity of its last resync, while interest is debited from `totalStaked` as it accrues, so
  no stored total equals the equity the weights were built on. The bit therefore reads
  `totalBoostedEffective × 1e4 > (totalStaked + totalInterestAccruedGlobal) × boostByDays(2555)`
  or `totalBoostedPure > totalBoostedEffective`: stored stake plus all interest ever debited
  covers the stake of every build, on an idle book and in an emergency alike. It cannot read set
  on a correct book, and its first term widens as interest accrues: an excess of weight smaller
  than `maxBoost ×` (debt plus interest accrued) passes it. `totalPositiveEquity` is not a bound
  for the effective weight: an attribution that no resync follows lowers it while the weight
  stays. Pinned in `test/hardening/AuditBit4Clock.t.sol`.
- **A seizure's keeper bonus is paid at par inside the borrower sweep.** It is the one payment the
  maintenance sweep makes ahead of a loss it may still book: when the borrower window seizes a
  position, the caller's bonus (`LIQ_BONUS_BPS`, at most 5% of the seized debt) leaves at once,
  and a later step of the same window can still book a loss. No bonus is paid into a pot that
  already reads as breached (`_hardBreach()`), by the caller's own loss too: every entry that
  carries the borrower window, the batch `pokeExpiredLocks` included, books its caller's own
  loss before the window starts, and `liquidate` books its caller's own loss before the
  seizure it makes; the bonus then stays in `protocolReserve`. Deferring it would need value
  held in flight across the window, outside every owed quantity the contract keeps. Documented
  in `docs/WHITEPAPER.md` (section 3.1), `src/BlazePhoenixStaking.sol`
  (`_autoMaintain`, `pokeExpiredLocks`, `liquidate`, `_executeLiquidation`) and
  `test/hardening/MaintenanceBeforePayment.t.sol`
  (`test_LOSSFIRST_documents_theSeizureBonusIsPaidAtParAheadOfTheWindowsLoss`: the caller is
  paid the seized position's equity, never more than its own collateral, and the window then
  books a loss that leaves the pot short; `test_LOSSFIRST_theCarriersOwnLossIsBookedBeforeTheSeizureBonus`,
  `test_LOSSFIRST_theCarriersOwnLossIsBookedBeforeTheBatchPokesSeizureBonus` and
  `test_LOSSFIRST_theCarriersOwnLossIsBookedBeforeItsOwnLiquidationsBonus`: a caller whose own
  loss leaves the pot short is paid no bonus by the window its transaction or its batch carries,
  nor by the seizure it makes itself).
- **A loss not yet recorded is read only in part.** `owed()` and the `owed` and `deficit` of
  `solvency()` are lower bounds (its `surplus` and `collateralRatio()` upper bounds), and
  `isSolvent()` reads through them: a borrower whose accrued debt has passed her stake carries a
  loss nothing has recorded yet, and the read nets it against the other claims, so it can read
  solvent with no deficit while the claims exceed the backing; past the other positions' stakes net
  of their debts and the reserves, the floors of `_owed()` cap the netting, and the deficit read is
  never above the real one. Until the borrower window's next sweep reaches the position (each user
  transaction outside a pause scans `_maintBudget()` borrowers from a rotating cursor, at most
  `MAINT_MAX_SCAN`, skipping its caller), or a keeper liquidates it, or the borrower exits in an
  emergency, or anyone calls `syncEquity` on it in an emergency, withdrawals and claims are paid at par in arrival order.
  A withdrawal or claim paid at par in that interval can turn `isSolvent()` from true to false
  with no new loss: the exit takes out of the book the stake the read was netting the unrecorded
  loss against, so the floors of `_owed()` begin to show a part of a loss that already existed.
  The position is paid what it was owed, and the gap between the claims and the backing is the
  same before and after the exit; what changes is how much of it the read shows. Documented in
  `src/BlazePhoenixStaking.sol` (`_owed`, `owed`, `isSolvent`, `solvency`) and
  `test/hardening/UnbookedLossReadIsALowerBound.t.sol` (the read deficit is bounded by the real one;
  `test_OWEDREAD_documents_anUnbookedLossReadsSolventUntilTheSweepBooksIt`: the loss reads solvent
  until the sweep a pure staker's own claim carries books it).
  The reserve withdrawal does not rely on this read: `withdrawReserve` pays at most
  `protocolReserve − U`, floored at 0, where U is the interest already debited from the book and
  not yet charged to any position, so the reserve that will cover the unrecorded loss of a position
  last charged while healthy stays in the pot (`test/fix1130/ReserveLeavesOnlyOnceCollected.t.sol`).
  Two things follow. A position already charged whose stake is below its debt, and not yet
  liquidated, carries a loss that is not in U; the withdrawal does not hold it back, and the
  liquidation that records it is open to anyone. After a period with no activity U is large, so a
  withdrawal pays less, or nothing, until the book is touched.
- **The overdraw-aware read of `owed` costs gas on every guarded transaction.** `_owed()` counts
  the protocol reserve net of `stakedOverdraw`, so the read of a book whose reserve covers an open
  overdraw is not a breach anyone can trip. That is one more storage read per `_owed()`: measured
  per transaction, +134 to +138 gas on a deposit, claim, withdraw, first borrow or liquidation of a
  stake-only or distressed book, +402 on a book with debt (three reads), 0 on a repay, and +2,134
  to +2,402 on a view called cold as its own transaction (a view read by `eth_call` pays nothing).
  The runtime grows by 22 bytes. No form that reads the same answer costs less.
  Documented in `src/BlazePhoenixStaking.sol` (`_owed`) and
  `test/hardening/OverdrawTheReserveCoversReadsSolvent.t.sol`.
- **One wei of debt registers a borrower.** `deposit` and `borrow` refuse less than 1,000 BZPX, but a
  partial `repay` can leave one wei of debt, so a wallet can hold a position in the borrower
  registry with dust. The rotating borrower window then has more entries to pass before it returns
  to a given borrower. What dust can cost others is bounded by the window budget, not by the
  registry: the budget grows by one entry per 50 registered and stops at 10, so a registry past
  450 entries adds no work to any transaction, and every transaction still completes. Each entry
  takes a stake of at least 2,000 BZPX when it borrows (a borrow moves at least 1,000 and at most
  half of a stake without debt), `withdraw` refuses that stake while the wei is owed, and
  `liquidate` stays open to anyone, so the window is never the only path to an underwater borrower.
  A minimum anchored to emission instead would not bind: the stake that earns one wei per second on
  a book weighing the whole programme is `TOTAL_REWARDS / INITIAL_REWARD_PER_SEC` wei, below 1e-9
  BZPX. Documented in
  `test/hardening/DustBorrowerRegistry.t.sol`.
- **A deposit, a top-up or a borrow moves at least 1,000 BZPX; `repay` and `withdraw` take any amount
  above zero.** With less than 2,000 BZPX of stake a wallet cannot borrow: the least a borrow moves is
  1,000 and the LTV limit is 50 %. With a debt already open the smallest stake that can borrow again
  is 2,000 BZPX plus three times the debt. Near the limit of 15,000,000 BZPX per wallet, a distance
  below 1,000 cannot be used: a deposit of that distance is refused with `Staking__BelowMinimum` and
  one of 1,000 with `Staking__CapExceeded`, although `remainingStakeCapacity` publishes the distance as
  it is. `maxBorrowOf` publishes a room below 1,000 as 0. It rounds the room under the 75 % ceiling
  down, and `borrow` floors the ratio it compares, so in the last few wei `borrow` may accept slightly
  more than `maxBorrowOf` publishes, never less. A borrower with less than 1,000 BZPX free uses
  `repay`: while the debt is at most the stake plus the amount paid, it raises `healthFactor` at least
  as much as the same amount of stake would. The minimum bounds the call and not the balance: a partial
  `withdraw`, interest or a liquidation can leave a stake below it, and that stake can still be
  withdrawn. Documented in `src/BlazePhoenixStaking.sol` (`MIN_ACTION_AMOUNT`),
  `test/fix1125/MinimumActionAmount.t.sol` and `test/attack/MinimumActionAttack.t.sol`.
- **BZPX sent straight to the staking address is lost to the protocol.** The tokens live in the
  custody cells, and `backing()` counts the live cells only. A plain ERC-20 `transfer` to the
  staking address raises neither `backing()` nor `owed()`, covers no loss, and no door moves it
  afterwards: there is no rescue function, by design. Nobody else's position changes. To cover a
  recorded loss use `absorbBadDebt`; to fund the programme use `fundEmission`. A plain transfer to
  a live cell does count as backing, up to the token's wallet cap. Documented in
  `test/livetoken/RawTransfers.t.sol`.
- **What a holder-reward tracker pays to a cell belongs to nobody.** Cells opened while a tracker is
  on are born renounced and are paid nothing. If the token switches a tracker on after the cells are
  open, it may pay them until somebody renounces for them. A payment that lands inside a staking
  transaction is set aside in `excess`, to the wei: the transaction settles as it would without it,
  exits included, and nobody is credited. Those tokens stay in the cell for good: there is no
  rescue function, by design. A payment that lands between staking transactions counts as backing,
  like any plain transfer to a live cell, and is credited to nobody either. Anyone can call
  `renounceHolderRewards()` on each open cell, once, and the tracker stops paying it; what the
  tracker already owes that cell can still arrive. Tested in
  `test/livetoken/ForeignWindow.t.sol`, `test/livetoken/CellCustody.t.sol` and, against the live
  token, `test/fork/BzpxLiveToken.fork.t.sol`.
- **Custody trusts the token to report a transfer truthfully, and to move it before it calls out.**
  Money that arrives while a transfer runs is told apart from the transfer by the balances around
  it. A token that returned `true` and moved nothing would leave the amount in `excess`. A token that
  ran foreign code before moving the balance could have a deposit refused. A fee on transfer is
  refused, unless something else paid it in the same transaction. The live BZPX moves the balance
  first and takes no fee.
- **A loan nobody touches for decades can close `withdraw` until somebody pays the loss or trips the
  breaker.** Interest keeps growing on a position left alone, and long after the eight years of the
  programme its debt can outgrow its stake. The earliest case found is 19.12 years after launch, with
  the whole programme paid: two loans of 7,500,000 BZPX on stakes of 15,000,000, taken at their
  ceiling on the first day, and one visit a month until 94.4 % of all the stake is lent. After 30 more
  days in which nobody calls the contract, settling the two loans books 19,762.14 BZPX more than the
  protocol reserve holds, and `withdraw` refuses with `Staking__InvariantBreached`, also to positions
  without debt. 29 days leave no loss, and with one visit a day both loans are closed in time. Two
  calls that need no role open the way out: `absorbBadDebt` with exactly the loss, after which every
  exit pays in full, rewards included; or `tripBreaker`, after which `emergencyWithdraw` pays each
  position its stake less its debt and the interest due, and the unpaid rewards are given up. None of
  this was seen inside the eight years. Tested in `test/deep/LongTailExits.t.sol` and `test/deep/TwinReplays.t.sol`.
- **After an external loss and a cancelled emergency, the last full exit can be refused for a dust.**
  If BZPX leave the custody by no path of this contract, and an emergency is declared and then
  cancelled, the last position that withdraws everything can be refused for less than 1e10 wei
  (0.00000001 BZPX). Withdrawing slightly less succeeds. Seen once in the 16,866 transactions of the
  bytecode differential, never in the 83,188 that followed, and once in a later campaign. No test in
  this repository pins it yet.
- **If BZPX transfers stop, debt cannot be repaid and its interest runs until an emergency is
  declared.** `deposit`, `repay` and `fundEmission` refuse with `Staking__TransferFailed`.
  `claimRewards` and `withdraw` go through: what they owe is set aside for the wallet to the wei.
  Once transfers work again `claimRewards` pays it, also to a wallet with nothing staked any more. It
  pays what fits in the wallet under the token's limit; the rest stays set aside until the wallet has
  room and claims again. While an emergency is active it is `emergencyWithdraw` that pays it, and that
  closes the position. The guardian's
  `declareEmergency` stops the interest. Tested on the live token in `test/fork/BzpxFrozenAndTranches.fork.t.sol`.

## Out of scope

- **The BZPX token itself.** How this contract consumes the token is in scope. Documented in
  `SECURITY.md` (Scope).
- **Deployed addresses.** The staking contract is not deployed and no address is published, so a
  report about any address presented as this contract, or about an earlier version, does not
  apply. Documented in `README.md` (Status) and `docs/WHITEPAPER.md` (header).
- **Code outside the current source.** Reports must target the source in this repository; where
  any other text differs from it, the source wins. Documented in `README.md` (Status) and
  `docs/VERSION_HISTORY.md`.
- **Issues already fixed.** A finding fixed on the default branch before the report arrives is
  already known. Duplicates are settled as `SECURITY.md` (Bounty programme) sets out.
