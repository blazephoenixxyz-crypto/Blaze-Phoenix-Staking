// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {stdStorage, StdStorage} from "forge-std/Test.sol";

/// Opens a net debt of any size in one transaction, and tries to leave in the block it entered.
contract OneTransaction {
    function enter(BlazePhoenixStaking s, address t, uint256 a, uint256 d) external {
        (bool ok, ) = t.call(abi.encodeWithSignature("approve(address,uint256)", address(s), type(uint256).max)); require(ok);
        s.deposit(a, d);
    }
    function borrowAndRepay(BlazePhoenixStaking s, uint256 out, uint256 back) external { s.borrow(out); s.repay(back); }
    function depositAndLeave(BlazePhoenixStaking s, uint256 a) external { s.deposit(a, 90); s.withdraw(a); }
}

/// @notice The minimum of 1,000 BZPX on `deposit` and `borrow`, seen from the side of whoever wants it to trap,
///         block or push somebody. MinimumActionAmount.t.sol pins where the minimum is; this file pins what it
///         cannot be used for. Time is read through the cheatcodes: under via_ir a TIMESTAMP read before a warp
///         may be reused after it.
contract MinimumActionAttackTest is Base {
    using stdStorage for StdStorage;
    uint256 internal constant MIN = 1_000e18;
    uint256 internal constant WALLET_CAP = 15_000_000e18;

    function setUp() public override {
        super.setUp();
        vm.prank(admin); staking.fundEmission(135_000_000e18);
    }

    // ── nobody is trapped ───────────────────────────────────────────────────────────────

    /// A top-up below the minimum is refused, and the same BZPX paid into the debt cure at least as much:
    /// (d - x) / s <= d / (s + x) for every x while d <= s.
    function testFuzz_TheAmountATopUpRefusesCuresMoreAsARepay(uint256 st, uint256 d, uint256 age, uint256 x) public {
        st = bound(st, 2_000e18, WALLET_CAP - MIN);
        x = bound(x, 1, MIN - 1);
        _open(alice, st, bound(d, MIN, st / 2));
        _forward(bound(age, 0, 8 * 365 days - 91 days)); _touch();
        (uint256 s0, uint256 d0) = _position(alice);
        uint256 asStake = (s0 + x - d0) * 1e18 / (s0 + x);
        vm.prank(alice); vm.expectRevert(BlazePhoenixStaking.Staking__BelowMinimum.selector); staking.deposit(x, 90);
        vm.prank(alice); staking.repay(x);
        assertGe(staking.healthFactor(alice), asStake, "repay cures at least as much as the refused top-up");
    }

    /// Interest alone takes a position to the liquidation line years after `deposit` has closed for every amount, and
    /// there the debtor cures itself with less than the minimum.
    function test_AtTheLiquidationLineTheDoorIsRepayAndItTakesLessThanTheMinimum() public {
        _open(alice, 2_000e18, 1_000e18);
        (uint256 st, uint256 d) = _position(alice);
        while (staking.daysToLiquidation(alice) > 40) { _forward(30 days); _touch(); }
        while (d * 100 < st * 95) { _forward(1 days); vm.prank(alice); staking.claimRewards(); (st, d) = _position(alice); }
        assertGt(vm.getBlockTimestamp(), staking.emissionEnd(), "the risk comes after the programme");
        vm.prank(alice); vm.expectRevert(BlazePhoenixStaking.Staking__EmissionEnded.selector); staking.deposit(MIN, 90);
        uint256 cure = d - (st * 95 - 1) / 100;                  // the least repay that leaves d * 100 < st * 95
        assertLt(cure, MIN);
        uint256 id = vm.snapshotState();
        vm.prank(alice); staking.repay(cure - 1);
        vm.prank(keeper); staking.liquidate(alice);              // control: one wei less does not cure
        vm.revertToStateAndDelete(id);
        vm.prank(alice); staking.repay(cure);
        vm.prank(keeper); vm.expectRevert(BlazePhoenixStaking.Staking__NotLiquidatable.selector); staking.liquidate(alice);
    }

    // ── nobody is blocked ───────────────────────────────────────────────────────────────

    /// The worst book there can be: every BZPX staked belongs to one borrower at the maximum. On the last day a
    /// deposit is taken the aggregate room is still thousands of minimums, so the minimum never binds through it.
    function test_OnTheLastDepositDayTheWorstBookStillLendsThousandsOfMinimums() public {
        _open(alice, WALLET_CAP, WALLET_CAP / 2);
        uint256 last = staking.emissionEnd() - 90 days;
        while (vm.getBlockTimestamp() + 30 days < last) { _forward(30 days); _touch(); }
        vm.warp(last); _touch();
        (uint256 st, uint256 d) = _position(alice);
        assertLt(d * 10_000 / st, 5_900, "the debt is below 59% of the stake");
        assertGt(staking.totalStaked() * 3 / 4 - staking.totalDebt(), 2_000 * MIN, "and the room above two thousand minimums");
        assertGt(staking.daysToLiquidation(alice), 6_000);
        vm.prank(bob); staking.deposit(2_000e18, 90);            // the last deposit of the programme
        assertEq(staking.maxBorrowOf(bob), MIN);
        vm.prank(bob); staking.borrow(MIN);
    }

    /// Any crowd of borrowers at the maximum, of any age inside the programme: a newcomer borrows half of its stake.
    function testFuzz_NoCrowdOfBorrowersDeniesANewcomer(uint256 seed, uint256 age, uint256 v) public {
        for (uint256 i; i < 1 + seed % 6; ++i) {
            address u = address(uint160(0xE000 + i));
            uint256 a = bound(uint256(keccak256(abi.encode(seed, i))), 2_000e18, WALLET_CAP);
            token.mint(u, a); vm.prank(u); token.approve(address(staking), a);
            _open(u, a, a / 2);
        }
        age = bound(age, 0, 8 * 365 days - 90 days);
        for (uint256 k; k < 8; ++k) { _forward(age / 8); _touch(); }
        v = bound(v, 2_000e18, WALLET_CAP);
        vm.prank(bob); staking.deposit(v, 90);
        assertEq(staking.maxBorrowOf(bob), v / 2, "its own half, not the aggregate room");
        vm.prank(bob); staking.borrow(v / 2);
    }

    /// The view floors stake * 75%, the action floors debt / stake, so the action takes up to totalStaked / WAD - 1 wei
    /// more than the view. One wei below the minimum the view publishes 0 while a borrow of the minimum settles: it
    /// errs low, and the book ends at the cap. The room is written with vm.store: no path of the programme reaches it.
    function test_ARoomOneWeiBelowTheMinimumReadsZeroAndTheMinimumStillSettles() public {
        for (uint256 i; i < 7; ++i) {
            address u = address(uint160(0xF000 + i)); token.mint(u, WALLET_CAP);
            vm.startPrank(u); token.approve(address(staking), WALLET_CAP); staking.deposit(WALLET_CAP, 2555); vm.stopPrank();
        }
        address who = address(uint160(0xF000));
        uint256 ts = staking.totalStaked();
        uint256 extra = ts / 1e18 - 1;                           // 104,999,999 wei on 105,000,000 BZPX
        uint256 id = vm.snapshotState();
        _writeDebt(ts * 3 / 4 - MIN + 1);
        assertEq(staking.maxBorrowOf(who), 0);
        vm.prank(who); staking.borrow(MIN);
        vm.revertToState(id);
        _writeDebt(ts * 3 / 4 - MIN + extra);                    // the last wei the action takes
        vm.prank(who); staking.borrow(MIN);
        assertLe(staking.utilizationRate(), 0.75e18, "at the cap, not above it");
        assertTrue(staking.isSolvent());
        vm.revertToStateAndDelete(id);
        _writeDebt(ts * 3 / 4 - MIN + extra + 1);                // control: one wei past it
        vm.prank(who); vm.expectRevert(BlazePhoenixStaking.Staking__UtilTooHigh.selector); staking.borrow(MIN);
    }

    // ── what still goes around it, and what that is worth ─────────────────────────────────

    /// The minimum bounds the call, not the debt. One wei under it `borrow` is refused with the room there; one
    /// transaction still opens a net debt of one wei, on 2,000 BZPX of stake.
    function test_OneTransactionStillOpensANetDebtOfOneWei() public {
        OneTransaction c = new OneTransaction(); token.mint(address(c), 10_000e18);
        c.enter(staking, address(token), 2_002e18, 90);
        vm.prank(address(c)); vm.expectRevert(BlazePhoenixStaking.Staking__BelowMinimum.selector); staking.borrow(MIN - 1);
        uint256 id = vm.snapshotState(); vm.prank(address(c)); staking.borrow(MIN); vm.revertToStateAndDelete(id);   // control
        c.borrowAndRepay(staking, MIN + 1, MIN);
        (, uint256 d) = _position(address(c));
        assertEq(d, 1);
        assertTrue(staking.isTrackedBorrower(address(c)));
        vm.roll(vm.getBlockNumber() + 11); vm.warp(vm.getBlockTimestamp() + 91 days);
        vm.prank(address(c)); vm.expectRevert(BlazePhoenixStaking.Staking__HasDebt.selector); staking.withdraw(1);
    }

    function test_InAndOutInOneTransactionIsRefused() public {
        OneTransaction c = new OneTransaction(); token.mint(address(c), 10_000e18);
        c.enter(staking, address(token), MIN, 90);
        vm.expectRevert(BlazePhoenixStaking.Staking__FlashLoanProtection.selector);
        c.depositAndLeave(staking, MIN);
    }

    /// A stake of one wei, left by a partial exit, can be locked again: one minimum leaves one such entry per 90 days.
    function test_OneMinimumLeavesOneDustLockerPerNinetyDays() public {
        uint256 t0 = vm.getBlockTimestamp();
        for (uint256 i; i < 4; ++i) {
            address u = address(uint160(0xD000 + i));
            token.mint(u, MIN); vm.startPrank(u); token.approve(address(staking), MIN); staking.deposit(MIN, 90);
            vm.warp(vm.getBlockTimestamp() + 90 days - 1); vm.roll(vm.getBlockNumber() + 11);
            vm.expectRevert(BlazePhoenixStaking.Staking__StillLocked.selector); staking.withdraw(MIN - 1);
            vm.warp(vm.getBlockTimestamp() + 1);
            staking.withdraw(MIN - 1); staking.lock(2_000); vm.stopPrank();
        }
        assertEq(staking.activeLockerCount(), 4);
        assertEq(vm.getBlockTimestamp() - t0, 360 days);
    }

    /// Dust alone for a year takes a dust share, leaves the rest in the reserve, and costs a newcomer nothing.
    function test_DustLeftAloneForAYearTakesDustAndCostsTheNewcomerNothing() public {
        vm.prank(alice); staking.deposit(MIN, 90);
        _forward(90 days);
        vm.prank(alice); staking.withdraw(MIN - 1);
        uint256 t0 = vm.getBlockTimestamp(); uint256 r0 = staking.rewardReserve(); uint256 a0 = staking.accRewardPerShare();
        for (uint256 i; i < 52; ++i) { _forward(7 days); _touch(); }
        uint256 emitted = staking.emittedAt(vm.getBlockTimestamp()) - staking.emittedAt(t0);
        assertLe(r0 - staking.rewardReserve(), emitted / MIN + 52, "one wei takes one wei's share");
        assertLe(staking.accRewardPerShare() - a0, emitted * 1e18 / MIN, "the index grows no faster than at the minimum's weight");
        vm.prank(bob); staking.deposit(MIN, 90);
        uint256 t1 = vm.getBlockTimestamp();
        _forward(1 days);
        uint256 flow = staking.emittedAt(vm.getBlockTimestamp()) - staking.emittedAt(t1);
        assertApproxEqAbs(staking.pendingRewards(bob), flow, flow / 1e15, "the whole flow from its first second");
    }

    function _open(address u, uint256 st, uint256 d) internal { vm.startPrank(u); staking.deposit(st, 2555); staking.borrow(d); vm.stopPrank(); }
    function _position(address u) internal view returns (uint256 st, uint256 d) { (st, d,,,,,,,,,,,,) = staking.getUserInfo(u); }
    /// Anybody's call runs the maintenance sweep; `carol` holds no position.
    function _touch() internal { vm.prank(carol); staking.claimRewards(); }
    function _forward(uint256 dt) internal { vm.warp(vm.getBlockTimestamp() + dt); vm.roll(vm.getBlockNumber() + dt / 2 + 11); }
    function _writeDebt(uint256 x) internal { stdstore.target(address(staking)).sig("totalDebt()").checked_write(x); }
}
