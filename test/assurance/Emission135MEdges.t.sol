// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================================
//  The 135M emission at its edges, one named test per edge, a sweep over all of them that lists
//  every miss, and a seeded blind walk.
//
//  ORACLE: the schedule as stated, from LITERALS (a 90M base, flat over 8 years, plus 24M, 12M,
//  6M, 3M of bonus over four 2-year periods), never from the contract's constants. `emittedAt`
//  is the thing measured.
//
//  Seeded walk: `E135_SEED` (env) picks the seed; without it the walk runs a fixed seed. CI may
//  run it with any seed and with more steps (`E135_STEPS`); the seed is printed on every run.
// =============================================================================================

import {console2} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {Base} from "../BlazePhoenixStaking.t.sol";

contract Emission135MEdgesTest is Base {
    uint256 internal constant START = 1_900_000_000;                   // Base.setUp deploys here
    uint256 internal constant P     = 63_072_000;                      // 2 * 365 days
    uint256 internal constant T     = 252_288_000;                     // 4 * P
    uint256 internal constant TOTAL = 135_000_000e18;
    uint256 internal constant BASE_ = 90_000_000e18;
    uint256 internal constant MIN_W = 1_000e18;

    function _bonus(uint256 p) internal pure returns (uint256) {
        return [uint256(24_000_000e18), 12_000_000e18, 6_000_000e18, 3_000_000e18][p];
    }

    /// Literal oracle: base at floor(90M / T) a second, each completed period's full bonus, and the
    /// current period at floor(bonus_p / P) a second; the whole 135M from the close on.
    function _oracle(uint256 x) internal pure returns (uint256 e) {
        if (x <= START) return 0;
        uint256 dt = x - START;
        if (dt >= T) return TOTAL;
        uint256 p = dt / P;
        e = (BASE_ / T) * dt + (_bonus(p) / P) * (dt - p * P);
        for (uint256 q; q < p; ++q) e += _bonus(q);
    }

    function _checkAt(uint256 x) internal view {
        assertEq(staking.emittedAt(x), _oracle(x), "emittedAt departs from the literal oracle");
    }

    // ── time edges ───────────────────────────────────────────────────────────────────────────
    function test_E135_AtTheStart_NothingIsEmitted() public view {
        assertEq(staking.emittedAt(START), 0, "t = 0");
        assertEq(staking.emittedAt(START - 1), 0, "before the start");
    }
    function test_E135_FirstSecond_IsTheOpeningRate() public view {
        assertEq(staking.emittedAt(START + 1), 737_252_663_622_526_636, "one second in");
    }
    function test_E135_FirstTurn_OneSecondBefore_At_After() public view {
        _checkAt(START + P - 1); _checkAt(START + P); _checkAt(START + P + 1);
    }
    function test_E135_SecondTurn_OneSecondBefore_At_After() public view {
        _checkAt(START + 2 * P - 1); _checkAt(START + 2 * P); _checkAt(START + 2 * P + 1);
    }
    function test_E135_ThirdTurn_OneSecondBefore_At_After() public view {
        _checkAt(START + 3 * P - 1); _checkAt(START + 3 * P); _checkAt(START + 3 * P + 1);
    }
    function test_E135_OneSecondBeforeTheClose_IsUnderTheBudget() public view {
        _checkAt(START + T - 1);
        assertLt(staking.emittedAt(START + T - 1), TOTAL, "the budget is reached before the close");
    }
    function test_E135_AtTheClose_IsExactlyOneHundredThirtyFiveMillion() public view {
        assertEq(staking.emittedAt(START + T), TOTAL, "t = 8 years");
    }
    function test_E135_FarAfterTheClose_StaysAtOneHundredThirtyFiveMillion() public view {
        assertEq(staking.emittedAt(START + T + 1), TOTAL, "one second after the close");
        assertEq(staking.emittedAt(START + 100 * T), TOTAL, "800 years later");
        assertEq(staking.emittedAt(type(uint256).max), TOTAL, "the far future");
    }

    // ── funding edges ────────────────────────────────────────────────────────────────────────
    function test_E135_FundingOneWeiBelowTheCap_IsAccepted() public {
        vm.prank(admin); staking.fundEmission(TOTAL - 1);
        assertEq(staking.totalEmissionFunded(), TOTAL - 1, "one wei below the cap");
    }
    function test_E135_FundingOneWeiAboveTheCap_IsRefused() public {
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.fundEmission(TOTAL + 1);
        assertEq(staking.totalEmissionFunded(), 0, "a refused funding moved the book");
    }
    function test_E135_FundingInTranches_ReachesTheCap_ThenOneWeiIsRefused() public {
        vm.startPrank(admin);
        staking.fundEmission(1);
        staking.fundEmission(89_999_999e18);
        staking.fundEmission(TOTAL - 1 - 89_999_999e18);
        assertEq(staking.totalEmissionFunded(), TOTAL, "three tranches reach the cap");
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.fundEmission(1);
        vm.stopPrank();
    }

    // ── position edges ───────────────────────────────────────────────────────────────────────
    function test_E135_DepositThenWithdrawInTheSameBlock_IsRefused_AndReleasesNothing() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.warp(START + 10 days);
        vm.prank(alice); staking.deposit(10_000e18, 90);
        uint256 dist = staking.totalRewardDistributed();
        vm.prank(alice);
        vm.expectRevert(BlazePhoenixStaking.Staking__FlashLoanProtection.selector);
        staking.withdraw(10_000e18);
        vm.prank(alice); staking.claimRewards();
        assertEq(staking.totalRewardDistributed(), dist, "a zero-length window released emission");
    }
    function test_E135_TheMaximumLock_IsAcceptedAtTheStart_AndOneDayMoreIsRefused() public {
        vm.prank(alice); staking.deposit(10_000e18, 2555);
        vm.prank(bob);
        vm.expectRevert(BlazePhoenixStaking.Staking__LockTooLong.selector);
        staking.deposit(10_000e18, 2556);
    }
    function test_E135_OneWeiOfWeight_IsPaidTheScheduleTimesOneOverMinWeight() public {
        // one wei is what an exit leaves: the reserve is empty until day 90, the window is days 90 to 120
        vm.prank(alice); staking.deposit(MIN_W, 90);
        uint256 t0 = START + 90 days;
        vm.warp(t0); vm.roll(vm.getBlockNumber() + 11);
        vm.startPrank(alice); staking.withdraw(MIN_W - 1); staking.lock(2555); vm.stopPrank();
        vm.prank(admin); staking.fundEmission(TOTAL);
        uint256 w = staking.totalBoostedEffective();
        assertEq(w, 2, "setup: one wei at 2.75x, floored");
        vm.warp(t0 + 30 days);
        vm.prank(alice); staking.claimRewards();
        assertEq(staking.totalRewardDistributed(), (_oracle(t0 + 30 days) - _oracle(t0)) * w / MIN_W, "the damping");
    }
    function test_E135_ExactlyMinEmissionWeight_IsPaidTheWholeWindow() public {
        vm.prank(admin); staking.fundEmission(TOTAL);
        vm.prank(alice); staking.deposit(MIN_W, 90);
        uint256 w = staking.totalBoostedEffective();
        assertGe(w, MIN_W, "fixture: at or above the mark");
        vm.warp(START + 30 days);
        vm.prank(alice); staking.claimRewards();
        assertEq(staking.totalRewardDistributed(), _oracle(START + 30 days), "no damping at the mark");
    }

    // ── the sweep: every edge above against the oracle, every miss listed ────────────────────
    function test_E135_Sweep_AllCurveEdges_ListsEveryMiss() public view {
        uint256[20] memory xs = [
            START, START + 1, START + 365 days, START + P - 1, START + P, START + P + 1,
            START + P + 365 days, START + 2 * P - 1, START + 2 * P, START + 2 * P + 1,
            START + 2 * P + 365 days, START + 3 * P - 1, START + 3 * P, START + 3 * P + 1,
            START + 3 * P + 365 days, START + T - 1, START + T, START + T + 1, START + 10 * T,
            type(uint256).max
        ];
        uint256 misses;
        uint256 prev;
        for (uint256 i; i < xs.length; ++i) {
            uint256 got = staking.emittedAt(xs[i]);
            uint256 want = _oracle(xs[i]);
            if (got != want || got < prev || got > TOTAL) {
                ++misses;
                console2.log("miss at index / got / want", i, got, want);
            }
            prev = got;
        }
        assertEq(misses, 0, "curve edges missed (listed above)");
    }

    // ── seeded blind walk: deposits, locks, exits, claims and clock jumps ────────────────────
    function test_E135_SeededWalk_MonotoneCurve_ExactClose_PaidNeverAboveFunded() public {
        uint256 seed = vm.envOr("E135_SEED", uint256(20261209));
        uint256 steps = vm.envOr("E135_STEPS", uint256(120));
        console2.log("E135_SEED", seed);
        address[3] memory who = [alice, bob, carol];
        uint256 funded;
        uint256 r = uint256(keccak256(abi.encode(seed, "fund")));
        uint256 first = r % TOTAL + 1;                                // 1 wei .. the cap
        vm.prank(admin); staking.fundEmission(first);
        funded = first;
        uint256 prevE;
        for (uint256 i; i < steps; ++i) {
            r = uint256(keccak256(abi.encode(seed, i)));
            address u = who[r % 3];
            uint256 act = (r >> 8) % 6;
            if (act == 0) {
                uint256 maxD = staking.maxLockDaysAvailable();
                if (maxD >= 90) {
                    vm.prank(u); vm.expectRevert(BlazePhoenixStaking.Staking__BelowMinimum.selector);
                    staking.deposit((r >> 24) % MIN_W, 90);
                    uint256 amt = MIN_W + (r >> 24) % ((r >> 16) % 3 == 0 ? MIN_W : 2_000_000e18);
                    vm.prank(u); try staking.deposit(amt, 90 + (r >> 128) % (maxD - 89)) {} catch {}
                }
            } else if (act == 1) {
                uint256 maxD = staking.maxLockDaysAvailable();
                if (maxD >= 90) { vm.prank(u); try staking.lock(90 + (r >> 32) % (maxD - 89)) {} catch {} }
            } else if (act == 2) {
                uint256 st = _staked(u);
                // two exits in three leave dust (under MIN_EMISSION_WEIGHT): no deposit is that small
                if (st > 0) {
                    uint256 out = (r >> 16) % 3 != 0 && st > MIN_W ? st - 1 - (r >> 40) % (MIN_W - 1) : 1 + (r >> 40) % st;
                    vm.prank(u); try staking.withdraw(out) {} catch {}
                }
            } else if (act == 3) {
                vm.prank(u); try staking.claimRewards() {} catch {}
            } else if (act == 4 && funded < TOTAL) {
                uint256 more = 1 + (r >> 48) % (TOTAL - funded);
                vm.prank(admin); staking.fundEmission(more);
                funded += more;
            } else {
                vm.warp(block.timestamp + (r >> 56) % 200 days);
            }
            vm.roll(block.number + 3);
            uint256 e = staking.emittedAt(block.timestamp);
            assertGe(e, prevE, "E(t) fell");
            assertEq(e, _oracle(block.timestamp), "E(t) departs from the literal oracle");
            prevE = e;
            assertLe(staking.totalRewardDistributed(), funded, "distributed above funded");
            assertLe(staking.totalRewardsPaid(), funded, "paid above funded");
        }
        vm.warp(START + T + 1); vm.roll(block.number + 3);
        for (uint256 k; k < 3; ++k) { vm.prank(who[k]); try staking.claimRewards() {} catch {} }
        assertEq(staking.emittedAt(staking.emissionEnd()), TOTAL, "E(8 years) is not exactly 135M");
        assertLe(staking.totalRewardsPaid(), funded, "paid above funded at the close");
        assertLe(staking.totalRewardsPaid(), staking.totalRewardDistributed(), "paid above distributed");
    }

    function _staked(address u) internal view returns (uint256 s) {
        (s,,,,,,,,,,,,,) = staking.getUserInfo(u);
    }
}
