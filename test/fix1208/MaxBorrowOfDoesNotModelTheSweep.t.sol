// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";

/// @notice `maxBorrowOf` DOES NOT MODEL THE SWEEP `borrow` RUNS FIRST.
///
///         `borrow` runs `_autoMaintain` before it reads its two caps; the view projects the
///         book's interest slice and the caller's own accrual, and no other position
///         (docs/KNOWN_ISSUES.md, "`effectiveStakeOf` reads stored state"). The direction of the
///         difference, as measured and pinned here:
///
///         - While the sweep books no loss, the quote is the largest amount `borrow` accepts:
///           not a wei below it, not a wei above it, from 1 to 40 years of two other borrowers
///           eroding.
///         - Once the sweep books a loss the reserve does not cover, `borrow` accepts nothing
///           (`Staking__InvariantBreached`) while the quote still reads a positive amount. The
///           quote reads 0 from the first transaction that records the loss.
///
///         Oracle: `borrow` itself, bisected over snapshots (both caps are monotone in the
///         amount: from the minimum, accepted up to the limit, refused above it). The code under test is the view.
///
///         No change of behaviour ships with these tests: they pin the documented one, and the
///         NatSpec of `maxBorrowOf` now states it. Green at 0c4a171, so no commit had them red;
///         what turns them red is a mutant (`.github/scripts/mutants.py`, each one run against
///         this file):
///
///         - `maxBorrowOf: the LTV room is quoted one wei short` fails the control and the
///           1-to-40-year gamut;
///         - `borrow: the breach gate is deleted`, `borrow: the breach is read before the sweep
///           books its losses` and `maxBorrowOf: the hard-breach closure of borrow is not read`
///           fail the 100-year test.
contract MaxBorrowOfDoesNotModelTheSweepTest is Base {
    uint256 internal constant STAKE = 1_000_000e18;
    uint256 internal constant DUST = 1e10;   // CONSERVATION_DUST

    function _accepts(uint256 a) internal returns (bool ok) {
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        try staking.borrow(a) { ok = true; } catch { ok = false; }
        vm.revertToState(snap);
    }

    /// The largest amount `borrow` accepts from alice (0 when it accepts none).
    function _largestAccepted() internal returns (uint256 lo) {
        uint256 hi = 2 * STAKE;
        assertFalse(_accepts(hi), "oracle: twice the stake is refused");
        while (hi - lo > 1) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_accepts(mid)) lo = mid; else hi = mid;
        }
    }

    /// Alice holds a debt-free stake; bob and carol borrow and are left to erode.
    function _book() internal returns (uint256 t0) {
        vm.prank(alice);
        staking.deposit(STAKE, 90);
        vm.prank(bob);
        staking.deposit(STAKE, 90);
        vm.prank(carol);
        staking.deposit(STAKE, 90);
        vm.roll(vm.getBlockNumber() + 11);
        uint256 bobBorrow = staking.maxBorrowOf(bob) * 6_139 / 10_000;
        vm.prank(bob);
        staking.borrow(bobBorrow);
        uint256 maxC = staking.maxBorrowOf(carol);
        vm.prank(carol);
        staking.borrow(maxC);
        vm.roll(vm.getBlockNumber() + 11);
        t0 = vm.getBlockTimestamp();
    }

    /// Control: no other borrower, so the sweep has nothing to move. The quote is the limit.
    function test_MAXBORROWSWEEP_control_withNoOtherBorrowerTheQuoteIsTheLimit() public {
        vm.prank(alice);
        staking.deposit(STAKE, 90);
        vm.roll(vm.getBlockNumber() + 11);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256 q = staking.maxBorrowOf(alice);
        assertGt(q, 0, "setup: a positive quote");
        assertEq(q, _largestAccepted(), "the quote is the largest amount borrow accepts");
    }

    /// Gamut: 1 to 40 years. The sweep attributes bob and carol and books no loss.
    function test_MAXBORROWSWEEP_theQuoteIsTheLimitWhileTheSweepBooksNoLoss() public {
        uint256 t0 = _book();
        uint256[5] memory yearsAhead = [uint256(1), 5, 10, 20, 40];
        for (uint256 i; i < yearsAhead.length; ++i) {
            uint256 snap = vm.snapshotState();
            vm.warp(t0 + yearsAhead[i] * 365 days);
            uint256 q = staking.maxBorrowOf(alice);
            assertGt(q, 0, "setup: a positive quote");
            assertEq(q, _largestAccepted(), "the quote is the largest amount borrow accepts");
            vm.revertToState(snap);
        }
    }

    /// 100 years: carol's interest is past her stake and the reserve. The quote is read before
    /// anybody records that loss; the sweep inside `borrow` records it and the borrow is refused.
    /// Gamut of the amount: the minimum, half the quote, the quote.
    function test_MAXBORROWSWEEP_aSweepThatBooksALossRefusesTheBorrowAboveAPositiveQuote() public {
        uint256 t0 = _book();
        vm.warp(t0 + 100 * 365 days);
        uint256 q = staking.maxBorrowOf(alice);
        assertGt(q, 2_000e18, "the quote reads a positive amount, half of it above the minimum");
        assertEq(staking.totalBadDebt(), 0, "setup: no loss is recorded yet");
        assertTrue(staking.isSolvent(), "setup: the book reads solvent before the sweep");

        uint256[3] memory amounts = [uint256(1_000e18), q / 2, q];
        for (uint256 i; i < amounts.length; ++i) {
            vm.prank(alice);
            vm.expectRevert(BlazePhoenixStaking.Staking__InvariantBreached.selector);
            staking.borrow(amounts[i]);
        }

        // The same sweep, run by a transaction that goes through: the loss it books is what
        // closed the borrow, and from here the quote reads the closed door.
        vm.prank(keeper);
        staking.pokeExpiredLock(alice);
        assertGt(staking.totalBadDebt(), DUST, "the sweep booked a third-party loss");
        assertFalse(staking.isSolvent(), "that loss left the pot short");
        assertEq(staking.maxBorrowOf(alice), 0, "the quote reads 0 once the loss is recorded");
    }
}
