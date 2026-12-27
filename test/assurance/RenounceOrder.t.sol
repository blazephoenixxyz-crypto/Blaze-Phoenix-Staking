// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================
//  Giving up every role for good, in the two orders.
//
//  Only ADMIN lifts a pause or cancels an emergency; only GUARDIAN starts one by
//  decision. With the guardian out first no key is left that can halt the contract, and
//  a loan under the liquidation line is closed by whoever comes. With the guardian last
//  a halt has no end, and that same loan is nobody's to close.
//  Mutants: .github/scripts/mutants.py, the "(R-...)" entries.
// =============================================================================

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {AgedLoans} from "../deep/AgedLoans.sol";

contract RenounceOrderTest is AgedLoans {
    bytes4 internal immutable NOBODY = IAccessControl.AccessControlUnauthorizedAccount.selector;

    function _guardianOut() internal { vm.prank(guardian); s.renounceRole(GUARDIAN, guardian); }
    function _adminsOut() internal {
        address[2] memory who = [first, second];
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(who[i]); s.renounceRole(ADMIN, who[i]); s.renounceRole(bytes32(0), who[i]); vm.stopPrank();
        }
    }
    /// The call is refused to each of the people there are.
    function _isNobodys(bytes memory data, string memory what) internal {
        address[4] memory who = [first, second, guardian, stranger];
        for (uint256 i; i < 4; ++i) {
            (bool ok, bytes4 why) = _tries(who[i], data);
            assertFalse(ok, what);
            assertEq(why, NOBODY, "refused for another reason than the role");
        }
    }
    /// Ten days with nobody bring both loans under the line, with stake still above the debt.
    function _underTheLine() internal {
        _on(10 days);
        address[2] memory who = [big1, big2];
        for (uint256 i; i < 2; ++i) {
            (,,,, uint256 health,,,,,,,,,) = s.getUserInfo(who[i]);     // what the stake has over the debt, as a share of it
            assertLe(health, 0.05e18, "setup: the loan is under the line");
            assertGt(health, 0, "setup: and its stake still covers it");
        }
    }

    function test_WithTheGuardianOutFirst_NobodyCanHaltAnyMore_AndAStrangerClosesALoanUnderTheLine() public {
        _guardianOut();
        _adminsOut();
        _isNobodys(abi.encodeCall(s.pause, ()), "somebody can still pause");
        _isNobodys(abi.encodeCall(s.declareEmergency, ()), "somebody can still declare an emergency");
        _isNobodys(abi.encodeCall(s.grantRole, (GUARDIAN, stranger)), "somebody can still name a guardian");
        // the price of it, for good: nobody pays another tranche, nor takes the revenue or what is left over
        _isNobodys(abi.encodeCall(s.fundEmission, (1e18)), "somebody can still fund");
        _isNobodys(abi.encodeCall(s.withdrawReserve, (1)), "somebody can still take the revenue");
        _isNobodys(abi.encodeCall(s.sweepUndistributedEmission, ()), "somebody can still sweep");

        _underTheLine();
        vm.startPrank(stranger); s.liquidate(big1); s.liquidate(big2); vm.stopPrank();
        assertEq(s.totalLiquidations(), 2, "both loans are closed");
        assertEq(s.totalBadDebt(), 0, "and nobody lost anything");
        assertGt(_gets(dave, abi.encodeCall(s.withdraw, (2_000e18)), "the door is open"), 7_000_000e18, "nineteen years of rewards and the stake");
    }

    function test_WithTheGuardianLast_APauseHasNoEnd_AndTheSameLoanIsNobodysToClose() public {
        _adminsOut();
        _underTheLine();
        vm.prank(guardian); s.pause();                              // by mistake, or by whoever has the key by then
        _guardianOut();
        _isNobodys(abi.encodeCall(s.unpause, ()), "somebody can lift the pause");
        (bool ok, bytes4 why) = _tries(stranger, abi.encodeCall(s.liquidate, (big1)));
        assertFalse(ok, "a loan was closed in a pause");
        assertEq(why, Pausable.EnforcedPause.selector, "the pause is what refuses it");

        // the visits that would have closed it close nothing, and one day the debt outgrows the stake
        bytes memory visit = abi.encodeCall(s.claimRewards, ());
        ok = true;
        for (uint256 i; i < 30 && ok; ++i) {
            _on(1 days);
            (ok, why) = _tries(alice, visit);
            if (ok) { vm.prank(alice); s.claimRewards(); }
        }
        assertFalse(ok, "a month of interest over the stake shut nothing");
        assertEq(why, BlazePhoenixStaking.Staking__InvariantBreached.selector, "the loss is what refuses the visit");
        assertEq(s.totalLiquidations(), 0, "no visit closes a loan in a pause");
        (ok, why) = _tries(dave, abi.encodeCall(s.withdraw, (1e18)));
        assertFalse(ok, "the door is open over the loss");
        assertEq(why, BlazePhoenixStaking.Staking__InvariantBreached.selector, "the loss is what shuts it");

        // one door is left, for good: anybody trips the breaker, and the rewards are lost
        _does(stranger, abi.encodeCall(s.tripBreaker, ()), "a stranger cannot trip the breaker");
        assertEq(_gets(dave, abi.encodeCall(s.emergencyWithdraw, ()), "the only door left"), 2_000e18, "the stake and nothing else");
    }

    function test_WithTheGuardianLast_AnEmergencyHasNoEnd_AndEverybodyLosesTheRewards() public {
        uint256 here = vm.snapshotState();
        uint256 whole = _gets(dave, abi.encodeCall(s.withdraw, (2_000e18)), "control: the exit before");
        vm.revertToStateAndDelete(here);
        _adminsOut();
        vm.prank(guardian); s.declareEmergency();
        _isNobodys(abi.encodeCall(s.cancelEmergency, ()), "somebody can end the emergency");
        (bool ok, bytes4 why) = _tries(dave, abi.encodeCall(s.withdraw, (2_000e18)));
        assertFalse(ok, "an exit with rewards in an emergency");
        assertEq(why, BlazePhoenixStaking.Staking__EmergencyActive.selector, "the emergency is what refuses it");
        assertEq(_gets(dave, abi.encodeCall(s.emergencyWithdraw, ()), "the only door left"), 2_000e18, "the stake and nothing else");
        assertGt(whole, 6_800_000e18, "control: before it, the same exit paid nineteen years of rewards");
    }
}
