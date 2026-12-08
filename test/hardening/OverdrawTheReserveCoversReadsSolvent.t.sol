// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";

/// @notice AN OVERDRAW THE RESERVE COVERS READS SOLVENT.
///
///         Regime (the one of `TerminalDistressOrdering.t.sol`): the eager global debit of
///         interest has taken `totalStaked` to zero while carol's uncollectible excess is not
///         attributed yet. Seizing bob first debits `totalStaked` past zero and the rest is
///         carried in `stakedOverdraw`. Carol's later attribution settles the overdraw and takes
///         her shortfall from the protocol reserve first; only what the reserve cannot cover is
///         recorded as bad debt.
///
///         Between the two seizures the conservation identity gives, on the unfloored branch,
///         `owed − balance == totalBadDebt + stakedOverdraw` when `_owed()` counts the whole
///         reserve. The reserve that will settle the overdraw is not a claim, so that read is
///         above the deficit the book has once the loss is recorded, and on a book the reserve
///         covers it is a breach that does not exist: anyone could call `tripBreaker()`.
///         `_owed()` now counts the reserve net of the overdraw, floored at zero, so the read is
///         `totalBadDebt + max(stakedOverdraw − protocolReserve, 0)`: zero on a covered book,
///         and still the uncovered part on a book whose reserve is short.
///
///         Oracle: the deficit the same book reads after carol's loss is recorded (there
///         `stakedOverdraw == 0`, so the read does not depend on the term under test).
///
///         Red at 0c4a171 (`_owed()` counted the whole reserve): the three tests. The first two
///         fail on the covered book reading a breach; the third fails on the exact value (the
///         read was the whole overdraw, not its uncovered part) and pins the other side of the
///         clamp: the fix removes the covered part only.
contract OverdrawTheReserveCoversReadsSolventTest is Base {
    uint256 internal constant STAKE = 1_000_000e18;
    uint256 internal constant DUST = 1e10;   // CONSERVATION_DUST

    function _book(uint256 yearsAhead) internal {
        vm.prank(bob);
        staking.deposit(STAKE, 90);
        vm.prank(carol);
        staking.deposit(STAKE, 90);
        vm.roll(block.number + 11);
        uint256 bobBorrow = staking.maxBorrowOf(bob) * 6_139 / 10_000;
        vm.prank(bob);
        staking.borrow(bobBorrow);
        uint256 maxC = staking.maxBorrowOf(carol);
        vm.prank(carol);
        staking.borrow(maxC);
        vm.roll(block.number + 11);
        vm.warp(block.timestamp + yearsAhead * 365 days);
    }

    /// The deficit the book reads once carol's loss is recorded.
    function _recordedDeficit() internal returns (uint256 d) {
        uint256 snap = vm.snapshotState();
        vm.prank(keeper);
        staking.liquidate(carol);
        assertEq(staking.stakedOverdraw(), 0, "oracle: the attribution settled the overdraw");
        d = staking.solvency().deficit;
        vm.revertToState(snap);
    }

    function test_OVERDRAWREAD_aReserveCoveredOverdrawReadsSolventAndCannotBeTripped() public {
        _book(100);
        vm.prank(keeper);
        staking.liquidate(bob);
        uint256 overdraw = staking.stakedOverdraw();
        assertGt(overdraw, DUST, "setup: seizing bob first overdrew totalStaked past the dust");
        assertEq(staking.totalBadDebt(), 0, "setup: no loss is recorded");
        assertGe(staking.protocolReserve(), overdraw, "setup: the reserve covers the overdraw");
        assertEq(_recordedDeficit(), 0, "setup: the book has no deficit once the loss is recorded");

        BlazePhoenixStaking.SolvencyReport memory r = staking.solvency();
        assertEq(r.deficit, 0, "the read deficit is the recorded one");
        assertEq(r.owed, r.backing, "owed is the balance: no recorded loss, the overdraw is covered");
        assertTrue(r.solvent, "the report reads solvent");
        assertTrue(staking.isSolvent(), "the book reads solvent");

        vm.prank(address(0xBEEF));
        vm.expectRevert(BlazePhoenixStaking.Staking__NoBreach.selector);
        staking.tripBreaker();
        assertFalse(staking.emergencyMode(), "no emergency on a covered book");
    }

    /// Every whole-year horizon 10..100, bob seized first. Where the seizure overdraws, the read
    /// before carol is recorded is never above the one after.
    function test_OVERDRAWREAD_theReadDeficitIsNeverAboveTheRecordedOneAtEveryHorizon() public {
        _book(0);
        uint256 t0 = block.timestamp;
        uint256 overdrawn;
        for (uint256 y = 10; y <= 100; y += 1) {
            uint256 snap = vm.snapshotState();
            vm.warp(t0 + y * 365 days);
            vm.prank(keeper);
            try staking.liquidate(bob) {
                if (staking.stakedOverdraw() > 0) {
                    overdrawn++;
                    assertLe(staking.solvency().deficit, _recordedDeficit(), "read deficit above the recorded one");
                }
            } catch {}
            vm.revertToState(snap);
        }
        assertGt(overdrawn, 0, "setup: at least one horizon overdraws");
    }

    /// The other side of the clamp. Part of the reserve is moved to the emission funding, which
    /// covers no loss (the conservation identity still holds: one claim becomes another), so the
    /// overdraw is past the reserve. The uncovered part is a loss the attribution will record,
    /// and it still reads.
    /// Gamut: reserve short by 1 wei past the dust, by half the overdraw, and empty.
    function test_OVERDRAWREAD_anOverdrawPastTheReserveStillReadsItsUncoveredPart() public {
        _book(100);
        vm.prank(keeper);
        staking.liquidate(bob);
        uint256 overdraw = staking.stakedOverdraw();
        uint256 reserve = staking.protocolReserve();
        assertGt(overdraw, 2 * DUST, "setup: overdraw past the dust");
        assertGe(reserve, overdraw, "setup: the reserve covers the overdraw");
        assertEq(staking.totalBadDebt(), 0, "setup: no loss is recorded");

        uint256[3] memory shortBy = [DUST + 1, overdraw / 2, overdraw];
        for (uint256 i; i < shortBy.length; ++i) {
            uint256 snap = vm.snapshotState();
            _spendReserveDownTo(overdraw - shortBy[i]);
            BlazePhoenixStaking.SolvencyReport memory r = staking.solvency();
            assertEq(r.deficit, shortBy[i], "the read deficit is the overdraw the reserve cannot cover");
            assertFalse(r.solvent, "the uncovered overdraw reads as a breach");
            assertLe(r.deficit, _recordedDeficit(), "and it is not above the recorded one");
            vm.prank(address(0xBEEF));
            staking.tripBreaker();
            assertTrue(staking.emergencyMode(), "a real shortfall can still be tripped");
            vm.revertToState(snap);
        }

        // One wei inside the dust: not a breach.
        _spendReserveDownTo(overdraw - DUST);
        assertTrue(staking.isSolvent(), "a shortfall inside the dust reads solvent");
    }

    /// Lowers `protocolReserve` to `target` and raises `rewardReserve` by the same amount.
    function _spendReserveDownTo(uint256 target) internal {
        uint256 moved = staking.protocolReserve() - target;
        uint256 funding = staking.rewardReserve();
        vm.store(address(staking), _slotOf(staking.protocolReserve.selector), bytes32(target));
        vm.store(address(staking), _slotOf(staking.rewardReserve.selector), bytes32(funding + moved));
        assertEq(staking.protocolReserve(), target, "setup: reserve written");
        assertEq(staking.rewardReserve(), funding + moved, "setup: emission funding written");
    }

    /// The one storage slot a public getter reads (no layout constant in the test).
    function _slotOf(bytes4 getter) internal returns (bytes32) {
        vm.record();
        (bool ok,) = address(staking).staticcall(abi.encodeWithSelector(getter));
        assertTrue(ok, "getter");
        (bytes32[] memory reads,) = vm.accesses(address(staking));
        assertEq(reads.length, 1, "setup: the getter reads one slot");
        return reads[0];
    }
}
