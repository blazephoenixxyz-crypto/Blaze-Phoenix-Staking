// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================================
//  EMISSION DELIVERY INDEX — how much of the scheduled emission actually reaches positions.
//
//  Delivery = `totalRewardDistributed`; whatever is not delivered stays in `rewardReserve`
//  (and reaches the treasury through `sweepUndistributedEmission`). The literals below are
//  derived independently of the contract, from the published schedule (a 90M base, linear over
//  8 years, plus a 45M bonus paid 24M, 12M, 6M, 3M over four 2-year periods), evaluated in Python
//  as a walk over the periods at their floored rates, not read back from the contract:
//    PERIOD = 2·365 days = 63 072 000 s, 4 periods, the close at 2920 days,
//    R0 = ⌊90M / 2920 days⌋ + ⌊24M / PERIOD⌋ = 737 252 663 622 526 636 wei/s (the period-0 rate),
//    end-of-programme emission E_end = 135 000 000e18 = the whole budget: no tail,
//    one year at R0 = R0 · 365 days = 23.25M − 7 104 000 wei (the floor of R0, not a round 23.25M),
//    E(start + 730 days) = R0 · 730 days + 3 264 000 wei (the period-0 bonus remainder, paid in the
//    first turn second) = 46.5M − 10 944 000 wei.
//
//  What each test measures:
//    full pool, start to end         -> delivery = E_end; the reserve ends at zero and the sweep
//                                       has nothing to send (Staking__ZeroAmount)
//    empty pool in the first year    -> delivery = E_end − one year at R0
//    a single 1-wei position         -> delivery = (E_end − 90 days at R0) · 1 / 1e21 = 129 267 wei (the
//                                       MIN_EMISSION_WEIGHT throttle); 1 wei is what an exit leaves, 90 days in
//    empty pool for the whole programme -> the sweep sends all 135 000 000e18 to the treasury
//    under-funded window (10M)       -> pays what exists and stops (reserve clamp)
//    lone lock left untouched past its unlockTime -> delivery = E(unlock) + (E_end − E(unlock)) · 1.00x/1.25x;
//                                       the rest of its own boost stays in the reserve
//
//  A lock that lapses is normalised by the first transaction whose lock window reaches it (or by
//  anyone, with `pokeExpiredLock`); the fixtures below do that at unlockTime, which is what any
//  traffic does. The last test leaves it untouched and pins what the split at unlockTime pays.
// =============================================================================================

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";

contract EmissionDeliveryIndexTest is Base {
    uint256 internal constant E_END             = 135_000_000e18;                          // 90M + 24M + 12M + 6M + 3M
    uint256 internal constant ONE_YEAR_AT_R0    = 23_249_999_999_999_999_992_896_000;      // 23.25M − 7 104 000 wei
    uint256 internal constant AFTER_EMPTY_YEAR  = 111_750_000_000_000_000_007_104_000;      // E_END − ONE_YEAR_AT_R0
    uint256 internal constant ONE_WEI_DELIVERED = 129_267;                                 // ⌊(E_END − R0 · 90 days) / 1e21⌋
    uint256 internal constant E_AT_UNLOCK       = 46_499_999_999_999_999_989_056_000;      // E(start + 730 days), the first turn
    uint256 internal constant DUST              = 1e10;                                    // CONSERVATION_DUST

    /// @dev What any transaction's lock window does once `who`'s commitment has elapsed.
    function _normaliseAt(address who, uint256 unlock) internal {
        vm.warp(unlock); vm.roll(block.number + 2);
        vm.prank(keeper); staking.pokeExpiredLock(who);
    }

    /// The schedule closes at exactly the budget, so a pool that is never empty takes all of it:
    /// nothing is left in the reserve, and the sweep is refused for want of a residue.
    function test_FullPoolReceivesTheWholeSchedule() public {
        vm.prank(alice); staking.deposit(1_000_000e18, 730);
        vm.prank(admin); staking.fundEmission(135_000_000e18);
        _normaliseAt(alice, block.timestamp + 730 days);
        vm.warp(staking.emissionEnd()); vm.roll(block.number + 2);

        vm.prank(alice); staking.claimRewards();

        assertEq(staking.totalRewardDistributed(), E_END, "the whole schedule must be delivered");
        assertEq(staking.rewardReserve(), 0, "the schedule leaves no tail in the reserve");
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__ZeroAmount.selector);
        staking.sweepUndistributedEmission();
    }

    function test_EmptyFirstYearStaysInTheReserve() public {
        vm.warp(block.timestamp + 365 days);                    // first year with an empty pool
        vm.prank(admin); staking.fundEmission(135_000_000e18);  // settles before funding: tbe == 0
        vm.prank(alice); staking.deposit(1_000_000e18, 730);
        _normaliseAt(alice, block.timestamp + 730 days);
        vm.warp(staking.emissionEnd()); vm.roll(block.number + 2);

        vm.prank(alice); staking.claimRewards();

        assertEq(staking.totalRewardDistributed(), AFTER_EMPTY_YEAR, "an empty first year is not delivered");
        assertEq(staking.rewardReserve(), ONE_YEAR_AT_R0, "the empty window stays in the reserve, for the sweep");
    }

    /// No deposit is under 1,000 BZPX: the 1-wei position is what an exit leaves once the 90-day
    /// lock is over. The reserve is empty until then, so the window is [90 days, the close]:
    /// 135 000 000e18 − 737 252 663 622 526 636 · 7 776 000 = 129 267 123 287 671 232 878 464 000 wei
    /// of schedule, times 1 / 1e21.
    function test_OneWeiCannotCaptureTheSchedule() public {
        vm.prank(alice); staking.deposit(1_000e18, 90);
        vm.warp(staking.emissionStart() + 90 days); vm.roll(vm.getBlockNumber() + 11);
        vm.startPrank(alice); staking.withdraw(1_000e18 - 1); staking.lock(730); vm.stopPrank();
        assertEq(staking.totalBoostedEffective(), 1, "setup: the whole weight is one wei");
        assertEq(staking.totalRewardDistributed(), 0, "setup: nothing was released before the window");
        vm.prank(admin); staking.fundEmission(135_000_000e18);
        vm.warp(staking.emissionEnd()); vm.roll(block.number + 2);

        vm.prank(alice); staking.claimRewards();

        assertEq(staking.totalRewardDistributed(), ONE_WEI_DELIVERED, "1 wei scales the schedule by 1/1e21");
    }

    function test_UnderfundedWindowIsClampedToTheReserve() public {
        vm.prank(alice); staking.deposit(1_000_000e18, 730);
        vm.prank(admin); staking.fundEmission(10_000_000e18);   // 1/18 of the programme
        _normaliseAt(alice, block.timestamp + 730 days);
        vm.warp(staking.emissionEnd()); vm.roll(block.number + 2);

        vm.prank(alice); staking.claimRewards();

        assertEq(staking.totalRewardDistributed(), 10_000_000e18, "the window stops at what the reserve holds");
        assertEq(staking.rewardReserve(), 0, "the reserve ends at zero");
    }

    /// LOCK-STALE, the split at unlockTime (`_postUnlockAtBase`) with nobody to normalise the lock:
    /// alice is the whole book, so the emission up to unlockTime (period 0 up to its turn second,
    /// E_AT_UNLOCK) is hers at 1.25x and the rest of the programme is priced at 1.00x of the 1.25x
    /// weight that still sits in the denominator. Delivery = E_AT_UNLOCK + (E_END − E_AT_UNLOCK) ·
    /// 10 000 / 12 500 = 117 300 000e18 − 2 188 800 wei. The book is alice's 1.25x weight alone, so
    /// the accumulator moves once, by E_END · 1e18 / 1 250 000e18 = 108e18 with no remainder, and
    /// the window earns E_END to the wei; the split is one floor over it. The other 0.25/1.25 of the
    /// second part (17 700 000e18 + 2 188 800 wei) is not paid to anyone: it stays in the reserve for
    /// the sweep. Normalised at unlockTime (the first test) the same book takes the whole schedule.
    function test_LOCKSTALE_documents_aLoneLapsedLockLeftUntouchedLeavesItsBoostInTheReserve() public {
        vm.prank(alice); staking.deposit(1_000_000e18, 730);
        vm.prank(admin); staking.fundEmission(135_000_000e18);
        vm.warp(staking.emissionEnd()); vm.roll(block.number + 2);

        vm.prank(alice); staking.claimRewards();

        // the window earned E_END (one exact accumulator step); one floor splits it at unlockTime
        uint256 delivered = E_END * (12_500 * E_AT_UNLOCK + 10_000 * (E_END - E_AT_UNLOCK)) / (12_500 * E_END);
        assertEq(staking.totalRewardDistributed(), delivered,
                 "the boost is paid up to unlockTime and the base after it, to the wei");
        assertEq(staking.rewardReserve(), 135_000_000e18 - staking.totalRewardDistributed(),
                 "what was not paid stays in the reserve");
    }

    function test_EmptyProgrammeSweepsTheWholeBudgetToTreasury() public {
        vm.prank(admin); staking.fundEmission(135_000_000e18);
        vm.warp(staking.emissionEnd()); vm.roll(block.number + 2);
        uint256 before = token.balanceOf(treasury);

        vm.prank(admin); staking.sweepUndistributedEmission();

        assertEq(token.balanceOf(treasury) - before, 135_000_000e18, "with no positions, everything goes to the treasury");
        assertEq(staking.totalRewardDistributed(), 0, "nothing delivered");
    }
}
