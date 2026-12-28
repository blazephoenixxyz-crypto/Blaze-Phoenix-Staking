// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {EmissionShareHandler} from "./EmissionShareInvariant.t.sol";
import {Pot} from "../Pot.sol";

/// @notice I7 for the reward debts: `_checkpoint` rounds `rewardDebt` and `pureYieldDebt` UP.
///
/// A floored debt hands the position the dropped fraction (< 1 wei) at every resync. The
/// accumulator's own floor leaves a cushion of (R·WAD mod tbe) / WAD per window, under 1 wei once
/// the weight is dust (tbe < 1e18), so with dust weights the sum paid could pass the sum
/// distributed, and the wei came out of the balance that backs principal and reserves: the last
/// exit came up short. Rounded up, each constant-weight segment pays
/// floor(w·A1) − ceil(w·A0) <= w·(A1 − A0), so Σ paid <= Σ distributed, in both channels.
///
/// RED at 1f54743 (debts floored), GREEN with the debts rounded up.
///
/// A deposit is 1,000 tokens at least, so dust weights come from exits: the crumbs are left BEFORE the
/// emission is funded (or the loan opened). Nothing was distributed by then, so the windows at full
/// weight leave no cushion that could hide an overpaid wei.
contract DebtRoundsUpTest is Base {
    uint256 constant WAD = 1e18;
    /// Slot of the private `_users` mapping, as in BlazePhoenixStaking.t.sol. Every read checks
    /// the staked word against `getUserInfo`, so a layout change fails loudly.
    uint256 constant USERS_SLOT = 36;
    uint256 constant MIN_AMOUNT = 1_000e18;
    uint256 constant OFF_REWARD_DEBT = 2;
    uint256 constant OFF_PURE_DEBT = 3;
    uint256 constant OFF_BE = 6;   // trackedBoostedEffective
    uint256 constant OFF_BP = 7;   // trackedBoostedPure

    EmissionShareHandler h;
    address[] syb;
    uint256 clk;
    uint256 bn;   // own clock: via_ir caches block.timestamp / block.number inside a test

    function _word(address a, uint256 off) internal view returns (uint256) {
        uint256 base = uint256(keccak256(abi.encode(a, USERS_SLOT)));
        (uint256 st,,,,,,,,,,,,,) = staking.getUserInfo(a);
        assertEq(uint256(vm.load(address(staking), bytes32(base))), st, "USERS_SLOT: staked word moved");
        return uint256(vm.load(address(staking), bytes32(base + off)));
    }

    /// Σ paid <= Σ distributed, and the balance still backs principal plus both reserves (the
    /// over-paid wei left from there). Only for books without debt: a loan leaves the balance.
    function _assertWhole(string memory tag) internal view {
        assertLe(staking.totalRewardsPaid(), staking.totalRewardDistributed(), string.concat(tag, ": paid above distributed"));
        assertGe(
            Pot.held(staking),
            staking.totalStaked() + staking.rewardReserve() + staking.protocolReserve(),
            string.concat(tag, ": balance below principal plus reserves")
        );
    }

    /// `a` enters, waits its 90 days and leaves all but `keep` wei: unlocked, unboosted, eleven blocks on.
    function _leave(address a, uint256 keep) internal {
        uint256 enters = keep < MIN_AMOUNT ? MIN_AMOUNT : keep + 1;
        vm.prank(a);
        staking.deposit(enters, 90);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        vm.roll(vm.getBlockNumber() + 11);
        vm.prank(a);
        staking.withdraw(enters - keep);
        (uint256 st,,,,,,,,,,,,,) = staking.getUserInfo(a);
        assertEq(st, keep, "setup: the remainder is not the one asked for");
    }

    /// The scenario opens on a book in dust that never distributed a wei.
    function _assertOpensInDust() internal view {
        uint256 w = staking.totalBoostedEffective();
        assertGt(w, 0, "setup: nobody is inside");
        assertLt(w, 1_000e18, "setup: the book is not under the minimum emission weight");
        assertEq(staking.totalRewardDistributed(), 0, "setup: the entry left a cushion");
        assertEq(staking.accRewardPerShare(), 0, "setup: the emission index already moved");
        assertEq(staking.accPureYieldPerShare(), 0, "setup: the pure index already moved");
    }

    // ── the shrunk sequence (invariant_ATK_INV_paidLeDistributedLeCurveLeCap, dust tbe 3.2e9) ──

    function _replay() internal {
        h = new EmissionShareHandler(staking, token, false);
        h.stake(1, MIN_AMOUNT);
        h.stake(3, MIN_AMOUNT);
        h.warp(90 days);
        h.unstake(1, MIN_AMOUNT - 7904);
        h.unstake(3, MIN_AMOUNT - (3153600000 + 24404 + 6067));
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        _assertOpensInDust();
        h.warp(2512104316065048546728235137552254);
        h.claim(11);
        h.warp(3100);
        h.warp(90);
        h.unstake(24075, 6067);
        h.unstake(22179, 24404);
        h.warp(600);
        h.claim(8669);
        h.warp(11000);
        h.warp(69120000);
        h.unstake(917014145060871325680039935, 822030486856125219702111194921492861426133);
        h.warp(5666);
        h.unstake(2043, 3153600000);
        h.unstake(2917, 12500);
        // five windows settle; the handler looked at the book before the funding, so it counts from the second
        assertEq(h.dustWindows(), 4, "setup: the replay did not settle in dust");
        assertEq(h.minimumMissed(), 0, "setup: a deposit under the minimum was not refused as one");
        assertGt(staking.totalRewardsPaid(), 0, "setup: the replay paid nothing");
        assertLt(staking.totalBoostedEffective(), 1_000e18, "setup: the replay left the dust");
    }

    /// The top-ups of the shrunk sequence are exits of the same wei here: both change a dust weight, and
    /// the second is the one a wallet can still do. Shrunk on the earlier 10-year curve, where floored debts made the 15th call pay 1 wei above
    /// distributed (522543379 > 522543378). On the 8-year curve the same calls no longer reach a
    /// checkpoint product that pays above, so this stays as a replay that must keep paying no more
    /// than distributed; the one wei the round-up costs is measured by
    /// test_I7_theWindowAfterACheckpointPaysTheFloorMinusTheCeiling.
    function test_I7_rewardDebt_shrunkSequencePaysNoMoreThanDistributed() public {
        _replay();
        _assertWhole("I7");
    }

    function _toTheEnd() internal {
        vm.warp(staking.emissionEnd() + 400 days);
        vm.roll(block.number + 1000);
    }

    function _claimAll() internal {
        for (uint256 i = 0; i < 4; i++) {
            vm.prank(h.actors(i));
            staking.claimRewards();
        }
    }

    /// Every remaining principal leaves whole: the wallet receives exactly its stake.
    function _withdrawAllExact() internal {
        for (uint256 i = 0; i < 4; i++) {
            address a = h.actors(i);
            (uint256 st,,,,,,,,,,,,,) = staking.getUserInfo(a);
            if (st == 0) continue;
            uint256 b0 = token.balanceOf(a);
            vm.prank(a);
            staking.withdraw(st);
            assertEq(token.balanceOf(a) - b0, st, "I7: a principal left short");
        }
    }

    function _sweep() internal {
        vm.prank(admin);
        staking.sweepUndistributedEmission();
    }

    /// Floored: the last withdraw reverted TransferFailed, its principal 2 wei short of the balance.
    function test_I7_lastExit_claimSweepWithdraw_everyPrincipalLeavesWhole() public {
        _replay();
        _toTheEnd();
        _claimAll();
        _sweep();
        _withdrawAllExact();
        _assertWhole("I7 claim-sweep-withdraw");
    }

    /// Floored: the sweep after the exits reverted TransferFailed (reserve 2 wei above the balance).
    function test_I7_lastExit_withdrawThenSweep_theSweepSucceeds() public {
        _replay();
        _toTheEnd();
        _claimAll();
        _withdrawAllExact();
        _sweep();
        _assertWhole("I7 withdraw-sweep");
    }

    /// Floored: the exits passed, but the reserve that came back after the sweep sat 2 wei above
    /// the balance.
    function test_I7_lastExit_sweepThenExit_theReserveStaysBacked() public {
        _replay();
        _toTheEnd();
        _sweep();
        _claimAll();
        _withdrawAllExact();
        _assertWhole("I7 sweep-exit");
    }

    // ── an optimising attacker: dust sybils resync every window on the best fraction ──────────

    function _tick(uint256 dt, uint256 db) internal {
        clk += dt;
        bn += db;
        vm.warp(clk);
        vm.roll(bn);
    }

    /// Each leaves all but a crumb: seed, seed + 7, ... wei. The book opens in dust.
    function _sybils(uint256 n, uint256 seed) internal {
        for (uint256 i = 0; i < n; i++) {
            address a = address(uint160(0x5000 + i));
            token.mint(a, 1e30);
            vm.prank(a);
            token.approve(address(staking), type(uint256).max);
            _leave(a, seed + i * 7);
            syb.push(a);
        }
        clk = vm.getBlockTimestamp();
        bn = vm.getBlockNumber();
        _assertOpensInDust();
    }

    /// One window per step; each sybil resyncs once, with the exit in [1, grind] whose fresh
    /// debt drops the largest fraction (picked off-chain style, on a snapshot). Then all settle.
    function _grind(uint256 windows, uint256 grind, uint256 dt, bool pureChannel) internal {
        for (uint256 k = 0; k < windows; k++) {
            _tick(dt, 11);
            for (uint256 i = 0; i < syb.length; i++) {
                uint256 best = 1;
                uint256 bestF;
                for (uint256 d = 1; d <= grind; d++) {
                    uint256 snap = vm.snapshotState();
                    vm.prank(syb[i]);
                    staking.withdraw(d);
                    uint256 f = pureChannel
                        ? mulmod(_word(syb[i], OFF_BP), staking.accPureYieldPerShare(), WAD)
                        : mulmod(_word(syb[i], OFF_BE), staking.accRewardPerShare(), WAD);
                    vm.revertToStateAndDelete(snap);
                    if (f > bestF) {
                        bestF = f;
                        best = d;
                    }
                }
                vm.prank(syb[i]);
                staking.withdraw(best);
            }
        }
        _tick(0, 11);
        for (uint256 i = 0; i < syb.length; i++) {
            vm.prank(syb[i]);
            staking.claimRewards();
        }
    }

    /// Emission channel, 2 sybils × 100 windows of 12 s: floored, paid ends 64 wei above distributed.
    function test_I7_rewardDebt_grindingSybilsCannotPayAboveDistributed() public {
        _sybils(2, 1800);
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        _grind(100, 8, 12, false);
        assertGt(staking.totalRewardsPaid(), 0, "the emission channel paid nothing, so nothing was measured");
        _assertWhole("I7 emission grind");
    }

    /// Pure-yield channel: no emission is funded, so every count is pure yield; a borrower's
    /// interest feeds dust pure weights. A loan leaves the balance, so only the counters are read.
    function test_I7_pureYieldDebt_grindingSybilsCannotPayAboveDistributed() public {
        _sybils(2, 1800);
        vm.prank(bob);
        staking.deposit(10_000_000e18, 90);
        vm.prank(bob);
        staking.borrow(4_000_000e18);
        _grind(100, 8, 1 days, true);
        assertGt(staking.totalRewardsPaid(), 0, "the pure channel paid nothing, so nothing was measured");
        assertLe(staking.totalRewardsPaid(), staking.totalRewardDistributed(), "I7 pure grind: paid above distributed");
    }

    // ── the rounding itself: the ceiling, and nothing above it ───────────────────────────────

    /// Oracle in plain checked arithmetic (not the contract's mulDiv): ceil(w·acc / WAD).
    function _assertCeil(address a, uint256 offW, uint256 offD, uint256 acc, string memory tag) internal view {
        uint256 p = _word(a, offW) * acc;
        assertEq(_word(a, offD), p / WAD + (p % WAD == 0 ? 0 : 1), tag);
    }

    /// Both checkpointed debts are the ceiling of weight·acc/WAD, for any weight and accumulator.
    function testFuzz_I7_checkpointRoundsBothDebtsUp(uint256 first, uint256 amt, uint256 dt) public {
        // Bounded so both accumulators move (with acc == 0 floor and ceiling coincide): a weight
        // of at least one token and a day of a 4M loan's interest; the change of weight may be dust.
        // The clock reaches the last second of the 8-year programme (2920 days, 90 of them gone when the
        // case starts from an exit); deposits and locks are refused from the close on.
        first = bound(first, 1e18, 1_000_000e18);
        amt = bound(amt, 1, 1_000_000e18);
        _checkpointCase(first, amt, bound(dt, 1 days, (_fromAnExit(first, amt) ? 2830 days : 2920 days) - 1));
    }

    /// The clock edges of the fuzz, pinned: the first day, the last second a 90-day top-up fits,
    /// the second after it, and the last second of the programme.
    function test_I7_checkpointRoundsBothDebtsUp_atTheClockEdges() public {
        uint256[4] memory dts = [uint256(1 days), 2830 days - 90 days, 2830 days - 90 days + 1, 2830 days - 1];
        for (uint256 i; i < 2 * dts.length; ++i) {
            uint256 snap = vm.snapshotState();
            // every edge twice: three wei out, and the smallest top-up in (an exit too once no lock fits)
            _checkpointCase(1e18 + 7, i % 2 == 0 ? 3 : MIN_AMOUNT + 3, dts[i / 2]);
            vm.revertToStateAndDelete(snap);
        }
    }

    /// A weight, or a change of weight, under the minimum deposit takes an exit: the position is built
    /// first, in the first 90 days of the programme.
    function _fromAnExit(uint256 first, uint256 amt) internal pure returns (bool) {
        return first < MIN_AMOUNT || amt < MIN_AMOUNT;
    }

    function _checkpointCase(uint256 first, uint256 amt, uint256 dt) internal {
        uint256 left = 2920 days;
        assertEq(staking.emissionEnd(), vm.getBlockTimestamp() + left, "fixture: the programme starts now");
        bool topUp = amt >= MIN_AMOUNT;
        if (_fromAnExit(first, amt)) {
            _leave(alice, first);
            left -= 90 days;
            // the 90-day lock a deposit would have carried, unless she has to leave before it ends
            if (topUp || dt >= 90 days) { vm.prank(alice); staking.lock(90); }
        } else {
            vm.prank(alice);
            staking.deposit(first, 90);
        }
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        vm.prank(bob);
        staking.deposit(10_000_000e18, 90);
        vm.prank(bob);
        staking.borrow(4_000_000e18);
        vm.warp(vm.getBlockTimestamp() + dt);
        vm.roll(vm.getBlockNumber() + 11);
        vm.prank(alice);
        // A 90-day top-up fits until 90 days before the close; in the last 90 days no lock fits, and
        // under the minimum no top-up does, so there the weight-changing checkpoint is a partial
        // withdraw (her own 90-day lock, if she took one, has ended).
        if (topUp && dt <= left - 90 days) staking.deposit(amt, 90);
        else staking.withdraw(amt < first ? amt : first - 1);
        assertGt(staking.accRewardPerShare(), 0, "no emission accrued");
        assertGt(staking.accPureYieldPerShare(), 0, "no pure yield accrued");
        _assertCeil(alice, OFF_BE, OFF_REWARD_DEBT, staking.accRewardPerShare(), "I7: rewardDebt is not the ceiling");
        _assertCeil(alice, OFF_BP, OFF_PURE_DEBT, staking.accPureYieldPerShare(), "I7: pureYieldDebt is not the ceiling");
    }

    /// No fixed bump: when weight·acc is an exact multiple of WAD (here acc == 0, the first
    /// depositor) the debt is the exact product, 0, not 1.
    function test_I7_anExactProductAddsNothing() public {
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        vm.prank(alice);
        staking.deposit(1_000e18, 90);
        assertEq(staking.accRewardPerShare(), 0, "the accumulator already moved");
        assertEq(_word(alice, OFF_REWARD_DEBT), 0, "I7: rewardDebt rounded an exact product up");
        assertEq(_word(alice, OFF_PURE_DEBT), 0, "I7: pureYieldDebt rounded an exact product up");
        assertGt(_word(alice, OFF_BE), 0, "no weight, so nothing was measured");
    }

    // ── the round-up, measured where it pays: the window after a checkpoint ──────────────────

    /// A position of `first` wei, its weight changed `dt1` later (the checkpoint: debt =
    /// ceil(w·A0/WAD)), a claim `dt2` after it. Returns what the claim paid, the weight w and the
    /// accumulator at both ends. From the minimum up the change is a top-up; under it, an exit of that
    /// many wei. Both leave a 365-day lock over the measured window and no debt, so the live weight is
    /// the tracked one, the claim pays the whole window and the pure channel is empty.
    function _windowAfterCheckpoint(uint256 first, uint256 change, uint256 dt1, uint256 dt2)
        internal
        returns (uint256 paid, uint256 w, uint256 a0, uint256 a1)
    {
        _leave(alice, first);
        assertEq(staking.totalRewardDistributed(), 0, "setup: the entry left a cushion");
        uint256 t0 = vm.getBlockTimestamp();
        uint256 n0 = vm.getBlockNumber();
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        if (change >= MIN_AMOUNT) { vm.prank(alice); staking.lock(365); }
        vm.warp(t0 + dt1);
        vm.roll(n0 + 11);
        if (change >= MIN_AMOUNT) {
            vm.prank(alice);
            staking.deposit(change, 365);
        } else {
            // a single wei has nothing to leave: its lock alone is the checkpoint
            if (first > 1) { vm.prank(alice); staking.withdraw(change < first ? change : first - 1); }
            vm.prank(alice);
            staking.lock(365);
        }
        w = _word(alice, OFF_BE);
        a0 = staking.accRewardPerShare();
        vm.warp(t0 + dt1 + dt2);
        vm.roll(n0 + 22);
        uint256 b0 = token.balanceOf(alice);
        vm.prank(alice);
        staking.claimRewards();
        paid = token.balanceOf(alice) - b0;
        a1 = staking.accRewardPerShare();
        assertEq(staking.accPureYieldPerShare(), 0, "fixture: the pure channel moved, so the claim is not one window");
    }

    /// floor(w·A1/WAD) − ceil(w·A0/WAD), clamped at 0, in plain checked arithmetic (not the
    /// contract's mulDiv).
    function _floorMinusCeil(uint256 w, uint256 a0, uint256 a1) internal pure returns (uint256) {
        uint256 hi = (w * a1) / WAD;
        uint256 lo = (w * a0) / WAD + ((w * a0) % WAD == 0 ? 0 : 1);
        return hi > lo ? hi - lo : 0;
    }

    /// The round-up has a price in wei and this measures it: on a fractional checkpoint product
    /// the window after it pays floor(w·A1) − ceil(w·A0), exactly one wei less than a floored
    /// debt (floor(w·A1) − floor(w·A0)) would have paid.
    function test_I7_theWindowAfterACheckpointPaysTheFloorMinusTheCeiling() public {
        (uint256 paid, uint256 w, uint256 a0, uint256 a1) =
            _windowAfterCheckpoint(10_000e18 + 7, 3, 10 days, 10 days);
        assertGt(a0, 0, "fixture: the accumulator did not move before the checkpoint");
        assertGt(mulmod(w, a0, WAD), 0, "fixture: the checkpoint product is exact, so the round-up is not observable");
        assertGt(paid, 0, "fixture: the window paid nothing, so nothing was measured");
        assertEq(paid, _floorMinusCeil(w, a0, a1), "I7: the window did not pay floor(w*A1) - ceil(w*A0)");
        assertEq(paid + 1, (w * a1) / WAD - (w * a0) / WAD, "I7: the round-up is not the one wei a floored debt would have paid");
    }

    /// The same window over every weight (one wei to a million tokens, before and in the change) and every
    /// window length up to 180 days on each side of the checkpoint: the claim pays
    /// floor(w·A1) − ceil(w·A0), never the floor-to-floor difference.
    function testFuzz_I7_theWindowAfterACheckpointPaysTheFloorMinusTheCeiling(
        uint256 first,
        uint256 change,
        uint256 dt1,
        uint256 dt2
    ) public {
        (uint256 paid, uint256 w, uint256 a0, uint256 a1) = _windowAfterCheckpoint(
            bound(first, 1, 1_000_000e18), bound(change, 1, 1_000_000e18), bound(dt1, 1, 180 days), bound(dt2, 1, 180 days)
        );
        assertEq(paid, _floorMinusCeil(w, a0, a1), "I7: the window did not pay floor(w*A1) - ceil(w*A0)");
    }
}
