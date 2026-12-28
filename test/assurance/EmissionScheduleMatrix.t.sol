// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================================
//  EMISSION SCHEDULE MATRIX — the 135M / 8-year schedule (a linear base plus a bonus that halves
//  every two years, biennial halving), range x vector x dimension.
//
//  Every literal below is derived independently of the contract, from the published numbers
//  (a 90M base, linear over 8 years; a 45M bonus paid 24M, 12M, 6M, 3M over four 2-year periods;
//  135M in total), never from the contract's closed form or its private series:
//    P = 2 * 365 days = 63 072 000 s (one period), T = 4 * P = 252 288 000 s (the close);
//    the base pays RB = floor(90M / T) = 356 735 159 817 351 598 wei/s throughout;
//    period q pays its bonus budget at the floored rate floor(budget_q / P), so the rate in force is
//      R0 = RB + floor(24M / P) = 737 252 663 622 526 636 wei/s,  R1 = RB + floor(12M / P) = 546 993 911 719 939 117,
//      R2 = RB + floor(6M / P)  = 451 864 535 768 645 357 wei/s,  R3 = RB + floor(3M / P) = 404 299 847 792 998 477;
//    the bonus floor leaves REM0..REM3 = 3 264 000 / 1 632 000 / 32 352 000 / 47 712 000 wei and the base
//    floor leaves REM_BASE = 90M - RB * T = 43 776 000 wei; each bonus remainder is paid in the
//    turn second that closes its period (at P, 2P, 3P), and REM3 + REM_BASE in the closing second
//    (at T), so the close is exact: E(T) = 135M = TOTAL_REWARDS.
//
//  Ranges:     dt = 0, 1 s, every year boundary k * 365 days (k = 1..8), kP - 1 / kP / kP + 1 at each
//              turn (k = 1, 2, 3), T - 1 / T / T + 1, long after the close; fuzz over dt.
//  Vectors:    funding at TOTAL - 1 / TOTAL / TOTAL + 1 and in tranches; empty windows (the first
//              year, the first period, the whole programme); a lone weight of 1 wei, MIN - 1, MIN,
//              MIN + 1; an under-funded window; the sweep at T - 1, at T, and after a full pool.
//  Dimensions: unit, fuzz (256 runs, the default), invariant (EmissionScheduleInvariantTest
//              below) and gas (emittedAt costs the same in all four periods: no loop over periods).
//
//  A lone position is normalised at its unlockTime (`pokeExpiredLock`, what any transaction's
//  lock window does), so the whole window is paid at one weight and the delivery is exact.
// =============================================================================================

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {Base} from "../BlazePhoenixStaking.t.sol";
import {Pot} from "../Pot.sol";

contract EmissionScheduleMatrixTest is Base {
    uint256 internal constant START = 1_900_000_000;                   // Base.setUp deploys here
    uint256 internal constant YEAR  = 31_536_000;                      // 365 days
    uint256 internal constant P     = 63_072_000;                      // 2 * 365 days
    uint256 internal constant T     = 252_288_000;                     // 4 * P = 2920 days
    uint256 internal constant TOTAL = 135_000_000e18;
    uint256 internal constant R0    = 737_252_663_622_526_636;         // floor(90M / T) + floor(24M / P) wei/s
    uint256 internal constant R1    = 546_993_911_719_939_117;         // floor(90M / T) + floor(12M / P)
    uint256 internal constant R2    = 451_864_535_768_645_357;         // floor(90M / T) + floor(6M / P)
    uint256 internal constant R3    = 404_299_847_792_998_477;         // floor(90M / T) + floor(3M / P)
    uint256 internal constant REM0  = 3_264_000;                       // 24M - floor(24M / P) * P
    uint256 internal constant REM1  = 1_632_000;                       // 12M - floor(12M / P) * P
    uint256 internal constant REM2  = 32_352_000;                      // 6M - floor(6M / P) * P (R0 is odd at the 2nd shift)
    uint256 internal constant REM3  = 47_712_000;                      // 3M - floor(3M / P) * P
    uint256 internal constant REM_BASE = 43_776_000;                  // 90M - floor(90M / T) * T
    uint256 internal constant MIN_W = 1_000e18;                        // MIN_EMISSION_WEIGHT
    /// TOTAL - E(90 days) = TOTAL - R0 * 90 days: what the window from a 90-day unlock to the close schedules.
    uint256 internal constant AFTER_90_DAYS = 129_267_123_287_671_232_878_464_000;
    /// Bound on what the per-share floor of the accumulator leaves accrued but unpaid.
    uint256 internal constant DUST_BOUND = 1e10;

    // ── helpers ──────────────────────────────────────────────────────────────────────────

    /// @dev What any transaction's lock window does once `who`'s commitment has elapsed.
    function _normaliseAtUnlock(address who) internal {
        (, uint256 unlock,,) = staking.lockInfoOf(who);
        vm.warp(unlock); vm.roll(block.number + 2);
        vm.prank(keeper); staking.pokeExpiredLock(who);
    }

    function _claimAtTheClose(address who) internal {
        vm.warp(START + T); vm.roll(block.number + 2);
        vm.prank(who); staking.claimRewards();
    }

    function _sweep() internal returns (uint256 swept) {
        uint256 before_ = token.balanceOf(treasury);
        vm.prank(admin); staking.sweepUndistributedEmission();
        swept = token.balanceOf(treasury) - before_;
    }

    /// @dev Gas of the callee frame alone (`vm.lastCallGas`), so the caller's code generation
    ///      around each call site cannot move the reading.
    function _calleeGasOfEmittedAt(uint256 x) internal view returns (uint256) {
        staking.emittedAt(x);
        return vm.lastCallGas().gasTotalUsed;
    }

    /// @dev The rate in force in period q (base + floored bonus), from the literals above.
    function _rate(uint256 q) internal pure returns (uint256) {
        return q == 0 ? R0 : q == 1 ? R1 : q == 2 ? R2 : R3;
    }

    /// @dev The bonus floor remainder of period q, paid in the second that closes it.
    function _rem(uint256 q) internal pure returns (uint256) {
        return q == 0 ? REM0 : q == 1 ? REM1 : q == 2 ? REM2 : REM3;
    }

    /// @dev Test-side oracle of the scheduled emission over (a, b], START <= a <= b: a walk over the
    ///      four periods at their rates, plus each remainder whose closing second lies in the window
    ///      (REM_BASE rides with REM3 at the close). Not the contract's closed form.
    function _scheduled(uint256 a, uint256 b) internal pure returns (uint256 s) {
        if (b > START + T) b = START + T;
        for (uint256 q; q < 4; ++q) {
            uint256 lo = START + q * P;
            uint256 hi = lo + P;
            uint256 x = a > lo ? a : lo;
            uint256 y = b < hi ? b : hi;
            if (y > x) s += _rate(q) * (y - x);
            if (a < hi && hi <= b) s += _rem(q);
        }
        if (a < START + T && START + T <= b) s += REM_BASE;
    }

    // ── ranges: the curve, unit ──────────────────────────────────────────────────────────

    function test_EmittedAtIsZeroAtTheStartAndAtEveryEarlierTime() public view {
        assertEq(staking.emissionStart(), START, "fixture: the programme starts at the deployment");
        assertEq(staking.emittedAt(START), 0, "dt = 0");
        assertEq(staking.emittedAt(START - 1), 0, "one second before the start");
        assertEq(staking.emittedAt(0), 0, "timestamp zero");
    }

    function test_EmittedAtOneSecondInIsExactlyTheInitialRate() public view {
        assertEq(staking.emittedAt(START + 1), 737_252_663_622_526_636,
                 "one second at the period-0 rate: floor(90M / 2920 days) + floor(24M / 730 days)");
    }

    function test_EmittedAtEachYearReleasesItsExactScheduledDelta() public view {
        uint256[8] memory d = [
            uint256(23_249_999_999_999_999_992_896_000),   // year 1: R0 * 365 days
            23_249_999_999_999_999_996_160_000,            // year 2: R0 * 365 days + REM0 (the first turn second)
            17_249_999_999_999_999_993_712_000,            // year 3: R1 * 365 days
            17_249_999_999_999_999_995_344_000,            // year 4: R1 * 365 days + REM1 (the second turn)
            14_249_999_999_999_999_978_352_000,            // year 5: R2 * 365 days
            14_250_000_000_000_000_010_704_000,            // year 6: R2 * 365 days + REM2 (the third turn)
            12_749_999_999_999_999_970_672_000,            // year 7: R3 * 365 days
            12_750_000_000_000_000_062_160_000             // year 8: R3 * 365 days + REM3 + REM_BASE (the closing second)
        ];
        uint256 sum;
        for (uint256 k = 1; k <= 8; ++k) {
            uint256 delta = staking.emittedAt(START + k * YEAR) - staking.emittedAt(START + (k - 1) * YEAR);
            assertEq(delta, d[k - 1], string.concat("year ", vm.toString(k)));
            sum += d[k - 1];
        }
        assertEq(sum, TOTAL, "oracle self-check: the eight years partition the budget");
        assertEq(staking.emittedAt(START + 2 * YEAR), 46_499_999_999_999_999_989_056_000,
                 "two years: the first period's 46.5M less the 10 944 000 wei the base floor holds back to the close");
    }

    /// Each of the three turns (2, 4 and 6 years): the second before is on the old period's line,
    /// the turn second pays the old rate plus that period's bonus remainder, the next second the new rate.
    function test_EmittedAtEachBiennialTurnJumpsByTheRatePlusTheFloorRemainder() public view {
        uint256[3] memory before_ = [
            uint256(46_499_999_262_747_336_363_265_364), 80_999_999_453_006_088_256_540_883, 109_499_999_548_135_464_166_170_643
        ];
        uint256[3] memory at_ = [
            uint256(46_499_999_999_999_999_989_056_000), 80_999_999_999_999_999_978_112_000, 109_499_999_999_999_999_967_168_000
        ];
        uint256[3] memory after_ = [
            uint256(46_500_000_546_993_911_708_995_117), 81_000_000_451_864_535_746_757_357, 109_500_000_404_299_847_760_166_477
        ];
        for (uint256 k = 1; k <= 3; ++k) {
            string memory turn = string.concat("turn ", vm.toString(k), " (", vm.toString(2 * k), " years)");
            uint256 b = staking.emittedAt(START + k * P - 1);
            uint256 a = staking.emittedAt(START + k * P);
            uint256 n = staking.emittedAt(START + k * P + 1);
            assertEq(b, before_[k - 1], string.concat(turn, ": kP - 1, still on the old period's line"));
            assertEq(a, at_[k - 1],     string.concat(turn, ": kP, the anchor"));
            assertEq(n, after_[k - 1],  string.concat(turn, ": kP + 1, one second at the new rate"));
            assertEq(a - b, _rate(k - 1) + _rem(k - 1), string.concat(turn, ": the turn second pays the old rate plus the bonus remainder"));
            assertEq(n - a, _rate(k), string.concat(turn, ": the next second pays the new rate"));
        }
        assertEq(at_[0] - before_[0], 737_252_663_625_790_636, "turn 1 second: R0 + 3 264 000 wei");
        assertEq(at_[1] - before_[1], 546_993_911_721_571_117, "turn 2 second: R1 + 1 632 000 wei");
        assertEq(at_[2] - before_[2], 451_864_535_800_997_357, "turn 3 second: R2 + 32 352 000 wei");
    }

    function test_EmittedAtTheEightYearCloseReadsExactlyTotalRewards() public view {
        assertEq(staking.emissionEnd() - staking.emissionStart(), T, "fixture: the programme lasts eight 365-day years");
        uint256 before_ = staking.emittedAt(START + T - 1);
        assertEq(before_, 134_999_999_595_700_152_115_513_523, "T - 1: still on the period-3 line");
        assertEq(staking.emittedAt(START + T), TOTAL, "T: exactly TOTAL_REWARDS");
        assertEq(staking.emittedAt(START + T + 1), TOTAL, "T + 1: flat");
        assertEq(TOTAL - before_, 404_299_847_884_486_477,
                 "the closing second pays R3 plus the 47 712 000 + 43 776 000 wei the two floors left");
        assertEq(TOTAL - before_, R3 + REM3 + REM_BASE, "oracle self-check");
    }

    function test_EmittedAtStaysAtTotalRewardsForeverAfterTheClose() public view {
        assertEq(staking.emittedAt(START + T + 100 * YEAR), TOTAL, "a century after the close");
        assertEq(staking.emittedAt(type(uint256).max), TOTAL, "the end of time");
    }

    function test_CurrentRewardPerSecHalvesTheBonusEveryTwoYearsAndStopsAtEight() public {
        assertEq(staking.currentRewardPerSec(), R0, "dt = 0");
        for (uint256 k = 1; k <= 3; ++k) {
            string memory turn = string.concat("turn ", vm.toString(k));
            vm.warp(START + k * P - 1); assertEq(staking.currentRewardPerSec(), _rate(k - 1), string.concat(turn, ": kP - 1"));
            vm.warp(START + k * P);     assertEq(staking.currentRewardPerSec(), _rate(k), string.concat(turn, ": kP, the bonus halved"));
            vm.warp(START + k * P + 1); assertEq(staking.currentRewardPerSec(), _rate(k), string.concat(turn, ": kP + 1"));
        }
        vm.warp(START + T - 1); assertEq(staking.currentRewardPerSec(), R3, "T - 1");
        vm.warp(START + T);     assertEq(staking.currentRewardPerSec(), 0,  "T: closed");
        vm.warp(START + T + 1); assertEq(staking.currentRewardPerSec(), 0,  "T + 1");
    }

    // ── ranges: the curve, fuzz ──────────────────────────────────────────────────────────

    function testFuzz_EmittedAtNeverDecreasesAndNeverExceedsTotalRewards(uint256 x, uint256 step) public view {
        uint256 a = bound(x, START - 1 days, START + T + 1 days);
        uint256 b = a + bound(step, 0, T);
        uint256 ea = staking.emittedAt(a);
        uint256 eb = staking.emittedAt(b);
        assertLe(ea, eb, "monotone non-decreasing");
        assertLe(eb, TOTAL, "never above TOTAL_REWARDS");
    }

    function testFuzz_EmittedAtGrowsLinearlyAtThePeriodRateInsideEachPeriod(uint256 q, uint256 o1, uint256 o2) public view {
        q  = bound(q, 0, 3);
        o1 = bound(o1, 0, P - 1);
        o2 = bound(o2, 0, P - 1);
        if (o1 > o2) (o1, o2) = (o2, o1);
        uint256 base = START + q * P;
        assertEq(staking.emittedAt(base + o2) - staking.emittedAt(base + o1), _rate(q) * (o2 - o1));
    }

    /// A window that crosses at least one turn: it pays each period's rate over its share of the
    /// window plus the bonus remainder of every period it closes.
    function testFuzz_AWindowAcrossTheTurnsPaysEachRateAndTheFloorRemainders(uint256 q, uint256 a, uint256 b) public view {
        q = bound(q, 0, 2);
        a = bound(a, START + q * P, START + (q + 1) * P - 1);
        b = bound(b, START + (q + 1) * P, START + T - 1);
        assertEq(staking.emittedAt(b) - staking.emittedAt(a), _scheduled(a, b));
    }

    function testFuzz_TheLastWindowClosesAtExactlyTotalRewards(uint256 a, uint256 b) public view {
        a = bound(a, START + 3 * P, START + T - 1);
        b = bound(b, START + T, type(uint256).max);
        assertEq(staking.emittedAt(b) - staking.emittedAt(a), R3 * (START + T - a) + REM3 + REM_BASE);
    }

    /// Two producers of "the rate in force": `currentRewardPerSec` and the one-second step of `emittedAt`.
    function testFuzz_TheRateInForceIsTheOneSecondStepOfTheCurve(uint256 dt) public {
        dt = bound(dt, 0, T - 1);
        vm.warp(START + dt);
        uint256 rate = staking.currentRewardPerSec();
        assertEq(rate, _rate(dt / P), "the rate in force is the period's floored rate");
        uint256 step = staking.emittedAt(START + dt + 1) - staking.emittedAt(START + dt);
        uint256 rem;
        if (dt + 1 == T) rem = REM3 + REM_BASE;
        else if ((dt + 1) % P == 0) rem = _rem((dt + 1) / P - 1);
        assertEq(step, rate + rem, "one second of the curve pays the rate (and the remainders in the turn and closing seconds)");
    }

    /// The accumulator delivers the curve's delta: with one weight in the pool and a funded reserve,
    /// `totalRewardDistributed` moves by exactly the scheduled emission of the window.
    function testFuzz_AFullPoolReceivesExactlyTheCurveDeltaOfAnyWindow(uint256 a, uint256 b) public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.prank(alice); staking.deposit(1_000_000e18, 2555);      // unlock at 7 years: one weight throughout
        uint256 last = START + 2555 days - 1;
        a = bound(a, START + 1, last);
        b = bound(b, a, last);
        vm.warp(a); vm.roll(block.number + 2);
        vm.prank(alice); staking.claimRewards();
        uint256 d0 = staking.totalRewardDistributed();
        vm.warp(b); vm.roll(block.number + 2);
        vm.prank(alice); staking.claimRewards();
        assertEq(staking.totalRewardDistributed() - d0, _scheduled(a, b));
    }

    // ── vectors: funding against the cap ─────────────────────────────────────────────────

    function test_FundEmissionAcceptsTotalMinusOneThenTheLastWei_OneWeiMoreIsRefused() public {
        vm.startPrank(admin);
        staking.fundEmission(TOTAL - 1);
        staking.fundEmission(1);
        assertEq(staking.totalEmissionFunded(), TOTAL, "the cap is reachable to the wei");
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.fundEmission(1);
        vm.stopPrank();
        assertEq(staking.rewardReserve(), TOTAL, "the refused wei never landed");
    }

    function test_FundEmissionAcceptsExactlyTotalRewardsInOneCall() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        assertEq(staking.totalEmissionFunded(), TOTAL);
        assertEq(staking.rewardReserve(), TOTAL);
        assertEq(Pot.held(staking), TOTAL, "the tokens arrived");
    }

    function test_FundEmissionRefusesTotalRewardsPlusOneWei() public {
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.fundEmission(TOTAL + 1);
        assertEq(staking.totalEmissionFunded(), 0);
    }

    function test_SplitFundingReachesTotalRewards_OneWeiMoreIsRefused() public {
        vm.startPrank(admin);
        staking.fundEmission(18_000_000e18);
        staking.fundEmission(72_000_000e18);
        staking.fundEmission(45_000_000e18);
        assertEq(staking.totalEmissionFunded(), TOTAL, "three tranches add up to the cap");
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.fundEmission(1);
        vm.stopPrank();
        assertEq(staking.rewardReserve(), TOTAL);
    }

    function test_FundEmissionRefusesZero() public {
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__ZeroAmount.selector);
        staking.fundEmission(0);
    }

    function testFuzz_AnyTwoTranchesThatReachTotalRewardsAreAccepted_OneWeiMoreIsRefused(uint256 first) public {
        first = bound(first, 1, TOTAL - 1);
        vm.startPrank(admin);
        staking.fundEmission(first);
        staking.fundEmission(TOTAL - first);
        assertEq(staking.totalEmissionFunded(), TOTAL);
        assertEq(staking.rewardReserve(), TOTAL);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.fundEmission(1);
        vm.stopPrank();
    }

    // ── vectors: empty, throttled and under-funded windows ───────────────────────────────

    function test_AnEmptyFirstYearStaysInTheReserve_TheRestIsDeliveredExactly() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.warp(START + YEAR); vm.roll(block.number + 2);           // a year with nobody staked
        vm.prank(alice); staking.deposit(1_000_000e18, 730);
        _normaliseAtUnlock(alice);
        _claimAtTheClose(alice);
        assertEq(staking.totalRewardDistributed(), 111_750_000_000_000_000_007_104_000, "TOTAL - E(1 year)");
        assertEq(staking.rewardReserve(), 23_249_999_999_999_999_992_896_000, "E(1 year) = R0 * 365 days stays in the reserve");
        assertEq(_sweep(), 23_249_999_999_999_999_992_896_000, "and the sweep sends exactly that to the treasury");
    }

    function test_AnEmptyFirstPeriodLeavesExactlyItsScheduleForTheSweep() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.warp(START + P); vm.roll(block.number + 2);              // the first two years with nobody staked
        vm.prank(alice); staking.deposit(1_000_000e18, 730);
        _normaliseAtUnlock(alice);
        _claimAtTheClose(alice);
        assertEq(staking.totalRewardDistributed(), 88_500_000_000_000_000_010_944_000,
                 "periods 1-3, exactly: 88.5M plus the 10 944 000 wei of base floor paid at the close");
        assertEq(staking.rewardReserve(), 46_499_999_999_999_999_989_056_000, "the first period, exactly: E(2 years)");
        assertEq(_sweep(), 46_499_999_999_999_999_989_056_000, "the sweep sends the whole empty period to the treasury");
        assertEq(staking.rewardReserve(), 0);
    }

    function test_AnEmptyProgrammeSweepsTheWholeTotalRewardsToTheTreasury() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.warp(START + T + 10 * YEAR); vm.roll(block.number + 2);  // long after the close
        assertEq(_sweep(), TOTAL, "nothing was delivered, so everything goes to the treasury");
        assertEq(staking.totalRewardDistributed(), 0);
        assertEq(staking.rewardReserve(), 0);
    }

    /// @dev A lone position of `amount`, normalised to 1.00x at its 90-day unlock, then left alone to
    ///      the close. Under 1,000 BZPX it is what an exit at the unlock leaves: no deposit is smaller. Returns what the window [unlock, T] delivered at weight `amount`.
    function _deliveredAfterUnlock(uint256 amount) internal returns (uint256) {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.prank(alice); staking.deposit(amount < 1_000e18 ? 1_000e18 : amount, 90);
        (, uint256 unlock,,) = staking.lockInfoOf(alice);
        assertEq(unlock, START + 90 days, "fixture: the window opens 90 days in");
        _normaliseAtUnlock(alice);
        if (amount < 1_000e18) {
            vm.roll(vm.getBlockNumber() + 11);
            vm.prank(alice); staking.withdraw(1_000e18 - amount);
        }
        assertEq(staking.totalBoostedEffective(), amount, "setup: the weight is the stake at 1.00x");
        uint256 d0 = staking.totalRewardDistributed();
        _claimAtTheClose(alice);
        return staking.totalRewardDistributed() - d0;
    }

    function test_OneWeiOfWeightIsPaidTheScheduleScaledByOneOverMinWeight() public {
        assertEq(_deliveredAfterUnlock(1), 129_267, "floor(X * 1 / 1e21)");
    }

    function test_OneWeiBelowMinWeightIsStillThrottled() public {
        assertEq(_deliveredAfterUnlock(MIN_W - 1), 129_267_123_287_671_232_878_334_732, "floor(X * (1e21 - 1) / 1e21)");
    }

    function test_ExactlyMinWeightIsPaidTheFullSchedule() public {
        assertEq(_deliveredAfterUnlock(MIN_W), AFTER_90_DAYS, "no throttle at the mark");
    }

    function test_OneWeiAboveMinWeightIsPaidTheFullSchedule() public {
        assertEq(_deliveredAfterUnlock(MIN_W + 1), AFTER_90_DAYS, "no throttle above the mark");
    }

    function test_AnUnderfundedWindowPaysWhatTheReserveHeld_LaterFundingIsNeverRetroactive() public {
        vm.prank(admin); staking.fundEmission(10_000_000e18);
        vm.prank(alice); staking.deposit(1_000_000e18, 2555);
        vm.warp(START + 2 * YEAR); vm.roll(block.number + 2);       // ~46.5M scheduled against a 10M reserve
        vm.prank(admin); staking.fundEmission(125_000_000e18);      // settles the dry window first
        assertEq(staking.totalRewardDistributed(), 10_000_000e18, "the dry window paid what the reserve held");
        assertEq(staking.rewardReserve(), 125_000_000e18, "the new tranche is untouched by the past");
        _normaliseAtUnlock(alice);
        _claimAtTheClose(alice);
        assertEq(staking.totalRewardDistributed(), 98_500_000_000_000_000_010_944_000, "10M + (TOTAL - E(2 years))");
        assertEq(staking.rewardReserve(), 36_499_999_999_999_999_989_056_000, "125M - (TOTAL - E(2 years))");
        assertEq(_sweep(), 36_499_999_999_999_999_989_056_000, "what the dry window could not pay goes to the treasury");
    }

    // ── vectors: the sweep ───────────────────────────────────────────────────────────────

    function test_SweepIsRefusedOneSecondBeforeTheClose() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.warp(START + T - 1); vm.roll(block.number + 2);
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__EmissionNotEnded.selector);
        staking.sweepUndistributedEmission();
    }

    function test_SweepIsAllowedAtTheCloseSecond() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.warp(START + T); vm.roll(block.number + 2);
        assertEq(_sweep(), TOTAL, "at T the programme is over and the whole empty budget is swept");
    }

    function test_AFullPoolFromStartToCloseLeavesNoResidue_TheSweepRefusesZeroAmount() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.prank(alice); staking.deposit(1_000_000e18, 730);
        _normaliseAtUnlock(alice);
        _claimAtTheClose(alice);
        assertEq(staking.totalRewardDistributed(), TOTAL, "a full pool takes the whole schedule");
        assertEq(staking.rewardReserve(), 0, "the schedule closes at exactly TOTAL_REWARDS: no residue at all");
        uint256 dust = staking.totalRewardDistributed() - staking.totalRewardsPaid();
        emit log_named_uint("accrued-but-unpaid accumulator dust (wei)", dust);
        assertLe(dust, DUST_BOUND, "the per-share floor leaves only dust owed");
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__ZeroAmount.selector);
        staking.sweepUndistributedEmission();
    }

    // ── dimension: gas ───────────────────────────────────────────────────────────────────

    function test_EmittedAtCostsTheSameGasAnywhereInAnyPeriod() public {
        staking.emittedAt(START + 1);                                // warm the account and its slots
        uint256 g = _calleeGasOfEmittedAt(START + 12_345);
        emit log_named_uint("emittedAt callee gas, early in period 0", g);
        assertEq(_calleeGasOfEmittedAt(START + P - 1), g, "late in period 0");
        for (uint256 q = 1; q < 4; ++q) {
            uint256 early = _calleeGasOfEmittedAt(START + q * P + 12_345);
            uint256 late  = _calleeGasOfEmittedAt(START + (q + 1) * P - 1);
            emit log_named_uint(string.concat("emittedAt callee gas, early in period ", vm.toString(q)), early);
            emit log_named_uint(string.concat("emittedAt callee gas, late in period ", vm.toString(q)), late);
            assertEq(early, g, string.concat("early in period ", vm.toString(q), ": O(1), no loop over periods"));
            assertEq(late,  g, string.concat("late in period ", vm.toString(q), ": O(1), no loop over periods"));
        }
    }
}

// =============================================================================================
//  INVARIANT — warps, deposits (minimum to whale), collective exits to dust, claims, lock pokes and partial fundings, no debt.
//  With no debt no pure yield exists, so `totalRewardDistributed` carries emission only (with
//  borrowers it also carries pure yield) and the emission book reads:
//    totalRewardDistributed <= emittedAt(min(now, emissionEnd)) <= TOTAL_REWARDS
//    rewardReserve + totalRewardDistributed == totalEmissionFunded
// =============================================================================================

contract EmissionScheduleHandler is Test {
    BlazePhoenixStaking internal immutable staking;
    address internal immutable admin;
    address internal immutable keeper;
    address[3] internal actors;
    uint256 public accepted;                                         // deposits that landed
    uint256 public dustWindows;                                      // windows settled at 0 < weight < MIN_EMISSION_WEIGHT
    uint256 public misdamped;                                        // of those, not paid schedule * weight / MIN_EMISSION_WEIGHT
    uint256 public wrongRefusals;                                    // a deposit under the minimum: accepted, or another error
    uint256 internal constant TOTAL = 135_000_000e18;

    constructor(BlazePhoenixStaking staking_, address admin_, address keeper_, address a, address b, address c) {
        staking = staking_; admin = admin_; keeper = keeper_;
        actors[0] = a; actors[1] = b; actors[2] = c;
    }

    function warp(uint256 dt) external {
        dt = bound(dt, 1, 120 days);
        vm.warp(block.timestamp + dt);
        vm.roll(block.number + 1);
    }

    /// @dev Books a window settled in dust. Counters, because the campaign swallows a failed assert in here.
    modifier settles() {
        uint256 w = staking.totalBoostedEffective();
        uint256 last = staking.lastRewardTime();
        uint256 reserve = staking.rewardReserve();
        uint256 paid = staking.totalRewardDistributed();
        _;
        if (w != 0 && w < 1_000e18 && reserve != 0 && staking.lastRewardTime() > last) {
            uint256 due = (staking.emittedAt(block.timestamp) - staking.emittedAt(last)) * w / 1_000e18;
            ++dustWindows;
            if (staking.totalRewardDistributed() - paid != (due < reserve ? due : reserve)) ++misdamped;
        }
    }

    function deposit(uint256 who, uint256 amount, uint256 lockDays) external settles {
        address a = actors[who % 3];
        uint256 avail = staking.maxLockDaysAvailable();
        if (avail < 90) return;                                      // the programme has closed for new locks
        // one lock in sixteen may be long, the others are short, so that the whole pool can leave inside the programme
        lockDays = lockDays % 16 != 0 ? 90 + (lockDays >> 4) % (avail < 120 ? avail - 89 : 31) : bound(lockDays, 90, avail);
        vm.prank(a);
        try staking.deposit(amount % 1_000e18, lockDays) { ++wrongRefusals; }
        catch (bytes memory why) { if (bytes4(why) != BlazePhoenixStaking.Staking__BelowMinimum.selector) ++wrongRefusals; }
        amount = bound(amount, 1_000e18, 1_000_000e18);              // from the minimum to whale
        (uint256 staked,,,,,,,,,,,,,) = staking.getUserInfo(a);
        if (staked + amount > 15_000_000e18) return;                 // MAX_STAKE_PER_WALLET
        vm.prank(a); staking.deposit(amount, lockDays);
        ++accepted;
    }

    function claim(uint256 who) external settles {
        vm.prank(actors[who % 3]); staking.claimRewards();
    }

    function poke(uint256 who) external settles {
        address a = actors[who % 3];
        (uint256 lockDays, uint256 unlock,,) = staking.lockInfoOf(a);
        if (lockDays == 0 || block.timestamp < unlock) return;
        vm.prank(keeper); staking.pokeExpiredLock(a);
    }

    /// @dev Everybody leaves at the last unlock, one wallet all but `left`. No deposit is under
    ///      MIN_EMISSION_WEIGHT and the throttle reads the total weight, so only this takes the pool to dust.
    function leaveDust(uint256 who, uint256 left) external {
        if (staking.totalBoostedEffective() < 1_000e18) return;      // empty, or dust already
        uint256 last = block.timestamp;
        for (uint256 i; i < 3; ++i) {
            (uint256 lockDays, uint256 unlock,,) = staking.lockInfoOf(actors[i]);
            if (lockDays != 0 && unlock > last) last = unlock;
        }
        if (last > block.timestamp + 120 days) return;               // a long lock: the programme is not spent waiting
        vm.warp(last);
        vm.roll(block.number + 11);
        left = 1 + left % (1_000e18 - 1);
        for (uint256 i; i < 3; ++i) {
            address a = actors[(who % 3 + i) % 3];
            (uint256 staked,,,,,,,,,,,,,) = staking.getUserInfo(a);
            if (staked <= left) continue;
            vm.prank(a); staking.withdraw(staked - left);
            left = 0;                                                // the others leave nothing
        }
    }

    function fund(uint256 amount) external settles {
        uint256 room = TOTAL - staking.totalEmissionFunded();
        if (room == 0) return;
        amount = bound(amount, 1, room < 20_000_000e18 ? room : 20_000_000e18);   // partial tranches
        vm.prank(admin); staking.fundEmission(amount);
    }
}

contract EmissionScheduleInvariantTest is Base {
    EmissionScheduleHandler internal handler;
    uint256 internal constant TOTAL = 135_000_000e18;

    function setUp() public override {
        super.setUp();
        vm.prank(admin); staking.fundEmission(10_000_000e18);        // a partial first tranche
        handler = new EmissionScheduleHandler(staking, admin, keeper, alice, bob, carol);
        targetContract(address(handler));
    }

    function invariant_DistributedNeverExceedsTheScheduleWhichNeverExceedsTotalRewards() public view {
        assertEq(staking.totalDebt(), 0, "regime: no debt, so the distributed side carries emission only");
        uint256 end = staking.emissionEnd();
        uint256 scheduled = staking.emittedAt(block.timestamp < end ? block.timestamp : end);
        assertLe(staking.totalRewardDistributed(), scheduled, "distributed <= scheduled");
        assertLe(scheduled, TOTAL, "scheduled <= TOTAL_REWARDS");
        assertEq(handler.misdamped(), 0, "a dust window was not paid schedule * weight / MIN_EMISSION_WEIGHT");
        assertEq(handler.wrongRefusals(), 0, "a deposit under the minimum was not refused as such");
    }

    function afterInvariant() public view {
        assertGt(handler.accepted(), 0, "vacuous run: no deposit landed");
    }

    /// The campaign's own actions, drawn from fixed seeds: they reach the dust windows the invariants
    /// price. Every one follows an exit: the pool opens empty and no deposit is dust.
    function test_TheHandlerSettlesDustWindowsLeftByExits() public {
        uint256 deposits;
        uint256 windows;
        for (uint256 seed; seed < 8; ++seed) {
            setUp();                                                 // a fresh programme
            for (uint256 i; i < 250; ++i) {
                uint256 r = uint256(keccak256(abi.encode(seed, i)));
                uint256 x = uint256(keccak256(abi.encode(r)));
                uint256 act = r % 6;
                if (act == 0) handler.warp(x);
                else if (act == 1) handler.deposit(r >> 8, x, r >> 16);
                else if (act == 2) handler.claim(r >> 8);
                else if (act == 3) handler.poke(r >> 8);
                else if (act == 4) handler.leaveDust(r >> 8, x);
                else handler.fund(x);
            }
            deposits += handler.accepted();
            windows += handler.dustWindows();
            assertEq(handler.misdamped(), 0, "a dust window was not paid schedule * weight / MIN_EMISSION_WEIGHT");
            assertEq(handler.wrongRefusals(), 0, "a deposit under the minimum was not refused as such");
        }
        emit log_named_uint("deposits accepted", deposits);
        emit log_named_uint("dust windows settled", windows);
        assertGt(windows, 0, "vacuous: no window was settled in dust");
    }

    function invariant_ReservePlusDistributedIsAlwaysWhatWasFunded() public view {
        assertEq(staking.rewardReserve() + staking.totalRewardDistributed(), staking.totalEmissionFunded(),
                 "every funded wei is either in the reserve or distributed");
    }
}
