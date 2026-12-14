// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";

/// @notice DUST BORROWERS AND THE BORROWER WINDOW — documents an accepted limit
///         (docs/KNOWN_ISSUES.md, "Accepted and documented limits").
///
///         `deposit` and `borrow` refuse only a zero amount, so one wei of debt registers a
///         position in the borrower registry, and a partial `repay` can bring any debt down to one
///         wei. Each registered position is one more entry the rotating borrower window has to
///         pass before it returns to a given borrower.
///
///         What a dust entry can cost others is bounded by the window budget, not by the registry
///         size: the budget grows by one per MAINT_DENSITY entries and stops at MAINT_MAX_SCAN, so
///         past that length more dust adds no work to any transaction. The capital anchor the
///         known issue derives, `TOTAL_REWARDS / INITIAL_REWARD_PER_SEC` wei (the stake that earns
///         one wei per second on a book weighing the whole programme), is below 1e-9 BZPX: a
///         minimum of that size would not change what the attack costs, which is gas.
///
///         These tests pin the behaviour the known issue describes. A minimum amount on `borrow`,
///         or a `repay` that refuses to leave less than the anchor, turns the first red. Removing
///         the budget ceiling, or a sweep that scans past the budget the view reports, turns the
///         second red: it reads the window cursor, so it measures the work, not only the view.
contract DustBorrowerRegistryTest is Base {
    // Mirrors of the private window constants (src: MAINT_DENSITY, MAINT_MAX_SCAN).
    uint256 internal constant DENSITY = 50;
    uint256 internal constant MAX_SCAN = 10;
    uint256 internal constant MAINT_CURSOR_SLOT = 31;   // `_maintCursor`

    uint256 internal anchor;

    function setUp() public override {
        super.setUp();
        anchor = staking.TOTAL_REWARDS() / staking.INITIAL_REWARD_PER_SEC();
        // A whale keeps protocol utilisation far below its ceiling for every dust borrow.
        uint16 lockDays = staking.MIN_LOCK_DAYS();
        vm.prank(alice);
        staking.deposit(10_000_000e18, lockDays);
    }

    function _dust(uint256 i, uint256 stake, uint256 debt) internal returns (address d) {
        d = address(uint160(0xD0570000 + i));
        token.mint(d, stake);
        uint16 lockDays = staking.MIN_LOCK_DAYS();
        vm.startPrank(d);
        token.approve(address(staking), type(uint256).max);
        staking.deposit(stake, lockDays);
        staking.borrow(debt);
        vm.stopPrank();
    }

    /// Gamut: one wei of debt on a stake of one wei below the anchor, the anchor, one wei above it;
    /// and a debt of the anchor repaid down to one wei. Every one is registered.
    function test_DUSTREG_documents_oneWeiOfDebtRegistersAndRepayCanLeaveIt() public {
        assertLt(anchor, 1e9, "the capital anchor is below 1e-9 BZPX");
        uint256 n0 = staking.activeBorrowerCount();
        uint256[3] memory stakes = [anchor - 1, anchor, anchor + 1];
        for (uint256 i; i < 3; ++i) {
            address d = _dust(i, stakes[i], 1);
            assertTrue(staking.isTrackedBorrower(d), "a one-wei borrow is registered");
        }
        assertEq(staking.activeBorrowerCount(), n0 + 3, "three dust entries");

        // A floor on the borrow amount alone would not hold: the repay pulls what the caller asks.
        address r = _dust(3, 4 * anchor, anchor);
        vm.prank(r);
        staking.repay(anchor - 1);
        (, uint256 debt,,,,,,,,,,,,) = staking.getUserInfo(r);
        assertEq(debt, 1, "a partial repay leaves one wei of debt");
        assertTrue(staking.isTrackedBorrower(r), "and the entry stays registered");
    }

    /// The window budget in one block (no gap term): it grows with the registry until
    /// DENSITY * (MAX_SCAN - 1) entries and is flat after, so further dust adds no work per tx.
    function test_DUSTREG_documents_dustCannotRaiseTheWindowBudgetPastTheCeiling() public {
        // Gas metering is off while the registry is built: the setup is not what is measured, and
        // a sweep that ignores the budget would otherwise end the test out of gas in the setup
        // instead of at the cursor read below.
        vm.pauseGasMetering();
        uint256 knee = DENSITY * (MAX_SCAN - 1);
        uint256 i;
        for (; staking.activeBorrowerCount() < knee - 1; ++i) _dust(i, anchor, 1);
        uint256 below = staking.maintenanceBudget();
        _dust(i++, anchor, 1);
        uint256 atKnee = staking.maintenanceBudget();
        for (; staking.activeBorrowerCount() < knee + knee / 3; ++i) _dust(i, anchor, 1);
        uint256 past = staking.maintenanceBudget();
        emit log_named_uint("registry length past the knee", staking.activeBorrowerCount());

        assertEq(atKnee, below + 1, "one more entry at the knee widens the window by one");
        assertEq(past, atKnee, "past the knee, more dust does not widen the window");

        // The honest transaction still completes on the saturated registry, and the work it does
        // is the window the view reports, not the registry: the persistent cursor advances by one
        // per entry the sweep visits (alice holds no debt, so none is the caller's own entry).
        vm.prank(alice);
        staking.claimRewards();
        uint256 budget = staking.maintenanceBudget();
        assertEq(budget, MAX_SCAN, "setup: same block, no gap term, the window is at the ceiling");
        uint256 c0 = _maintCursor();
        vm.resumeGasMetering();
        vm.prank(alice);
        uint256 g = gasleft();
        staking.claimRewards();
        emit log_named_uint("honest claimRewards on the saturated registry, gas", g - gasleft());
        assertEq(_maintCursor() - c0, budget, "the sweep visits the window, not the registry");
        assertEq(staking.activeBorrowerCount(), knee + knee / 3, "setup: every visited entry was poked, none removed");
    }

    /// The persistent borrower-window cursor (src: `_maintCursor`, private; slot as in
    /// MaintenanceBeforePayment.t.sol). A wrong slot reads a delta of zero and turns the test red.
    function _maintCursor() internal view returns (uint256) {
        return uint256(vm.load(address(staking), bytes32(MAINT_CURSOR_SLOT)));
    }
}
