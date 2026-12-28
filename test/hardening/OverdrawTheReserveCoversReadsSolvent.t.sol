// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {Pot} from "../Pot.sol";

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
///         Red at 0c4a171 (`_owed()` counted the whole reserve): the four tests. The first two
///         fail on the covered book reading a breach; the third fails on the exact value (the
///         read was the whole overdraw, not its uncovered part) and pins the other side of the
///         clamp: the fix removes the covered part only. The fourth fails on `owed` reading a
///         rounding overdraw above the balance, with stake in the book.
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
    /// Census, pre-registered (measured at a1fc30d): bob is not liquidatable through year 73 (64
    /// horizons, each refused with `Staking__NotLiquidatable` and nothing else), and from year 74
    /// every seizure overdraws (27 horizons). A change that makes the seizure revert, or stop
    /// overdrawing, on any horizon moves a count and turns the test red.
    function test_OVERDRAWREAD_theReadDeficitIsNeverAboveTheRecordedOneAtEveryHorizon() public {
        _book(0);
        uint256 t0 = block.timestamp;
        uint256 overdrawn;
        uint256 refused;
        for (uint256 y = 10; y <= 100; y += 1) {
            uint256 snap = vm.snapshotState();
            vm.warp(t0 + y * 365 days);
            vm.prank(keeper);
            try staking.liquidate(bob) {
                if (staking.stakedOverdraw() > 0) {
                    overdrawn++;
                    assertLe(staking.solvency().deficit, _recordedDeficit(), "read deficit above the recorded one");
                }
            } catch (bytes memory reason) {
                refused++;
                assertEq(bytes4(reason), BlazePhoenixStaking.Staking__NotLiquidatable.selector, "a refusal is a healthy bob");
            }
            vm.revertToState(snap);
        }
        assertEq(refused, 64, "census: bob is healthy on 64 horizons (years 10..73)");
        assertEq(overdrawn, 27, "census: the seizure overdraws on 27 horizons (years 74..100)");
    }

    /// The other side of the clamp. Part of the reserve is moved to the emission funding, which
    /// covers no loss (the conservation identity still holds: one claim becomes another), so the
    /// overdraw is past the reserve. The uncovered part is a loss the attribution will record,
    /// and it still reads.
    /// Forced state: the move is a `vm.store` (`_spendReserveDownTo`). No source path moves the
    /// protocol reserve into the emission funding (`rewardReserve` grows only through
    /// `fundEmission` and the emission settle), so the test reads the formula on a state the
    /// contract does not reach by itself today.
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

    /// A stake arrives while an overdraw is open, so `totalStaked > 0` and `stakedOverdraw > 0`
    /// hold at once. `deposit` closes 90 days before `emissionEnd`, and inside the emission no
    /// book erodes a borrower past her stake (a borrower at the LTV cap needs the index to grow
    /// by 2 WAD; below the kink the curve charges at most 5% a year), so the overdraw a deposit
    /// can meet is the rounding one of `_roundingOverdraw`. The reserve counts net of it
    /// whatever `totalStaked` is: the read is the balance on the covered side, and the
    /// uncovered part on the short side.
    /// Oracle: the token balance.
    /// Gamut: an overdraw of 1 wei and of 2 wei; an arriving stake of 1 wei and of one wei
    /// past the dust (the minimum deposit, withdrawn down to it once its lock lapses), of the
    /// minimum deposit, and of a whole stake.
    function test_OVERDRAWREAD_aStakeArrivingOnAnOpenOverdrawLeavesTheReadOnTheReserve() public {
        uint256[2] memory seeds = [uint256(1), 0];
        uint256[4] memory arriving = [uint256(1), DUST + 1, 1_000e18, STAKE];
        for (uint256 s; s < seeds.length; ++s) {
            uint256 book = vm.snapshotState();
            uint256 overdraw = _roundingOverdraw(seeds[s]);
            assertEq(overdraw, s + 1, "setup: the gamut is an overdraw of 1 wei, then of 2 wei");

            for (uint256 i; i < arriving.length; ++i) {
                uint256 snap = vm.snapshotState();
                vm.prank(alice);
                staking.deposit(arriving[i] < 1_000e18 ? 1_000e18 : arriving[i], 90);
                if (arriving[i] < 1_000e18) {
                    vm.warp(vm.getBlockTimestamp() + 90 days);
                    vm.roll(vm.getBlockNumber() + 11);
                    vm.prank(alice);
                    staking.withdraw(1_000e18 - arriving[i]);
                }
                assertEq(staking.totalStaked(), arriving[i], "setup: the book holds the arriving stake");
                assertEq(staking.stakedOverdraw(), overdraw, "setup: the overdraw persists");
                assertEq(staking.totalBadDebt(), 0, "setup: no loss is recorded");
                uint256 balance = Pot.held(staking);

                // Covered side: owed is the balance, to the wei (the two exact reads carry the test).
                BlazePhoenixStaking.SolvencyReport memory r = staking.solvency();
                assertEq(r.owed, balance, "owed is the balance with stake in the book");
                assertEq(r.deficit, 0, "a covered overdraw reads no deficit with stake in the book");
                // Inside the dust: an overdraw of 1-2 wei is far below CONSERVATION_DUST, so the
                // solvent flag and the refused trip below hold with or without the reserve netting.
                assertTrue(r.solvent, "inside the dust: the report reads solvent with stake in the book");
                vm.prank(address(0xBEEF));
                vm.expectRevert(BlazePhoenixStaking.Staking__NoBreach.selector);
                staking.tripBreaker();

                // Short side: with no reserve left, the whole overdraw reads, and only that.
                _spendReserveDownTo(0);
                r = staking.solvency();
                assertEq(r.owed, balance + overdraw, "the uncovered overdraw reads with stake in the book");
                assertEq(r.deficit, overdraw, "the deficit is the uncovered overdraw");
                vm.revertToState(snap);
            }
            vm.revertToState(book);
        }
    }

    /// The rounding overdraw. Three borrowers are each charged the floor of their own interest
    /// while the book was debited the floor of the whole slice, so `totalStaked` sits a wei or
    /// two under the stakes the positions record. Once all three have repaid and left, the last
    /// exit takes `totalStaked` to zero and the rest is carried in `stakedOverdraw`; no
    /// attribution is left to settle it.
    function _roundingOverdraw(uint256 seed) internal returns (uint256 overdraw) {
        address[3] memory who = [bob, carol, keeper];
        for (uint256 i; i < who.length; ++i) {
            vm.prank(who[i]);
            staking.deposit(STAKE + 1e9 * (i + 1) + seed * 7 + i, 90);
        }
        vm.roll(vm.getBlockNumber() + 11);
        for (uint256 i; i < who.length; ++i) {
            vm.prank(who[i]);
            staking.borrow(1_234_567_891_234_567_891_234 * (i + 1) + seed * 1_000_003 + i * 17);
        }
        vm.roll(vm.getBlockNumber() + 11);
        vm.warp(vm.getBlockTimestamp() + 91 days + seed * 3_601);
        for (uint256 i; i < who.length; ++i) {
            vm.prank(who[i]);
            staking.repay(type(uint256).max);
        }
        vm.roll(vm.getBlockNumber() + 11);

        uint256 recorded;
        for (uint256 i; i < who.length; ++i) recorded += _stakeOf(who[i]);
        uint256 shortBy = recorded - staking.totalStaked();
        for (uint256 i; i < who.length; ++i) {
            uint256 stake = _stakeOf(who[i]);
            vm.prank(who[i]);
            staking.withdraw(stake);
        }
        overdraw = staking.stakedOverdraw();
        assertGt(overdraw, 0, "setup: the last exit overdrew totalStaked");
        assertEq(overdraw, shortBy, "setup: the overdraw is what totalStaked was short of the recorded stakes");
        assertEq(staking.totalStaked(), 0, "setup: every stake left");
        assertEq(staking.totalDebt(), 0, "setup: every debt was repaid");
        assertGe(staking.protocolReserve(), overdraw, "setup: the reserve covers the overdraw");
        assertGe(staking.maxLockDaysAvailable(), 90, "setup: deposit is still available");
    }

    function _stakeOf(address user) internal view returns (uint256 stake) {
        (stake,,,,,,,,,,,,,) = staking.getUserInfo(user);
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
