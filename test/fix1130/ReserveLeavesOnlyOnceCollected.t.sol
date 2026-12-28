// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";

/// @notice RESERVE-COLLECTED. `withdrawReserve` pays revenue that a position has already paid,
///         never revenue that is only modelled. The interest slice lands in `protocolReserve` when
///         the book is debited, before any position is charged; that part,
///         U = totalInterestAccruedGlobal - _interestAttributed, is what the reserve covers when the
///         position cannot pay it. The withdrawable amount is therefore `protocolReserve - U`,
///         floored at 0 (a clamp, never a new revert).
///         Oracle: a control run of the same book from a `vm.snapshotState`, where the admin does
///         not withdraw, and public views read before and after (never the clamp itself).
///         Red at 5424451: the withdrawal ahead of the booking raised `totalBadDebt` by the
///         amount withdrawn.
contract ReserveLeavesOnlyOnceCollectedTest is Base {
    uint256 internal constant DUST = 1e10;

    function _staked(address u) internal view returns (uint256 s) {
        (s, , , , , , , , , , , , , ) = staking.getUserInfo(u);
    }

    /// @dev The clock is carried in storage: under via_ir `block.timestamp` is cached, so a second
    ///      `vm.warp(block.timestamp + x)` in the same test would not move it.
    uint256 internal _t;

    function _advance(uint256 dt, uint256 blocks) internal {
        if (_t == 0) _t = block.timestamp;
        _t += dt;
        vm.warp(_t);
        vm.roll(block.number + blocks);
    }

    function _withdrawMax() internal returns (uint256 paid) {
        uint256 t0 = token.balanceOf(treasury);
        vm.prank(admin);
        staking.withdrawReserve(type(uint256).max);
        paid = token.balanceOf(treasury) - t0;
    }

    /// @dev Books every borrower: liquidation where it is open, else the borrower's own touch.
    function _bookAll(address[] memory ws) internal {
        for (uint256 i = 0; i < ws.length; i++) {
            vm.prank(keeper);
            try staking.liquidate(ws[i]) {} catch {
                vm.prank(ws[i]);
                try staking.claimRewards() {} catch {}
            }
        }
    }

    function _borrowerBook() internal {
        vm.prank(bob);
        staking.deposit(2_000e18, 90);
        vm.prank(alice);
        staking.deposit(2_000e18, 90);
        vm.roll(block.number + 11);
        vm.prank(alice);
        staking.borrow(1_000e18);
    }

    function test_ReserveWithdrawnBeforeTheLossIsBookedNeverRaisesBadDebt() public {
        _borrowerBook();
        _advance(100 * 365 days, 100);
        uint256 snap = vm.snapshotState();

        uint256 paidA = _withdrawMax();
        vm.prank(keeper);
        staking.liquidate(alice);
        uint256 badA = staking.totalBadDebt();

        vm.revertToState(snap);
        vm.prank(keeper);
        staking.liquidate(alice);
        uint256 badB = staking.totalBadDebt();

        assertEq(badA, badB, "the withdrawal ahead of the booking raised the bad debt");
        assertEq(paidA, 0, "the reserve paid revenue no position had paid");
    }

    function test_AFreshBookPaysTheWholeReserve() public {
        _borrowerBook();
        _advance(365 days, 30);
        vm.prank(alice);
        staking.claimRewards(); // alice is charged: nothing is left unattributed in this block
        uint256 r = staking.protocolReserve();
        assertGt(r, 0, "setup: the reserve holds collected revenue");
        uint256 paid = _withdrawMax();
        assertApproxEqAbs(paid, r, DUST, "a fresh book pays the whole reserve");
    }

    /// @dev A year of collected revenue first (R1 > 0, U ~ 0), then a day nobody is charged for.
    ///      Holdback = the window that just elapsed: paid = max(0, R_pre - (G - G0)), R_pre being the
    ///      reserve after the accrual of the withdrawing call.
    function test_TheHoldbackCountsTheWindowThatJustElapsed() public {
        _borrowerBook();
        _advance(365 days, 30);
        vm.prank(alice);
        staking.claimRewards();
        uint256 r1 = staking.protocolReserve();
        uint256 g0 = staking.totalInterestAccruedGlobal();
        assertGt(r1, 0, "setup: collected revenue in the reserve");

        _advance(1 days, 30);
        uint256 paid = _withdrawMax();
        uint256 rPre = staking.protocolReserve() + paid;
        uint256 u = staking.totalInterestAccruedGlobal() - g0;
        assertGt(u, 0, "setup: a window was debited and not charged");
        assertApproxEqAbs(paid, rPre > u ? rPre - u : 0, DUST, "the holdback is the uncharged window");
        assertGt(paid, 0, "setup: the collected part is above the holdback");
        assertLt(paid, r1, "the reserve paid the elapsed window's modelled revenue");
    }

    /// @dev Twelve borrowers, more than one maintenance sweep reaches (MAINT_MAX_SCAN + the caller):
    ///      a touch in the block of the withdrawal charges the caller and the swept ones, and at least
    ///      one stays stale. With two borrowers the sweep charges both and the holdback is 0, so the
    ///      book needs more borrowers than a sweep reaches. Oracle: U = (G - G0) minus what the
    ///      positions paid, read from their stake, never from the clamp.
    function test_TwelveBorrowersOneSweep_HoldbackIsTheUnchargedInterest() public {
        uint256 n = 12;
        vm.prank(bob);
        staking.deposit(4_000e18, 90);
        address[] memory ws = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            ws[i] = address(uint160(0xB0B000 + i));
            _fund(ws[i]);
            vm.prank(ws[i]);
            staking.deposit(4_000e18, 730);
        }
        vm.roll(block.number + 11);
        for (uint256 i = 0; i < n; i++) {
            vm.prank(ws[i]);
            staking.borrow(1_200e18);
        }
        _advance(365 days, 30);
        for (uint256 i = 0; i < n; i++) {
            vm.prank(ws[i]);
            staking.claimRewards(); // every borrower is charged in this block
        }
        uint256 g0 = staking.totalInterestAccruedGlobal();
        uint256[] memory s0 = new uint256[](n);
        for (uint256 i = 0; i < n; i++) s0[i] = _staked(ws[i]);

        _advance(1 days, 30);
        vm.prank(ws[0]);
        staking.claimRewards(); // the caller and the swept borrowers are charged, the rest are not
        uint256 paid = _withdrawMax();
        uint256 rPre = staking.protocolReserve() + paid;
        uint256 charged;
        for (uint256 i = 0; i < n; i++) charged += s0[i] - _staked(ws[i]);
        uint256 u = (staking.totalInterestAccruedGlobal() - g0) - charged;
        assertGt(u, 0, "setup: a borrower the sweep did not reach is uncharged");
        assertApproxEqAbs(paid, rPre > u ? rPre - u : 0, DUST, "holdback = the uncharged interest");
    }

    function testFuzz_WithdrawThenBookEqualsBookAlone(uint256 warp, uint256 borrowPct, uint256 n, uint256 askPct)
        public
    {
        warp = bound(warp, 1 days, 120 * 365 days);
        borrowPct = bound(borrowPct, 1, 50); // of 100,000: the smallest loan is the 1,000 minimum
        n = bound(n, 1, 12);
        askPct = bound(askPct, 0, 100); // 0: 1 wei, 100: everything, else askPct hundred tokens
        vm.prank(bob);
        staking.deposit(100_000e18, 90);
        address[] memory ws = new address[](n);
        for (uint256 i = 0; i < n; i++) {
            ws[i] = address(uint160(0xB0B000 + i));
            _fund(ws[i]);
            vm.prank(ws[i]);
            staking.deposit(100_000e18, 90);
        }
        vm.roll(block.number + 11);
        for (uint256 i = 0; i < n; i++) {
            vm.prank(ws[i]);
            staking.borrow(100_000e18 * borrowPct / 100);
        }
        _advance(warp, 100);
        uint256 snap = vm.snapshotState();

        // No touch before the withdrawal: any user call runs the maintenance sweep and books the
        // loss, which is the world the admin call must not get ahead of.
        uint256 ask = askPct == 0 ? 1 : askPct == 100 ? type(uint256).max : askPct * 100e18;
        vm.prank(admin);
        try staking.withdrawReserve(ask) {} catch (bytes memory err) {
            // a book already in breach refuses the withdrawal: then world A is world B
            assertEq(bytes4(err), BlazePhoenixStaking.Staking__InvariantBreached.selector, "only the breach refuses");
        }
        _bookAll(ws);
        uint256 badA = staking.totalBadDebt();
        bool solventA = staking.solvency().solvent;

        vm.revertToState(snap);
        _bookAll(ws);
        assertLe(badA, staking.totalBadDebt() + DUST, "withdraw-then-book raised the bad debt");
        assertEq(solventA, staking.solvency().solvent, "withdraw-then-book changed the solvency read");
    }
}
