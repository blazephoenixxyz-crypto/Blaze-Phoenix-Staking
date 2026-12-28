// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "../livetoken/LiveTokenMock.sol";
import {Pot} from "../Pot.sol";

// Four dimensions the suite did not cross: blocks of 0.2 s (five share one timestamp), entries in the
// same block, one depositor against two thousand, and one unit beside the wallet cap. The token caps a
// wallet at 25M, as BZPX does. Expected amounts come from the literals of the programme, not from the
// contract's views.
contract BlocksCrowdAndUnitsTest is Test {
    uint256 internal constant YEAR1 = 23_250_000e18;       // 90M / 8 + 24M / 2, released in the first year
    BlazePhoenixStaking internal s;
    LiveTokenMock internal t;
    address internal constant ADMIN = address(0xA11CE);
    address internal constant TREASURY = address(0x713A5);
    address internal constant A = address(0xA1);
    address internal constant B = address(0xB1);
    address internal constant C = address(0xC1);
    address internal constant D = address(0xD1);

    function setUp() public {
        vm.warp(1_900_000_000); vm.roll(50_000_000);
        t = new LiveTokenMock();
        t.mint(address(this), 1_000_000_000e18);
        t.setExempt(ADMIN, true);
        t.transfer(ADMIN, 135_000_000e18);
        uint256 cap = t.walletCap();
        vm.startPrank(ADMIN);
        s = new BlazePhoenixStaking(address(t), TREASURY, cap);
        t.approve(address(s), type(uint256).max);
        s.fundEmission(135_000_000e18);
        vm.stopPrank();
    }
    function _stake(address who, uint256 a, uint256 d) internal {
        t.transfer(who, a);
        vm.startPrank(who); t.approve(address(s), type(uint256).max); s.deposit(a, d); vm.stopPrank();
    }
    /// `who` enters with the smallest deposit, waits its lock out and leaves all but `keep` wei; what it
    /// earned and took out goes to the admin, so its wallet opens the scenario empty.
    function _leave(address who, uint256 keep) internal {
        _stake(who, 1_000e18, 90);
        _on(90 days, 1_000);
        vm.prank(who); s.withdraw(1_000e18 - keep);
        uint256 out = t.balanceOf(who);
        vm.prank(who); t.transfer(ADMIN, out);
        assertEq(s.totalStaked(), keep, "setup: only the remainder is inside");
        assertEq(t.balanceOf(who), 0, "setup: the wallet is empty");
    }
    function _claim(address who) internal returns (uint256 got) {
        uint256 had = t.balanceOf(who);
        vm.prank(who); s.claimRewards();
        got = t.balanceOf(who) - had;
    }
    function _on(uint256 dt, uint256 blocks) internal {
        uint256 was = vm.getBlockTimestamp();
        vm.warp(was + dt); vm.roll(vm.getBlockNumber() + blocks);
        assertEq(vm.getBlockTimestamp(), was + dt, "setup: the clock moved");
    }

    // ── blocks of 0.2 s ─────────────────────────────────────────────────────────────────────────
    /// Ten blocks are two seconds here. The guard counts blocks: the tenth is refused, the eleventh is not.
    function test_AtFiveBlocksASecond_TheTenthBlockIsRefusedAndTheEleventhSettles() public {
        _stake(A, 1_000e18, 90);
        _on(2, 10);
        vm.expectRevert(BlazePhoenixStaking.Staking__FlashLoanProtection.selector);
        vm.prank(A); s.claimPureYield();
        vm.expectRevert(BlazePhoenixStaking.Staking__FlashLoanProtection.selector);
        vm.prank(A); s.lock(120);
        _on(0, 1);                                                  // the same second
        vm.prank(A); s.claimPureYield();
        vm.prank(A); s.lock(120);
        (, uint256 un,,) = s.lockInfoOf(A);
        assertEq(un, vm.getBlockTimestamp() + 120 days, "the lock was taken");
    }
    /// Five blocks with one timestamp release one second once, whatever door is used in each.
    function test_BlocksThatShareATimestamp_ReleaseTheSecondOnce() public {
        _stake(A, 1_000_000e18, 90); _stake(B, 1_000_000e18, 90);
        uint256 got;
        for (uint256 sec; sec < 60; ++sec) {
            for (uint256 b; b < 5; ++b) { got += _claim(A); vm.roll(vm.getBlockNumber() + 1); }
            _on(1, 0);
        }
        got += _claim(A);
        uint256 half = YEAR1 * 60 / 365 days / 2;
        assertLe(got, half, "three hundred claims took more than half of the minute");
        // the index is floored once a second, and a floor costs a weight of w at most w / 1e18 wei
        assertApproxEqAbs(got, half, 61 * 2e6, "and no less than the floors of sixty seconds");
        assertApproxEqAbs(_claim(B), got, 61 * 2, "one claim is worth the same as three hundred");
    }

    // ── entries in one block ────────────────────────────────────────────────────────────────────
    /// Four entries in one block, after a first staker has left through the hatch: the index is above zero,
    /// and what it forfeited stays inside, so an overpayment would not trip the guard of the contract.
    /// the order pays nobody, and an entry split in two earns what a whole one earns.
    function testFuzz_InOneBlock_TheOrderAndTheSplitOfEntriesPayNothing(uint256 a, uint256 cut, uint32 dt) public {
        a = bound(a, 2_000e18, 15_000_000e18); cut = bound(cut, 1_000e18, a - 1_000e18); dt = uint32(bound(dt, 1, 90 days));
        _stake(D, 15_000_000e18, 90);
        _on(90 days, 90 days * 5);
        vm.startPrank(ADMIN); s.grantRole(keccak256("GUARDIAN_ROLE"), ADMIN); s.declareEmergency(); vm.stopPrank();
        vm.prank(D); s.emergencyWithdraw();
        vm.startPrank(ADMIN); s.cancelEmergency(); if (s.paused()) s.unpause(); vm.stopPrank();
        assertGt(s.totalRewardDistributed() - s.totalRewardsPaid(), 5_000_000e18, "setup: somebody else's credit is inside");
        assertGt(s.accRewardPerShare(), 0, "setup: the index has moved before they enter");
        assertEq(s.totalStaked(), 0, "setup: nobody is inside when they enter");
        _stake(A, cut, 90); _stake(B, a, 90); _stake(A, a - cut, 90); _stake(C, a, 90);
        assertEq(_claim(A) + _claim(B) + _claim(C), 0, "in the block of the entry there is nothing to take");
        _on(dt, uint256(dt) * 5);
        // a claim also settles others whose lock has just ended: what each has is read from its wallet
        _claim(A); _claim(B); _claim(C);
        uint256 x = t.balanceOf(A); uint256 y = t.balanceOf(B); uint256 z = t.balanceOf(C);
        uint256 all = YEAR1 * dt / 365 days;
        assertApproxEqAbs(x, y, 1, "split and whole"); assertApproxEqAbs(y, z, 1, "second and last");
        assertLe(x + y + z, all, "together, never above the release");
        assertApproxEqAbs(y, all / 3, uint256(dt) + 2 * (a / 1e18) + 2, "each has its third of the literal release");
    }

    // ── one and two thousand ────────────────────────────────────────────────────────────────────
    /// Alone, one unit over the full weight takes the whole year; one wei takes its part of it.
    function test_ASingleDepositor_TakesTheWholeYearAtFullWeight() public {
        _stake(A, 1_000e18, 365);
        _on(365 days, 365 days * 5);
        uint256 got = _claim(A);
        assertLe(got, YEAR1, "never above the release"); assertApproxEqAbs(got, YEAR1, 1e10, "the whole of it");
    }
    /// Everybody of a crowd of `n` enters, takes its part after ninety days and leaves. Returns the dearest claim
    /// of the first twenty, the last twenty and one in sixteen of the rest: only those are metered, or two
    /// thousand positions would not fit in the gas limit of the runner.
    function _crowd(uint256 n) internal returns (uint256 worst) {
        uint256 sum;
        vm.pauseGasMetering();
        for (uint256 i; i < n; ++i) _stake(_w(i), 10_000e18, 90);
        assertEq(s.activeLockerCount(), n, "setup: the positions are open"); assertEq(s.totalStaked(), n * 10_000e18, "setup: the stake is in");
        _on(90 days, 90 days * 5);
        uint256 part = YEAR1 * 90 / 365 / n;
        for (uint256 i; i < n; ++i) {
            address w = _w(i);
            bool read = i < 20 || i + 20 >= n || i % 16 == 0;
            if (read) vm.resumeGasMetering();
            vm.prank(w); uint256 g = gasleft(); s.claimRewards(); g -= gasleft();
            if (read) vm.pauseGasMetering();
            uint256 got = t.balanceOf(w);          // paid by its own claim, or by an earlier one that ended its lock
            if (g > worst) worst = g;
            assertLe(got, part, "above its part"); assertApproxEqAbs(got, part, 1e12, "its part");
            sum += got;
            vm.prank(w); s.withdraw(10_000e18);
            assertEq(t.balanceOf(w), 10_000e18 + got, "the principal, to the wei");
        }
        assertLe(sum, YEAR1 * 90 / 365, "together, never above the release");
        assertEq(s.totalStaked(), 0, "nobody is left inside");
        vm.resumeGasMetering();
        assertGt(worst, 21_000, "setup: the claims were metered");
    }
    function test_TwoThousandDepositors_EachTakeTheirPart_AndNobodyPaysForTheSizeOfTheCrowd() public {
        uint256 id = vm.snapshotState();
        uint256 few = _crowd(20);
        vm.revertToState(id);
        uint256 many = _crowd(2_000);
        console2.log("dearest claim among 20 and among 2000", few, many);
        assertLe(many, few * 3 / 2, "a claim costs more because others are inside");
    }
    function _w(uint256 i) internal pure returns (address) { return address(uint160(0x100000 + i)); }

    // ── one unit beside the cap ─────────────────────────────────────────────────────────────────
    /// One wei beside fifteen million: it is what an exit left, it locks again, it owes nothing, it leaves
    /// as one wei. The last deposit under the cap is refused with one wei more and lands without it.
    function test_OneWeiBesideTheWalletCap_BothLeaveWhole() public {
        _leave(B, 1);
        _stake(A, 14_999_000e18, 90);
        vm.prank(B); s.lock(90);
        t.transfer(A, 1_000e18 + 1);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        vm.prank(A); s.deposit(1_000e18 + 1, 90);
        vm.prank(A); s.deposit(1_000e18, 90);
        assertEq(s.totalStaked(), 15_000_000e18 + 1, "the cap is reached to the wei, beside one wei");
        vm.expectRevert(BlazePhoenixStaking.Staking__LTVExceeded.selector);
        vm.prank(B); s.borrow(1_000e18);
        _on(90 days - 1, 1_000);
        vm.expectRevert(BlazePhoenixStaking.Staking__StillLocked.selector);
        vm.prank(B); s.withdraw(1);
        _on(1, 5);
        assertEq(_claim(B), 0, "a wei of weight earns under one wei beside fifteen million");
        _claim(A);
        uint256 got = t.balanceOf(A) - 1;          // its own claim, or the one before it, which ended its lock
        assertLe(got, YEAR1 * 90 / 365, "never above the release");
        assertApproxEqAbs(got, YEAR1 * 90 / 365, 1e9, "the whole of it");
        vm.expectRevert(BlazePhoenixStaking.Staking__InsufficientStake.selector);
        vm.prank(B); s.withdraw(2);
        vm.prank(B); s.withdraw(1);
        vm.prank(A); s.withdraw(15_000_000e18);
        assertEq(t.balanceOf(B), 1, "one wei back"); assertEq(t.balanceOf(A), 15_000_000e18 + 1 + got, "fifteen million back");
        assertEq(s.totalStaked(), 0, "nobody is left inside");
    }
    /// The name is from when a loan could be one wei on two wei of stake. The smallest loan is 1,000 tokens
    /// now, on the 2,000 that allow it: one wei more is refused, and so is the same loan on one wei less of
    /// stake. Two wei of stake with a debt cannot be reached: a loan needs 2,000 of stake, a stake does not
    /// leave while it owes, and the interest of a debt repaid down to a wei takes nothing from it. The
    /// smallest DEBT is still one wei, what a repayment leaves: the interest of ninety days on it rounds to
    /// nothing, and the position is repaid and leaves.
    function test_TheSmallestLoan_IsOneWeiOnTwoWeiOfStake() public {
        _leave(D, 1);
        _stake(A, 15_000_000e18, 90); _stake(B, 2_000e18, 90);
        _stake(C, 2_000e18 - 1, 90);
        vm.expectRevert(BlazePhoenixStaking.Staking__LTVExceeded.selector);
        vm.prank(C); s.borrow(1_000e18);
        vm.expectRevert(BlazePhoenixStaking.Staking__LTVExceeded.selector);
        vm.prank(B); s.borrow(1_000e18 + 1);
        vm.expectRevert(BlazePhoenixStaking.Staking__BelowMinimum.selector);
        vm.prank(B); s.borrow(1_000e18 - 1);
        vm.prank(B); (bool lent, ) = address(s).call(abi.encodeCall(BlazePhoenixStaking.borrow, (1_000e18)));
        assertTrue(lent, "the smallest loan is lent");
        vm.expectRevert(BlazePhoenixStaking.Staking__LTVExceeded.selector);
        vm.prank(B); s.borrow(1_000e18);
        vm.prank(B); s.repay(1_000e18 - 1);
        assertEq(s.totalDebt(), 1, "setup: one wei is owed");
        _on(90 days, 1_000);
        vm.prank(B); t.approve(address(s), type(uint256).max);
        vm.prank(B); s.repay(type(uint256).max);
        vm.roll(vm.getBlockNumber() + 11);
        (uint256 st, uint256 debt,,,,,,,,,,,,) = s.getUserInfo(B);
        assertEq(debt, 0, "repaid"); assertEq(st, 2_000e18, "ninety days of interest on one wei round to nothing");
        vm.prank(B); s.withdraw(2_000e18);
        assertEq(Pot.book(s), s.backing(), "the cells are the backing");
    }
}
