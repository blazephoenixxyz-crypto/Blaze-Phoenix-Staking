// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {Pot} from "../Pot.sol";

/// @notice WRITEOFF-CREDIT. The `syncEquity` write-off closes an underwater position the way a
///         liquidation does: a credit the position already carries (emission deferred while it was
///         healthy, EMIS-DEFER) stays owed to it and is paid by its first settle once the loss is
///         covered. Only the owner's own `emergencyWithdraw` forfeits that credit.
///
///         Why the two doors differ, measured here rather than argued:
///         1. The forfeit frees nothing. A deferred credit sits in `totalRewardDistributed -
///            totalRewardsPaid`, which neither door moves, so `owed()` and `backing()` read the
///            same after the exit and after the write-off. What the forfeit changes is only that
///            no position can claim those tokens any more.
///         2. The write-off is permissionless. Deleting the credit there would let any caller
///            destroy what a third party is owed, with no gain to anyone else.
///         3. Syncing yourself earns nothing over being synced by a stranger.
///
///         This is a pin of the existing design, not a regression test: green at 0c4a171. Its
///         mutant is "the write-off also deletes `_rewardDeferred[user_]`".
///
///         Oracle: the public getters of the book (owed, backing, totalStaked, totalDebt,
///         totalBadDebt, protocolReserve, rewardReserve, totalRewardDistributed, totalRewardsPaid),
///         the published quote `pendingRewards`, token balances, and the owner's own exit as a
///         second path.
contract WriteOffKeepsDeferredCreditTest is Base {
    uint256 internal constant DUST = 1e10;   // CONSERVATION_DUST (private in src)
    address internal dave = address(0xD4);
    address internal constant SINK = address(0x5114C);

    uint256 internal creditDave;   // dave's credit, read right after the settle that deferred it

    // ── fixture (the EMIS-DEFER book) ────────────────────────────────────────────────────────
    /// @dev Emission funded; alice a pure staker; carol, bob and dave borrow. Thirty days in, bob
    ///      and dave settle while the pot reads short (drained and restored around the two
    ///      repays), so each carries its window as a deferred credit. The book then sits untouched
    ///      for `yrs` years and the guardian declares an emergency.
    function _emergencyBookWithCredit(uint256 yrs) internal {
        _fund(dave);
        vm.prank(admin); staking.fundEmission(2_000_000e18);
        vm.prank(alice); staking.deposit(20_000e18, 90);
        vm.prank(carol); staking.deposit(10_000e18, 365);
        vm.prank(bob);   staking.deposit(10_000e18, 90);
        vm.prank(dave);  staking.deposit(10_000e18, 90);
        vm.roll(block.number + 11);
        vm.prank(carol); staking.borrow(4_000e18);
        vm.prank(bob);   staking.borrow(5_000e18);
        vm.prank(dave);  staking.borrow(5_000e18);
        uint256 t0 = block.timestamp;

        vm.warp(t0 + 30 days);
        vm.prank(admin);  staking.grantRole(keccak256("GUARDIAN_ROLE"), keeper);
        vm.prank(keeper); staking.pause();
        uint256 pot = Pot.held(staking);
        Pot.loseTo(staking, pot, SINK);
        vm.prank(bob);  staking.repay(10e18);
        vm.prank(dave); staking.repay(10e18);
        address cell = Pot.cell(staking);
        vm.prank(SINK); token.transfer(cell, pot);
        vm.prank(admin); staking.unpause();
        creditDave = staking.pendingRewards(dave);
        assertGt(creditDave, DUST, "setup: dave carries a deferred credit");

        vm.warp(t0 + 100 days + yrs * 365 days);
        vm.roll(block.number + 30);
        vm.prank(keeper); staking.declareEmergency();
        // Everyone but dave is brought up to date first, so the two doors are compared on dave alone.
        staking.syncEquity(alice);
        staking.syncEquity(carol);
        staking.syncEquity(bob);
    }

    function _book() internal view returns (uint256[9] memory b) {
        b = [staking.totalStaked(), staking.totalDebt(), staking.totalBadDebt(), staking.protocolReserve(),
            staking.rewardReserve(), staking.owed(), staking.backing(),
            staking.totalRewardDistributed(), staking.totalRewardsPaid()];
    }

    function _pos(address who) internal view returns (uint256 staked, uint256 debt) {
        (staked, debt,,,,,,,,,,,,) = staking.getUserInfo(who);
    }

    function _assertWrittenOff(address who) internal view {
        (uint256 s, uint256 d) = _pos(who);
        assertEq(s, 0, "setup: stake left, the write-off did not run");
        assertEq(d, 0, "setup: debt left, the write-off did not run");
        assertFalse(staking.isTrackedBorrower(who), "setup: still a registered borrower");
    }

    /// @dev Cover every recorded loss and lift the emergency.
    function _recapitaliseAndCancel() internal {
        if (staking.totalBadDebt() > 0) { vm.prank(keeper); staking.absorbBadDebt(type(uint256).max); }
        vm.prank(admin); staking.cancelEmergency();
        assertFalse(staking.emergencyMode(), "setup: emergency not cancelled");
        assertTrue(staking.isSolvent(), "setup: the loss is covered");
    }

    // ── the pin ──────────────────────────────────────────────────────────────────────────────
    /// @notice A stranger's write-off leaves the credit exactly where it was, and the published
    ///         quote keeps showing it.
    function test_WRITEOFFCREDIT_thirdPartyWriteOffKeepsTheCredit() public {
        _emergencyBookWithCredit(60);
        uint256 b0 = token.balanceOf(dave);
        vm.prank(keeper); staking.syncEquity(dave);
        _assertWrittenOff(dave);
        assertEq(staking.pendingRewards(dave), creditDave, "the write-off moved a third party's credit");
        assertEq(token.balanceOf(dave), b0, "the write-off paid in an emergency");
    }

    /// @notice The closed position is paid its credit, quote == execution, by its first claim once
    ///         the loss is covered and the emergency lifted; the payment moves `owed()` and
    ///         `backing()` by the same amount and the book stays solvent.
    function test_WRITEOFFCREDIT_creditIsPaidOnceTheLossIsCovered() public {
        _emergencyBookWithCredit(60);
        staking.syncEquity(dave);
        _assertWrittenOff(dave);
        _recapitaliseAndCancel();
        uint256 quote = staking.pendingRewards(dave);
        assertEq(quote, creditDave, "the quote lost the credit across the cancel");
        uint256 b0 = token.balanceOf(dave);
        uint256 owed0 = staking.owed();
        uint256 backing0 = staking.backing();
        vm.prank(dave); staking.claimRewards();
        assertEq(token.balanceOf(dave) - b0, quote, "claim pays exactly the published quote");
        assertEq(staking.pendingRewards(dave), 0, "nothing left credited");
        assertEq(owed0 - staking.owed(), quote, "owed() moved by something other than the credit");
        assertEq(backing0 - staking.backing(), quote, "backing() moved by something other than the credit");
        assertTrue(staking.isSolvent(), "paying the credit left the book short");
        // Paid once.
        uint256 b1 = token.balanceOf(dave);
        vm.prank(dave); staking.claimRewards();
        assertEq(token.balanceOf(dave), b1, "the credit was paid twice");
    }

    /// @notice Second path, the owner's own exit. Both doors leave the same book, `owed()`
    ///         included: the exit's forfeit releases nothing to anybody. The one difference is who
    ///         can still claim the credit: the written-off position can, the exited one cannot.
    function test_WRITEOFFCREDIT_ownExitForfeitsAndFreesNothing() public {
        _emergencyBookWithCredit(60);
        uint256 snap = vm.snapshotState();

        vm.prank(dave); staking.emergencyWithdraw();
        uint256[9] memory exitBook = _book();
        assertEq(staking.pendingRewards(dave), 0, "the exit kept a credit it documents as forfeited");
        _recapitaliseAndCancel();
        uint256 exitOwedEnd = staking.owed();
        uint256 exitBackingEnd = staking.backing();

        vm.revertToState(snap);
        staking.syncEquity(dave);
        _assertWrittenOff(dave);
        uint256[9] memory syncBook = _book();
        for (uint256 i = 0; i < 9; i++) assertEq(syncBook[i], exitBook[i], "write-off and own exit leave different books");
        assertEq(staking.pendingRewards(dave), creditDave, "the write-off dropped the credit");
        _recapitaliseAndCancel();
        vm.prank(dave); staking.claimRewards();

        // After the exit the forfeited credit is still counted in owed() and still held, with no
        // position to claim it; after the write-off it has been paid to the position that earned it.
        assertEq(exitOwedEnd - staking.owed(), creditDave, "the forfeit lowered owed()");
        assertEq(exitBackingEnd - staking.backing(), creditDave, "the forfeited tokens left the contract");
    }

    /// @notice The borrower syncing herself gets exactly what a stranger's sync leaves her: the
    ///         credit she already had, and the same book.
    function test_WRITEOFFCREDIT_selfSyncEqualsThirdPartySync() public {
        _emergencyBookWithCredit(60);
        uint256 snap = vm.snapshotState();
        vm.prank(dave); staking.syncEquity(dave);
        uint256[9] memory selfBook = _book();
        uint256 selfQuote = staking.pendingRewards(dave);
        uint256 selfBal = token.balanceOf(dave);
        vm.revertToState(snap);
        vm.prank(keeper); staking.syncEquity(dave);
        uint256[9] memory otherBook = _book();
        for (uint256 i = 0; i < 9; i++) assertEq(selfBook[i], otherBook[i], "the caller of the sync changed the book");
        assertEq(selfQuote, staking.pendingRewards(dave), "the caller of the sync changed the credit");
        assertEq(selfQuote, creditDave, "the self-sync changed the credit");
        assertEq(selfBal, token.balanceOf(dave), "the caller of the sync changed a balance");
    }

    /// @notice A second sync of the closed position neither moves the credit nor the book.
    function test_WRITEOFFCREDIT_secondSyncIsHarmless() public {
        _emergencyBookWithCredit(60);
        staking.syncEquity(dave);
        uint256[9] memory b = _book();
        staking.syncEquity(dave);
        uint256[9] memory b2 = _book();
        for (uint256 i = 0; i < 9; i++) assertEq(b2[i], b[i], "the second sync moved the book");
        assertEq(staking.pendingRewards(dave), creditDave, "the second sync moved the credit");
    }

    /// @notice Any dormancy that leaves dave's stake at or below his debt: the write-off keeps the
    ///         credit to the wei, the own exit forfeits it, and both leave the same book.
    function testFuzz_WRITEOFFCREDIT_anyDormancy(uint256 yrs) public {
        yrs = bound(yrs, 1, 150);
        _emergencyBookWithCredit(yrs);
        uint256 snap = vm.snapshotState();
        staking.syncEquity(dave);
        (uint256 s, uint256 d) = _pos(dave);
        if (d != 0) {
            // Above water: only re-checkpointed, the position and its credit stay.
            assertGt(s, d, "a position at or below water was not written off");
            assertGe(staking.pendingRewards(dave), creditDave, "the checkpoint dropped the credit");
            return;
        }
        _assertWrittenOff(dave);
        uint256[9] memory syncBook = _book();
        assertEq(staking.pendingRewards(dave), creditDave, "the write-off moved the credit");
        vm.revertToState(snap);
        vm.prank(dave); staking.emergencyWithdraw();
        uint256[9] memory exitBook = _book();
        for (uint256 i = 0; i < 9; i++) assertEq(syncBook[i], exitBook[i], "write-off and own exit leave different books");
        assertEq(staking.pendingRewards(dave), 0, "the exit kept the credit");
    }
}
