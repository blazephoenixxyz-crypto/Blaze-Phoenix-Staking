// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

// The lender is paid 97 % of the interest the borrower lost, measured on the two balances (the
// lender's wallet, the borrower's stake) and never on a quote.

import {Base} from "../BlazePhoenixStaking.t.sol";

contract PureYieldPaidToTheWeiTest is Base {
    uint256 internal constant T0 = 1_900_000_000;                // the clock of Base.setUp
    uint256 internal constant COLLATERAL = 1_000_000e18;         // the borrower's stake: a loan of up to half of it
    uint256 internal constant LENT = 1_000_000e18;
    uint256 internal constant MIN_LOAN = 1_000e18;               // the least `borrow` accepts

    function _stakedOf(address u) internal view returns (uint256 x) { (x,,,,,,,,,,,,,) = staking.getUserInfo(u); }

    /// One loan, one window, one lender. No emission is funded, so the claim pays pure yield and nothing
    /// else. The interest accrues on the whole book at the first touch, so both orders read one window.
    /// A loan below the minimum is what a repayment in the same block leaves of a minimum loan.
    /// Returns how far the payment is below 97 % of the interest, and the most the rounding explains.
    function _lendAndMeasure(uint256 lent, uint256 loan, uint256 window, bool borrowerFirst)
        internal returns (uint256 short, uint256 most)
    {
        vm.prank(alice); staking.deposit(lent, 365);
        vm.prank(bob);   staking.deposit(COLLATERAL, 365);
        vm.prank(bob);   staking.borrow(loan < MIN_LOAN ? MIN_LOAN : loan);
        if (loan < MIN_LOAN) { vm.prank(bob); staking.repay(MIN_LOAN - loan); }
        assertEq(staking.totalDebt(), loan, "setup: the loan is the one asked for");
        uint256 stakeBefore = _stakedOf(bob);
        uint256 walletBefore = token.balanceOf(alice);

        vm.warp(T0 + window); vm.roll(1_000);
        if (borrowerFirst) { vm.prank(bob); staking.repay(1); }
        vm.prank(alice); staking.claimPureYield();
        if (!borrowerFirst) { vm.prank(bob); staking.repay(1); }

        uint256 paid = token.balanceOf(alice) - walletBefore;
        uint256 interest = stakeBefore - _stakedOf(bob);
        uint256 due = interest - interest * 3 / 100;             // the 3 % of the protocol rounds down

        // With W the lender's weight (a 365-day lock weighs 1.1), the accumulator floors due * 1e18 / W,
        // which loses less than W / 1e18 wei of the payment, and the settle floors once more, less than
        // 1 wei. Both round down: 0 <= due - paid < W / 1e18 + 1, so due - paid <= ceil(W / 1e18).
        most = (lent * 11 / 10 + 1e18 - 1) / 1e18;
        assertGt(interest, most * 10_000, "setup: the interest must dwarf the rounding");
        assertLe(paid, due, "the lender was paid more than 97 % of what the borrower lost");
        short = due - paid;
        assertLe(short, most, "the lender was paid less than 97 % of what the borrower lost");
    }

    /// Three loans by three windows, all inside the lock.
    function test_TheLenderIsPaidNinetySevenPercentOfTheInterestTheBorrowerLost() public {
        uint256[3] memory loans = [uint256(1_000e18), 100_000e18, 500_000e18];
        uint256[3] memory windows = [uint256(1 days), 60 days, 364 days];
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < 3; ++i) {
            for (uint256 j; j < 3; ++j) {
                (uint256 short, uint256 most) = _lendAndMeasure(LENT, loans[i], windows[j], false);
                emit log_named_uint("wei below 97 %", short);
                emit log_named_uint("  most the rounding explains", most);
                assertTrue(vm.revertToState(snap), "setup: the state was not restored");
            }
        }
    }

    /// The lender from the weight where the damper ends to the wallet cap; either side touched first.
    function testFuzz_TheLenderIsPaidNinetySevenPercentOfTheInterestTheBorrowerLost(
        uint256 lent, uint256 loan, uint256 window, bool borrowerFirst
    ) public {
        _lendAndMeasure(bound(lent, 1_000e18, 15_000_000e18), bound(loan, 1e18, COLLATERAL / 2),
            bound(window, 1 hours, 365 days - 1), borrowerFirst);
    }
}
