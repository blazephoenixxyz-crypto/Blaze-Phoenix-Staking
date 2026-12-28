// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";

/// @notice SWEEP-SOLVENT. Oracle: `sweepUndistributedEmission` sends the emission residue to the
///         treasury only when the book still reads solvent after it, the rule `withdrawReserve`
///         already follows for the other protocol-owned balance.
///         The book: the full programme funded and a first year with an empty pool. The schedule
///         itself closes at exactly the budget and leaves no tail, so the residue is that year's
///         scheduled emission, E(start + 365 days) = R0 · 365 days = 23.25M − 7 104 000 wei
///         (R0 = ⌊90M / 2920 days⌋ + ⌊24M / 730 days⌋, derived in Python), which has no recipient and stays in
///         `rewardReserve` after `emissionEnd`. Then one pure staker and one borrower at the maximum
///         ratio left untouched for 32 years. Carol's interest has outgrown what `totalStaked`
///         holds, so `totalStaked + protocolReserve < totalDebt`; the residue is what still keeps
///         `_owed()` covered.
///         Red at d9b9b16: the sweep went through and left a 28,544e18 deficit on a book that read
///         solvent.
contract EmissionSweepKeepsTheBookSolventTest is Base {
    function _book() internal {
        _book(32);
    }

    function _book(uint256 years_) internal {
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);   // the empty first year: its emission is the residue
        vm.prank(alice);
        staking.deposit(10_000e18, 90);
        vm.prank(carol);
        staking.deposit(1_000_000e18, 90);
        vm.roll(block.number + 11);
        uint256 maxC = staking.maxBorrowOf(carol);
        vm.prank(carol);
        staking.borrow(maxC);
        vm.roll(block.number + 11);
        vm.warp(vm.getBlockTimestamp() + years_ * 365 days);
    }

    function test_SWEEP_residueThatCoversTheClaimsStaysInThePot() public {
        _book();
        assertTrue(staking.isSolvent(), "setup: the book reads solvent before the sweep");
        uint256 t0 = token.balanceOf(treasury);
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__InvariantBreached.selector);
        staking.sweepUndistributedEmission();
        assertEq(token.balanceOf(treasury), t0, "the residue left while the pot needed it");
        assertTrue(staking.isSolvent(), "the book still reads solvent");
    }

    /// The healthy case is unchanged: with no hidden loss the residue is owed to nobody and leaves,
    /// all of it: the empty first year's emission, 23.25M − 7 104 000 wei.
    function test_SWEEP_residueLeavesFromAHealthyBook() public {
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);   // the empty first year: its emission is the residue
        vm.prank(alice);
        staking.deposit(10_000e18, 90);
        vm.roll(block.number + 11);
        vm.warp(vm.getBlockTimestamp() + 17 * 365 days);
        uint256 t0 = token.balanceOf(treasury);
        vm.prank(admin);
        staking.sweepUndistributedEmission();
        assertEq(token.balanceOf(treasury) - t0, 23_249_999_999_999_999_992_896_000, "the residue reached the treasury");
        assertTrue(staking.isSolvent(), "the book reads solvent after it");
    }

    /// A paused lock poke runs the global accrual without attributing anyone (the sweep is off).
    function _freshReadPaused() internal {
        vm.prank(admin);
        staking.grantRole(keccak256("GUARDIAN_ROLE"), keeper);
        vm.prank(keeper);
        staking.pause();
        vm.prank(keeper);
        staking.pokeExpiredLock(alice);
    }

    /// The residue alone crosses the floor: the same block's poke has already run the global
    /// accrual, so the book read before the sweep is the fresh one and it is solvent; only the
    /// transfer of the residue opens the breach. A read taken before the residue leaves passes.
    function test_SWEEP_residueIsReadAfterItLeaves() public {
        _book(31);   // the first year in which the residue holds the floor
        _freshReadPaused();
        assertTrue(staking.isSolvent(), "setup: the fresh book reads solvent before the sweep");
        assertLt(
            staking.totalStaked() + staking.protocolReserve(), staking.totalDebt(),
            "setup: the residue is what keeps the floor"
        );
        uint256 t0 = token.balanceOf(treasury);
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__InvariantBreached.selector);
        staking.sweepUndistributedEmission();
        assertEq(token.balanceOf(treasury), t0, "the residue left while the pot needed it");
    }

    /// The book: emission funded, a small pure stake, one borrower at the maximum ratio left
    /// untouched for 40 years, then a fresh paused read.
    uint256 internal constant DUST = 1e10;   // CONSERVATION_DUST, mirrored

    /// Alice's small pure stake: 100 tokens on a fresh 90-day lock, below the 1,000 the pure yield
    /// is divided by, so most of the pure share goes to the reserve. A deposit cannot be that small:
    /// she deposits the minimum, exits down to it once her lock lapses, and locks again. Runs
    /// before the emission is funded and before anyone borrows.
    function _smallPureStake() internal {
        vm.prank(alice);
        staking.deposit(1_000e18, 90);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        vm.roll(vm.getBlockNumber() + 11);
        vm.startPrank(alice);
        staking.withdraw(900e18);
        staking.lock(90);
        vm.stopPrank();
        assertEq(staking.totalStaked(), 100e18, "setup: a pure stake below the minimum weight");
    }

    function _reserveBook() internal {
        _smallPureStake();
        vm.prank(admin);
        staking.fundEmission(50_000_000e18);
        vm.prank(carol);
        staking.deposit(1_000_000e18, 90);
        vm.roll(vm.getBlockNumber() + 11);
        uint256 maxC = staking.maxBorrowOf(carol);
        vm.prank(carol);
        staking.borrow(maxC);
        vm.roll(vm.getBlockNumber() + 11);
        vm.warp(vm.getBlockTimestamp() + 40 * 365 days);
        _freshReadPaused();
    }

    function _stakeAndDebt(address who) internal view returns (uint256 s, uint256 d) {
        (s, d, , , , , , , , , , , , ) = staking.getUserInfo(who);
    }

    function _withdraw(uint256 ask) internal returns (uint256 paid) {
        uint256 t0 = token.balanceOf(treasury);
        vm.prank(admin);
        staking.withdrawReserve(ask);
        paid = token.balanceOf(treasury) - t0;
    }

    /// `withdrawReserve` pays only revenue a position has already paid. On this book no position
    /// has paid anything: carol is the only debtor and her stake is what she deposited, so every
    /// wei in the reserve is the cut of interest debited from the book and charged to nobody, and
    /// `totalStaked + rewardReserve` is below `totalDebt`: the reserve is what keeps the pot
    /// covering every claim. Nothing may leave.
    /// Oracle: the treasury's token balance. That nothing was collected is read from carol's stake
    /// (the per-position ledger), never from the reserve or the counters the cap reads.
    /// What makes it red (measured): the holdback counting half the uncharged interest pays
    /// 281,285.69e18; the holdback dropped with the breach read first (67ba48f shape) pays the
    /// whole reserve, 630,285.69e18. At 5424451 the call itself reverted
    /// `Staking__InvariantBreached` (the whole reserve passed the cap and the read after it refused
    /// it): red there by the revert, before this assertion is reached.
    function test_SWEEP_reserveThatCoversTheClaimsStaysInThePot() public {
        _reserveBook();
        assertLt(
            staking.totalStaked() + staking.rewardReserve(), staking.totalDebt(),
            "setup: the reserve is what keeps the floor"
        );
        assertGt(staking.protocolReserve(), 0, "setup: there is a reserve to ask for");
        (uint256 sc, ) = _stakeAndDebt(carol);
        assertEq(sc, 1_000_000e18, "setup: the only debtor has paid nothing");
        assertEq(_withdraw(type(uint256).max), 0, "the reserve paid revenue no position had paid");
    }

    /// The book where revenue has been collected: emission funded, a small pure stake, carol
    /// borrowing `borrowBps_` of her maximum, `charged_` seconds of interest, then a pause and
    /// carol's own touch, which charges her (the borrower sweep is off while paused). After it
    /// nothing debited is left uncharged: U = 0, read from her stake.
    /// @return r1 the reserve, g1 the interest debited from the book, s1 carol's stake, all at
    ///         that touch.
    function _collectedBook(uint256 borrowBps_, uint256 charged_)
        internal returns (uint256 r1, uint256 g1, uint256 s1)
    {
        _smallPureStake();
        vm.prank(admin);
        staking.fundEmission(50_000_000e18);
        vm.prank(carol);
        staking.deposit(1_000_000e18, 90);
        vm.roll(vm.getBlockNumber() + 11);
        uint256 b = staking.maxBorrowOf(carol) * borrowBps_ / 10_000;
        vm.prank(carol);
        staking.borrow(b);
        uint256 g0 = staking.totalInterestAccruedGlobal();
        vm.warp(vm.getBlockTimestamp() + charged_);
        vm.prank(admin);
        staking.grantRole(keccak256("GUARDIAN_ROLE"), keeper);
        vm.prank(keeper);
        staking.pause();
        vm.prank(carol);
        staking.repay(1);
        r1 = staking.protocolReserve();
        g1 = staking.totalInterestAccruedGlobal();
        (s1, ) = _stakeAndDebt(carol);
        assertEq(1_000_000e18 - s1, g1 - g0, "setup: every wei debited from the book has been charged to carol");
    }

    /// @dev What the same request pays in the same block once the global accrual has already run.
    ///      `byClaim` picks who ran it. False: the admin funding 1 wei of emission, the entry point
    ///      that runs `_updateGlobal` and touches no position. True: a claim by the debt-free alice
    ///      while paused, which charges nobody and settles her own yield.
    ///      Also the slice that accrual debited and what the reserve gained in that transaction.
    ///      The branch is thrown away.
    function _paidAfterAnAccrual(bool byClaim, uint256 ask, uint256 r1, uint256 g1, uint256 s1)
        internal returns (uint256 paid, uint256 slice, uint256 gain)
    {
        uint256 snap = vm.snapshotState();
        vm.prank(byClaim ? alice : admin);
        if (byClaim) staking.claimRewards(); else staking.fundEmission(1);
        (uint256 s, ) = _stakeAndDebt(carol);
        assertEq(s, s1, "setup: the accrual charged nobody");
        slice = staking.totalInterestAccruedGlobal() - g1;
        gain = staking.protocolReserve() - r1;
        paid = _withdraw(ask);
        vm.revertToState(snap);
    }

    /// min(ask, max(0, r - u)): the request against the collected part of the reserve.
    function _capped(uint256 ask, uint256 r, uint256 u) internal pure returns (uint256) {
        uint256 collected = r > u ? r - u : 0;
        return ask < collected ? ask : collected;
    }

    /// The cap is read on the book as of now. Carol has been charged 30 days of interest, so the
    /// reserve holds revenue she paid (R1 > 0, U = 0); then 30 days pass that nobody is charged
    /// for. The book of the last touch still shows all of R1 as collected. On the book as of now
    /// the elapsed slice has been debited: its cut is in the reserve and all of it is uncharged,
    /// so the collected part is R1 + cut - slice, smaller than R1 by the pure stakers' share.
    /// Oracle: the treasury's token balance on two branches of the same block. On one a third
    /// party runs the global accrual before the admin withdraws; on the other the admin withdraws
    /// first. The same request must pay the same wei on both.
    /// The second assertion is a ledger identity, not an independent oracle: R and U come from
    /// the public counters the cap reads. It pins the amount where the two branches agree.
    /// What makes it red (measured): without the accrual in `withdrawReserve` the direct call pays
    /// R1 = 1292356131369862785346 and the branch 1150059124520547731083, the pure stakers' share
    /// less; with the holdback dropped as well the branch pays R1 + cut = 2588415288904109231082.
    /// With the holdback at half the uncharged interest the two branches agree and the second
    /// assertion fails, 1869237206712328481083 paid. At 5424451 (no holdback) the two branches
    /// agree as well and the second assertion fails, R1 + cut paid.
    function test_SWEEP_reserveIsReadOnTheBookAsOfNow() public {
        (uint256 r1, uint256 g1, uint256 s1) = _collectedBook(10_000, 30 days);
        assertGt(r1, 0, "setup: the reserve holds revenue carol has paid");
        vm.warp(vm.getBlockTimestamp() + 30 days);
        (uint256 paidFresh, uint256 slice, uint256 cut) =
            _paidAfterAnAccrual(true, type(uint256).max, r1, g1, s1);
        assertGt(slice, cut, "setup: the book of the last touch and the book as of now give different caps");
        assertGt(r1 + cut, slice, "setup: the collected part is above the holdback, R > U");
        uint256 paid = _withdraw(type(uint256).max);
        assertEq(paid, paidFresh, "the cap was read on the book of the last touch");
        assertEq(paid, r1 + cut - slice, "the reserve paid the slice nobody has been charged");
    }

    /// The same branches over the family, blind: the share of the maximum carol borrows, the
    /// window she is charged for, the window nobody is charged for, and the request (1 wei, an
    /// amount, everything). Registered before the first run: a failure is one wei of difference
    /// between the direct withdrawal and the one after a pure accrual, or between the payment and
    /// min(ask, max(0, R1 + cut - slice)).
    /// The pure accrual is the admin funding 1 wei of emission: `_updateGlobal` and nothing else
    /// on the reserve or on a position. A claim is not that accrual once the claimant's lock has
    /// lapsed: her settle returns to the reserve the yield she earned past the unlock at the
    /// lapsed weight, so the reserve gains more than the cut and the same request pays that much
    /// more. The first run of this fuzz used the claim as the accrual and went red on it
    /// (measured: 45.59 % of the maximum, charged 8,806,278 s, idle 1,297,780 s, everything asked;
    /// the direct withdrawal and the pure accrual both paid 1201836709583486750664, the claim
    /// branch 692297885725368355 more, to the wei what its settle added to the reserve). The claim
    /// stays as a third branch with the limit written as what it is: it pays by its own book, and
    /// its reserve is never below the pure one.
    function testFuzz_SWEEP_capDoesNotDependOnWhoRanTheAccrual(
        uint256 borrowBps, uint256 charged, uint256 idle, uint256 ask
    ) public {
        borrowBps = bound(borrowBps, 100, 10_000);
        charged = bound(charged, 0, 200 days);
        idle = bound(idle, 0, 60 days);
        ask = ask % 3 == 0 ? type(uint256).max : (ask % 3 == 1 ? 1 : bound(ask, 1, 200_000e18));
        (uint256 r1, uint256 g1, uint256 s1) = _collectedBook(borrowBps, charged);
        vm.warp(vm.getBlockTimestamp() + idle);
        (uint256 paidPure, uint256 slice, uint256 cut) = _paidAfterAnAccrual(false, ask, r1, g1, s1);
        (uint256 paidClaim, , uint256 gain) = _paidAfterAnAccrual(true, ask, r1, g1, s1);
        uint256 paid = _withdraw(ask);
        assertEq(paid, paidPure, "the cap was read on the book of the last touch");
        assertEq(paid, _capped(ask, r1 + cut, slice), "the reserve paid the slice nobody has been charged");
        assertGe(gain, cut, "limit: a settle took from the reserve");
        assertEq(paidClaim, _capped(ask, r1 + gain, slice), "limit: the claim branch did not pay by its own book");
    }

    /// The limit of the rule, pinned on one book: carol charged for 100 days, then 15 days nobody
    /// is charged for, so alice's 90-day lock lapsed 25 days ago. Her claim runs the same accrual
    /// and then returns the excess of her yield to the reserve; all of that excess reaches the
    /// collected part, wei for wei, and the direct withdrawal still equals the pure accrual.
    /// Measured: the pure accrual adds 649881091849314827796 to the reserve and the claim
    /// 652189921494937221891; the claim branch pays 2308829645622394095 more, the difference.
    /// A statement of the limit, not a red test of the cap: green at 5424451 as well.
    function test_SWEEP_aLapsedLockSettleRaisesTheCollectedPartByItsExcess() public {
        (uint256 r1, uint256 g1, uint256 s1) = _collectedBook(10_000, 100 days);
        vm.warp(vm.getBlockTimestamp() + 15 days);
        (uint256 paidPure, uint256 slice, uint256 cut) =
            _paidAfterAnAccrual(false, type(uint256).max, r1, g1, s1);
        (uint256 paidClaim, , uint256 gain) = _paidAfterAnAccrual(true, type(uint256).max, r1, g1, s1);
        assertGt(gain, cut, "setup: the lapsed lock's settle returned its excess to the reserve");
        assertGt(r1 + cut, slice, "setup: the collected part is above the holdback, R > U");
        assertEq(_withdraw(type(uint256).max), paidPure, "the cap was read on the book of the last touch");
        assertEq(paidClaim - paidPure, gain - cut, "the excess did not reach the collected part wei for wei");
    }

    /// The read after the reserve leaves, on the book where it still decides: a loss already
    /// charged to a position and not yet booked. Carol has been charged her 40 years of interest
    /// (U = 0) and her stake is below her debt; no emission backs the pot, so the reserve is what
    /// keeps `totalStaked + protocolReserve` above `totalDebt`. The cap lets the collected reserve
    /// through; the read after it leaves passes the last wei that keeps every claim covered and
    /// refuses the next one. Paused so that charging carol does not liquidate her (the borrower
    /// sweep is off). A control of an existing gate: green at 5424451 as well.
    /// Threshold from public views: thr = backing + DUST - (owed - L), L = TS + RR + PR - TD.
    function test_SWEEP_chargedLossKeepsTheReserveThatCoversIt() public {
        _smallPureStake();
        vm.prank(carol);
        staking.deposit(1_000_000e18, 90);
        vm.roll(vm.getBlockNumber() + 11);
        uint256 maxC = staking.maxBorrowOf(carol);
        vm.prank(carol);
        staking.borrow(maxC);
        uint256 g0 = staking.totalInterestAccruedGlobal();
        vm.roll(vm.getBlockNumber() + 11);
        vm.warp(vm.getBlockTimestamp() + 40 * 365 days);
        vm.prank(admin);
        staking.grantRole(keccak256("GUARDIAN_ROLE"), keeper);
        vm.prank(keeper);
        staking.pause();
        vm.prank(carol);
        staking.repay(1);   // charges carol: nothing debited is left uncharged

        (uint256 sc, uint256 dc) = _stakeAndDebt(carol);
        assertEq(sc, 1_000_000e18 - (staking.totalInterestAccruedGlobal() - g0), "setup: U = 0");
        assertLt(sc, dc, "setup: carol's stake is below her debt");
        assertTrue(staking.isSolvent(), "setup: the book reads solvent");
        assertEq(staking.totalBadDebt(), 0, "setup: no bad debt booked");
        assertEq(staking.stakedOverdraw(), 0, "setup: no overdraw");
        uint256 ledger = staking.totalStaked() + staking.rewardReserve() + staking.protocolReserve();
        assertGt(ledger, staking.totalDebt(), "setup: the ledger covers the debt");
        uint256 l = ledger - staking.totalDebt();
        uint256 thr = staking.backing() + DUST - (staking.owed() - l);
        assertGt(thr, l, "setup: the threshold is above L");
        assertLe(thr + 1, staking.backing(), "setup: the transfer does not decide");
        assertLe(thr + 1, staking.protocolReserve(), "setup: the cap does not decide");

        uint256 snap = vm.snapshotState();
        uint256 t0 = token.balanceOf(treasury);
        vm.prank(admin);
        staking.withdrawReserve(thr);
        assertEq(token.balanceOf(treasury) - t0, thr, "the last wei that keeps every claim covered leaves");
        assertTrue(staking.isSolvent(), "the book reads solvent after it");
        vm.revertToState(snap);

        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__InvariantBreached.selector);
        staking.withdrawReserve(thr + 1);
        assertEq(token.balanceOf(treasury), t0, "the reserve left while the pot needed it");
        assertTrue(staking.isSolvent(), "the book still reads solvent");
    }
}
