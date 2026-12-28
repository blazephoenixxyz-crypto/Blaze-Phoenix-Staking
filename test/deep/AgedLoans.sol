// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "../livetoken/LiveTokenMock.sol";

/// Nineteen years of the staking in which nobody repays: the whole programme paid, two loans at the
/// ceiling from the first day, one visit a month. It is the earliest a loan was found near its line.
/// The years go by in setUp: a snapshot inside a test that had walked them itself would copy them all.
abstract contract AgedLoans is Test {
    uint256 internal constant BIG = 15_000_000e18;              // the most one wallet may stake; half of it is lent
    bytes32 internal constant ADMIN    = keccak256("ADMIN_ROLE");
    bytes32 internal constant GUARDIAN = keccak256("GUARDIAN_ROLE");

    LiveTokenMock internal t;
    BlazePhoenixStaking internal s;
    address internal first    = makeAddr("aged: first wallet"); // holds the supply, exempt from the wallet limit
    address internal second   = makeAddr("aged: second wallet");
    address internal guardian = makeAddr("aged: guardian");
    address internal alice    = makeAddr("aged: no debt, visits every month");
    address internal dave     = makeAddr("aged: no debt, never claims");
    address internal carla    = makeAddr("aged: a small loan");
    address internal big1     = makeAddr("aged: a loan at the ceiling");
    address internal big2     = makeAddr("aged: another at the ceiling");
    address internal stranger = makeAddr("aged: a stranger");

    function setUp() public virtual {
        vm.warp(1_800_282_429);
        t = new LiveTokenMock();
        t.mint(first, 1_000_000_000e18);
        t.setExempt(first, true);
        vm.startPrank(first);
        s = new BlazePhoenixStaking(address(t), makeAddr("aged: treasury"), 25_000_000e18);
        s.grantRole(GUARDIAN, guardian);
        s.grantRole(ADMIN, second);
        s.grantRole(bytes32(0), second);
        t.approve(address(s), 135_000_000e18);
        s.fundEmission(135_000_000e18);
        vm.stopPrank();
        _on(60);
        _joins(alice, 2_000e18, 0);
        _joins(dave, 2_000e18, 0);
        _joins(carla, 20_000e18, 1_000e18);                         // the smallest loan there is; she repays all but 100
        vm.prank(carla); s.repay(900e18);
        (, uint256 owes,,,,,,,,,,,,) = s.getUserInfo(carla);
        assertEq(owes, 100e18, "setup: the small loan is of 100");
        _joins(big1, BIG, BIG / 2);
        _joins(big2, BIG, 0);
        (bool more, bytes4 why) = _tries(big2, abi.encodeCall(s.borrow, (BIG / 2 + 1)));
        assertFalse(more, "setup: the loans are at their ceiling");
        assertEq(why, BlazePhoenixStaking.Staking__LTVExceeded.selector, "setup: and it is the loan-to-value ceiling");
        vm.prank(big2); s.borrow(BIG / 2);
        _untilTheLoansAreNearTheLine();
    }

    function _joins(address who, uint256 stake, uint256 loan) internal {
        vm.prank(first); t.transfer(who, stake);
        vm.startPrank(who); t.approve(address(s), type(uint256).max); s.deposit(stake, 90); vm.stopPrank();
        _on(1 hours);
        if (loan != 0) { vm.prank(who); s.borrow(loan); }
    }
    function _on(uint256 dt) internal { vm.warp(vm.getBlockTimestamp() + dt); vm.roll(vm.getBlockNumber() + dt / 2 + 1); }
    function _years() internal view returns (uint256) { return (vm.getBlockTimestamp() - s.emissionStart()) * 100 / 365 days; }   // two decimals
    function _lent() internal view returns (uint256) { return s.totalDebt() * 1_000 / s.totalStaked(); }                            // per thousand

    /// The visits: monthly, then daily and closer as the loans near the 95 % at which a visit closes them.
    function _untilTheLoansAreNearTheLine() internal {
        while (_lent() < 944) {
            _on(_lent() < 800 ? 30 days : _lent() < 930 ? 1 days : 6 hours);
            vm.prank(alice); s.claimRewards();
            assertLt(_years(), 40_00, "setup: the loans never got there");
        }
        assertEq(_years(), 19_04, "setup: the year the two loans come to 94.4 % of all stake");
        assertEq(s.totalLiquidations(), 0, "setup: no loan was closed on the way");
    }

    /// Whether a call would go through now, and the selector it reverts with if not. It leaves no trace.
    function _tries(address who, bytes memory data) internal returns (bool ok, bytes4 why) {
        uint256 here = vm.snapshotState();
        bytes memory said;
        vm.prank(who); (ok, said) = address(s).call(data);
        vm.revertToStateAndDelete(here);
        if (!ok) why = bytes4(said);
    }
    /// A call that must go through.
    function _does(address who, bytes memory data, string memory what) internal {
        vm.prank(who); (bool ok, ) = address(s).call(data);
        assertTrue(ok, what);
    }
    /// What `who` receives from one.
    function _gets(address who, bytes memory data, string memory what) internal returns (uint256 got) {
        uint256 was = t.balanceOf(who);
        _does(who, data, what);
        got = t.balanceOf(who) - was;
    }
}
