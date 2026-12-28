// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================
//  A loan nobody touches for decades, and the two ways out (docs/KNOWN_ISSUES.md).
//
//  The year and the loss are the ones an independent model measured on the compiled
//  contract; here they are asserted, so a change of the interest or of the sweep that
//  moves them is seen.
//  Mutants: .github/scripts/mutants.py, the "(T-...)" entries.
// =============================================================================

import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {AgedLoans} from "./AgedLoans.sol";

contract LongTailExitsTest is AgedLoans {
    uint256 internal constant LOSS = 19_762.14078e18;           // to the sixth decimal, from the model
    bytes4 internal immutable SHUT = BlazePhoenixStaking.Staking__InvariantBreached.selector;

    /// `gap` days with nobody, and then a stranger closes the two big loans.
    function _silence(uint256 gap) internal {
        _on(gap * 1 days);
        vm.startPrank(stranger); s.liquidate(big1); s.liquidate(big2); vm.stopPrank();
    }
    function _thirtyDays() internal {
        _silence(30);
        assertEq(_years(), 19_12, "the year of the loss");
        assertEq(s.protocolReserve(), 0, "the reserve went first");
        assertApproxEqAbs(s.totalBadDebt(), LOSS, 0.000001e18, "the loss above the reserve");
        (bool ok, bytes4 why) = _tries(dave, abi.encodeCall(s.withdraw, (1e18)));
        assertFalse(ok, "somebody with no debt withdraws over a loss nobody paid");
        assertEq(why, SHUT, "and is told why");
    }

    function test_LongTail_TwentyNineDaysWithNobodyLoseNothing() public {
        _silence(29);
        assertEq(s.totalBadDebt(), 0, "no loss is left to anybody");
        assertGt(_gets(dave, abi.encodeCall(s.withdraw, (2_000e18)), "the door is open"), 2_000e18, "and pays the stake with its rewards");
    }

    /// The loans are closed by whoever comes: no keeper, no admin, nothing lost.
    function test_LongTail_OneVisitADayClosesTheLoansInTime() public {
        while (s.totalLiquidations() < 2) {
            _on(1 days);
            _does(alice, abi.encodeCall(s.claimRewards, ()), "a visit is refused over a loss it did not prevent");
            assertLt(_years(), 19_12, "the loans were not closed in time");
        }
        assertEq(s.totalBadDebt(), 0, "no loss is left to anybody");
        assertGt(_gets(dave, abi.encodeCall(s.withdraw, (2_000e18)), "the door is open"), 2_000e18, "and pays the stake with its rewards");
    }

    /// The first way out: anybody pays the loss, to the wei, and every exit pays in full, rewards included.
    function test_LongTail_AfterThirtyDays_WhoeverPaysTheLossOpensTheDoorToEverybody() public {
        _thirtyDays();
        uint256 loss = s.totalBadDebt();
        vm.prank(first); t.transfer(stranger, loss);
        vm.prank(stranger); t.approve(address(s), loss);
        _does(stranger, abi.encodeCall(s.absorbBadDebt, (loss)), "a stranger cannot pay the loss");
        assertEq(s.totalBadDebt(), 0, "the loss is off the books");
        assertApproxEqAbs(_gets(dave, abi.encodeCall(s.withdraw, (2_000e18)), "the door is open"), 7_469_158.448555e18, 0.000001e18, "nineteen years of rewards and the stake");
        assertGt(_gets(alice, abi.encodeCall(s.withdraw, (2_000e18)), "and open to the next"), 2_000e18, "with what she had not claimed");
    }

    /// The second: anybody trips the breaker, and each person leaves with the stake less what is owed, and no rewards.
    function test_LongTail_AfterThirtyDays_TheBreakerPaysEveryStakeAndNoRewards() public {
        _thirtyDays();
        _does(stranger, abi.encodeCall(s.tripBreaker, ()), "a stranger cannot trip the breaker");
        bytes memory out = abi.encodeCall(s.emergencyWithdraw, ());
        assertEq(_gets(dave, out, "no debt, never claimed"), 2_000e18, "the whole stake, and not one of 7.4 million of rewards");
        assertEq(_gets(alice, out, "no debt"), 2_000e18, "the whole stake");
        uint256 here = vm.snapshotState();
        uint256 paid = _gets(carla, out, "a small debt");
        vm.revertToStateAndDelete(here);
        s.syncEquity(carla);                                        // takes the interest due off her stake; anybody may call it
        (uint256 stake, uint256 debt) = _position(carla);
        assertEq(debt, 100e18, "setup: the small loan is still there");
        assertGt(stake, 19_000e18, "setup: and most of its stake");
        assertEq(paid, stake - debt, "the stake less the interest due and the debt");
    }
    function _position(address who) internal view returns (uint256 stake, uint256 debt) {
        (stake, debt,,,,,,,,,,,,) = s.getUserInfo(who);
    }
}
