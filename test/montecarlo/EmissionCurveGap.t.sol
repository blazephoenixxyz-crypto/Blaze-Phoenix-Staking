// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {EmissionCurveWalkTest} from "./EmissionCurveWalk.t.sol";

/// @notice The EC-7 maximiser of Monte Carlo campaign 2 (`docs/MONTE_CARLO_EMISSION.md`), replayed
///         and taken apart.
///
/// EC-7 says the quotes never exceed what the contract holds outside stake and reserve, and the
/// campaign reports the largest distance between the two: 1,681,405.17 BZPX (on the 90M schedule,
/// tree 541b97b) at (k, j, i) = (1, 13, 161), the forced close of sequence 13 of batch 1. On the
/// 135M schedule every flow is 3/2 of the 90M one (90M + 48M - 3M against 60M + 32M - 2M), so the
/// replay of the same coordinates must land on 3/2 of the campaign's figure, up to the floors of
/// the rates. A number that large must be accounted for, to the wei, before it is called anything:
/// the asserts below relate the measured quantities to each other, not to a replayed literal.
///
/// It is the stale boost of ONE lapsed lock. A lock that lapses keeps its boosted weight in the
/// denominator until the position is touched, so the windows after its `unlockTime` are booked on
/// `totalRewardDistributed` at the boost, while `pendingRewards` already quotes the position at
/// 1.00x from `unlockTime` on (LOCK-STALE). The difference is held by the contract and quoted to
/// nobody. The first touch settles it through `_settleEmission`: the position is paid its quote,
/// and the part the lapsed boost never earned moves back to `rewardReserve`, where the treasury
/// sweep takes it. What is left afterwards is below CONSERVATION_DUST, not decomposed further here.
contract EmissionCurveGapTest is EmissionCurveWalkTest {
    uint256 internal constant GAP_90M = 1681405174094090999081348;    // the campaign's maximiser, 90M schedule (tree 541b97b)
    uint256 internal constant DUST    = 1e10;                         // CONSERVATION_DUST

    function _gap() internal view returns (uint256 gap) {
        uint256 quoted;
        for (uint256 a; a < actors.length; ++a) quoted += s.pendingRewards(actors[a]);
        gap = token.balanceOf(address(s)) - s.totalStaked() - s.rewardReserve() - quoted;
    }

    function test_ECG_gap_1_13_161_isTheStaleBoostOfOneLapsedLock_returnedToRewardReserveOnTouch() public {
        _sequence(1, 13, 160);

        // The replay lands on the campaign's coordinates, at 3/2 of its 90M maximiser up to the
        // floors of the rates, and the close has swept the reserve.
        assertEq(worstGapJ, 13, "sequence");
        assertEq(worstGapI, 161, "action");
        assertApproxEqAbs(worstGap, 3 * GAP_90M / 2, 2e9, "not 3/2 of the campaign's 90M maximiser");
        assertEq(s.rewardReserve(), 0, "the close left a reserve");
        uint256 gapBefore = _gap();
        assertEq(gapBefore, worstGap, "the gap moved between the close and the sweep");

        // Anyone touches every position. Exactly one has a lapsed lock still carrying its boost.
        uint256 lapsed; uint256 paid;
        for (uint256 a; a < actors.length; ++a) {
            uint256 quote = s.pendingRewards(actors[a]);
            uint256 bal   = token.balanceOf(actors[a]);
            vm.prank(STRANGER);
            try s.pokeExpiredLock(actors[a]) {
                ++lapsed;
                paid = token.balanceOf(actors[a]) - bal;
                assertEq(paid, quote, "the touch paid something else than the quote");
            } catch {
                assertEq(token.balanceOf(actors[a]), bal, "a refused poke moved tokens");
            }
        }
        assertEq(lapsed, 1, "lapsed locks");
        assertGt(paid, DUST, "the lapsed position was paid a real quote");

        // The whole gap, less rounding, is back in the reserve: it was never anyone's reward.
        uint256 reserve = s.rewardReserve();
        uint256 left = _gap();
        assertEq(reserve, gapBefore - left, "the touch moved the gap, and only the gap, into rewardReserve");
        assertGt(reserve, DUST, "the stale boost returned is a real amount, not rounding");
        assertLt(left, DUST, "what stays unassigned after the touch is rounding");

        // And the treasury sweep, which had already run once, takes it.
        uint256 t0 = token.balanceOf(treasury);
        vm.prank(admin);
        s.sweepUndistributedEmission();
        assertEq(token.balanceOf(treasury) - t0, reserve, "the second sweep");
        assertEq(s.rewardReserve(), 0, "the second sweep left a reserve");
        assertEq(_gap(), left, "the sweep moved the gap");
    }
}
