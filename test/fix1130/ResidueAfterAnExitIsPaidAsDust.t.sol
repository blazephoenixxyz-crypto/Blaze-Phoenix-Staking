// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";

/// @notice A position that BECOMES dust is paid as dust from that moment, and not one second
///         earlier. `MIN_EMISSION_WEIGHT` (1,000 BZPX of total weight) throttles a residual
///         denominator; the matrix in `test/assurance/EmissionScheduleMatrix.t.sol` pins the mark
///         for a weight that never moves. Here the weight CROSSES the mark inside the programme,
///         through each door that can move it: a partial `withdraw` takes it below, a `borrow`
///         takes it down to the mark and the interest of that loan below it, a `repay` brings it
///         back. Two things are pinned at every crossing:
///           1. the window that closed before the call is paid at the weight that earned it;
///           2. the window that opens after the call is paid at the weight the call left behind.
///         The mark is written as the literal `1_000e18`, and the two emission figures are the
///         literals of the schedule matrix (`TOTAL - E(90 days)` and its complement), so nothing
///         asserted here moves with the contract. The one figure read from the contract is the
///         schedule delta of the repay vector (`emittedAt`), which the matrix pins on its own.
///         A borrower's window is paid net of the interest that window charged to the stake, so
///         the repay vector is a two-sided bound, not an equality.
contract ResidueAfterAnExitIsPaidAsDustTest is Base {
    uint256 internal constant START = 1_900_000_000;                   // Base.setUp deploys here
    uint256 internal constant T     = 8 * 31_536_000;                  // EMISSION_LENGTH
    uint256 internal constant TOTAL = 135_000_000e18;                   // TOTAL_REWARDS
    uint256 internal constant MIN_W = 1_000e18;                        // MIN_EMISSION_WEIGHT
    // Scheduled over the first 90 days, and over the rest of the programme (schedule matrix).
    uint256 internal constant FIRST_90_DAYS = 5_732_876_712_328_767_121_536_000;
    uint256 internal constant AFTER_90_DAYS = 129_267_123_287_671_232_878_464_000;

    function setUp() public override {
        super.setUp();
        vm.prank(admin); staking.fundEmission(TOTAL);
    }

    /// @dev alice stakes `stake` for the shortest lock and reaches its unlock without any call in
    ///      between, so the whole first window is still unsettled when the vector's call lands.
    function _stakeToTheUnlock(uint256 stake) internal {
        vm.prank(alice); staking.deposit(stake, 90);
        vm.warp(START + 90 days); vm.roll(block.number + 20);
    }

    /// @dev What the programme delivers after alice, at the unlock, withdraws down to `left`.
    function _deliveredAfterWithdrawingDownTo(uint256 left, bool pokedFirst) internal returns (uint256) {
        _stakeToTheUnlock(5_000e18);
        if (pokedFirst) { vm.prank(keeper); staking.pokeExpiredLock(alice); }
        vm.prank(alice); staking.withdraw(5_000e18 - left);
        assertEq(staking.totalRewardDistributed(), FIRST_90_DAYS, "the window before the exit is paid in full");
        assertEq(staking.totalBoostedEffective(), left, "fixture: the weight left behind is the stake left behind");
        vm.warp(START + T); vm.roll(block.number + 2);
        vm.prank(alice); staking.claimRewards();
        return staking.totalRewardDistributed() - FIRST_90_DAYS;
    }

    // ── partial withdraw: the weight crosses the mark downwards ──────────────────────────────

    function test_WithdrawDownToOneWei_TheWindowBeforeIsPaidInFull_TheRestIsPaidAsOneWei() public {
        assertEq(_deliveredAfterWithdrawingDownTo(1, false), 129_267, "floor(X * 1 / 1e21)");
    }

    function test_WithdrawDownToOneWeiBelowTheMark_TheRestIsThrottled() public {
        assertEq(_deliveredAfterWithdrawingDownTo(MIN_W - 1, false),
            129_267_123_287_671_232_878_334_732, "floor(X * (1e21 - 1) / 1e21)");
    }

    function test_WithdrawDownToTheMark_TheRestIsPaidInFull() public {
        assertEq(_deliveredAfterWithdrawingDownTo(MIN_W, false), AFTER_90_DAYS, "no throttle at the mark");
    }

    function test_WithdrawDownToOneWeiAboveTheMark_TheRestIsPaidInFull() public {
        assertEq(_deliveredAfterWithdrawingDownTo(MIN_W + 1, false), AFTER_90_DAYS, "no throttle above the mark");
    }

    /// @dev Order of calls: a keeper normalising the lock first changes nothing of the above.
    function test_WithdrawDownToOneWeiBelowTheMark_AfterAKeeperPoke_IsTheSameAnswer() public {
        assertEq(_deliveredAfterWithdrawingDownTo(MIN_W - 1, true),
            129_267_123_287_671_232_878_334_732, "the poke moves no window");
    }

    // ── borrow: the effective weight comes down to the mark, its interest crosses it ─────────
    // No borrow ends below the mark. With stake S and debt D, an accepted loan A satisfies
    // D + A <= (S - D) / 2, so the weight it leaves is S - D - A >= 2D + A, and A >= 1,000 BZPX.
    // The equality is S = 2,000, D = 0, A = 1,000: that loan lands on the mark and one more wei is
    // refused. Interest takes a borrower below the mark, and a repayment sets the last wei.

    /// @dev alice, with 2,000 staked, borrows the 1,000 that leave the weight on the mark.
    function _borrowDownToTheMark() internal {
        _stakeToTheUnlock(2_000e18);
        vm.prank(alice); staking.borrow(1_000e18);
        assertEq(staking.totalRewardDistributed(), FIRST_90_DAYS, "the window before the borrow is paid in full");
        assertEq(staking.totalBoostedEffective(), MIN_W, "fixture: the weight is the stake net of the debt");
    }

    /// @dev One day of interest takes the weight below the mark; alice repays all of it but one wei.
    function _interestTakesTheWeightOneWeiBelowTheMark() internal {
        vm.warp(START + 91 days); vm.roll(block.number + 2);
        vm.prank(alice); staking.claimRewards();
        uint256 weight = staking.totalBoostedEffective();
        assertLt(weight, MIN_W - 1, "fixture: the interest took the weight below the mark");
        vm.prank(alice); staking.repay(MIN_W - 1 - weight);
        assertEq(staking.totalBoostedEffective(), MIN_W - 1, "fixture: one wei below the mark, with debt");
    }

    function test_BorrowTakingTheWeightOneWeiBelowTheMark_TheWindowBeforeIsPaidInFull() public {
        uint256 snap = vm.snapshotState();
        _stakeToTheUnlock(2_000e18);
        vm.prank(alice);
        vm.expectRevert(BlazePhoenixStaking.Staking__LTVExceeded.selector);
        staking.borrow(1_000e18 + 1);
        assertTrue(vm.revertToState(snap), "fixture: the state was not restored");

        uint256 wallet = token.balanceOf(alice);
        _borrowDownToTheMark();
        // The accumulator floors over a weight of 2,040e18: at most 2,040 wei, and the settle one more.
        assertApproxEqAbs(token.balanceOf(alice), wallet - 1_000e18 + FIRST_90_DAYS, 2_041,
            "alice is paid the window at the weight that earned it");
        _interestTakesTheWeightOneWeiBelowTheMark();
    }

    // ── partial repay: the effective weight crosses the mark upwards ─────────────────────────

    function test_RepayBringingTheWeightBack_TheWindowBeforeIsStillPaidAsDust() public {
        _borrowDownToTheMark();
        _interestTakesTheWeightOneWeiBelowTheMark();
        uint256 before = staking.totalRewardDistributed();
        // Explicit instants: under via-IR a `block.timestamp` read after `vm.warp` may be folded.
        vm.warp(START + 103 days); vm.roll(block.number + 2);
        uint256 scheduled = staking.emittedAt(START + 103 days) - staking.emittedAt(START + 91 days);
        assertGt(scheduled, 1e21, "fixture: the window is large enough for the throttle to show");
        assertEq(staking.totalBoostedEffective(), MIN_W - 1, "fixture: nothing moved the weight inside the window");
        assertEq(staking.totalRewardDistributed(), before, "fixture: the window is still unsettled");
        assertEq(staking.lastRewardTime(), START + 91 days, "fixture: the window opened one wei below the mark");
        vm.prank(alice); staking.repay(500e18);
        assertGt(staking.totalBoostedEffective(), MIN_W, "fixture: the repay took the weight above the mark");
        uint256 paid = staking.totalRewardDistributed() - before;
        // The repay lifts the weight above the mark, and the window it closes is still paid as
        // dust: never above the share of the weight that earned it (one wei below the mark)...
        assertLe(paid, scheduled * (MIN_W - 1) / MIN_W, "the window before the repay is not paid at the weight after it");
        // ...and below that share only by the interest the same window charged to the stake
        // (1,000 BZPX at 3.5% over 12 days is 1.15 BZPX; 2 BZPX bounds it).
        assertGe(paid, scheduled * (MIN_W - 2e18) / MIN_W, "the window before the repay is settled by the repay");
    }
}
