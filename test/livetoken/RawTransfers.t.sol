// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Base} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCustody} from "../../src/BlazePhoenixCustody.sol";
import {LiveTokenMock} from "./LiveTokenMock.sol";
import {NewStaking} from "./NewStaking.sol";
import {Pot} from "../Pot.sol";

/// @notice A raw BZPX transfer (no function call) can land on three kinds of address. What the
///         contract does with each, measured:
///           a live cell            backing, to the wei, as a transfer to the contract was at 0d3e121;
///           a cell not in the count  `excess`: neutral when the cell joins (CellDust.t.sol);
///           the staking itself     nothing. The book does not read it and no door moves it: the
///                                  tokens stay there for good. At 0d3e121 this raised the backing.
///         The third is a limit of the custody design, written here so that it cannot change
///         unnoticed. It harms nobody but the sender.
contract RawTransfersTest is Base {
    uint256 internal constant GIFT = 7_000e18;

    function _bookOf() internal view returns (uint256[7] memory k) {
        k = [staking.backing(), staking.owed(), staking.totalStaked(), staking.totalDebt(),
             staking.totalBadDebt(), staking.rewardReserve(), staking.protocolReserve()];
    }

    function test_RawTransferToTheStakingAddressIsOutsideTheBookAndNoDoorMovesIt() public {
        vm.prank(admin); staking.fundEmission(135_000_000e18);
        vm.prank(alice); staking.deposit(1_000_000e18, 90);
        vm.prank(bob);   staking.deposit(1_000_000e18, 90);
        uint256[7] memory k0 = _bookOf();

        vm.prank(carol); token.transfer(address(staking), GIFT);
        uint256[7] memory k1 = _bookOf();
        for (uint256 i; i < 7; ++i) assertEq(k1[i], k0[i], "a raw transfer to the staking address moved the book");

        // Every door that pulls, pays or sweeps, on a book with a borrower, then the emergency.
        uint256 t = vm.getBlockTimestamp(); uint256 n = vm.getBlockNumber();
        vm.roll(n += 11);
        vm.prank(bob);   staking.borrow(100_000e18);
        vm.warp(t += 100 days); vm.roll(n += 11);
        vm.prank(alice); staking.claimRewards();
        vm.prank(alice); staking.claimPureYield();
        vm.prank(bob);   staking.repay(type(uint256).max);
        vm.prank(alice); staking.withdraw(500_000e18);
        uint256 reserve = staking.protocolReserve();
        if (reserve != 0) { vm.prank(admin); staking.withdrawReserve(reserve); }
        vm.warp(t += 9 * 365 days); vm.roll(n += 11);
        vm.prank(alice); staking.claimRewards();
        vm.prank(admin); staking.sweepUndistributedEmission();
        vm.startPrank(admin);
        staking.grantRole(keccak256("GUARDIAN_ROLE"), admin);
        staking.declareEmergency();
        vm.stopPrank();
        vm.prank(alice); staking.emergencyWithdraw();
        vm.prank(bob);   staking.emergencyWithdraw();
        assertEq(staking.totalStaked(), 0, "setup: every position left");
        assertEq(token.balanceOf(address(staking)), GIFT, "a door moved what was sent raw to the staking address");
    }

    /// A gift to a live cell is backing to the wei and nothing else moves; it is also the only way
    /// to cover an UNRECORDED loss, which `absorbBadDebt` refuses (it moves up to `totalBadDebt`).
    function test_RawTransferToALiveCellIsBackingAndCoversALossNoDoorCovers() public {
        vm.prank(alice); staking.deposit(1_000_000e18, 90);
        uint256[7] memory k0 = _bookOf();
        address cell = Pot.cell(staking);
        vm.prank(carol); token.transfer(cell, GIFT);
        uint256[7] memory k1 = _bookOf();
        assertEq(k1[0], k0[0] + GIFT, "the gift is not backing");
        for (uint256 i = 1; i < 7; ++i) assertEq(k1[i], k0[i], "the gift moved more than the backing");

        Pot.lose(staking, GIFT + 5e18);
        assertFalse(staking.isSolvent(), "setup: an unrecorded loss");
        assertEq(staking.totalBadDebt(), 0, "setup: nothing recorded it");
        vm.prank(carol);
        vm.expectRevert(BlazePhoenixStaking.Staking__ZeroAmount.selector);
        staking.absorbBadDebt(5e18);
        vm.prank(carol); token.transfer(address(staking), 5e18);
        assertFalse(staking.isSolvent(), "a transfer to the staking address covered the loss");
        vm.prank(carol); token.transfer(cell, 5e18);
        assertTrue(staking.isSolvent(), "a transfer to the live cell did not cover the loss");
    }

    // ── the helper itself: what would make `Pot` lie ─────────────────────────────────────────

    /// Three cells under a cap, one gift outside the count: the addresses, the two readings, and a
    /// loss that crosses cells to the wei.
    function test_PotReadsEveryCellAndALossCrossesThem() public {
        LiveTokenMock capped = new LiveTokenMock();
        uint256 cap = 25_000_000e18;
        capped.mint(address(0x5EED), 1_000_000_000e18);   // the token's cap is 2.5% of the supply
        BlazePhoenixStaking s = NewStaking.make(address(capped), treasury, cap);
        address[5] memory who = [address(0xF1), address(0xF2), address(0xF3), address(0xF4), address(0xF5)];
        for (uint256 i; i < 5; ++i) {
            capped.mint(who[i], 13_000_000e18);
            vm.startPrank(who[i]);
            capped.approve(address(s), type(uint256).max);
            s.deposit(13_000_000e18, 90);
            vm.stopPrank();
        }
        assertEq(Pot.live(s), 3, "setup: 65M in cells of 25M");
        for (uint256 i; i < 4; ++i) {
            assertEq(Pot.at(s, i), BlazePhoenixCustody.cellAt(address(s), address(capped), i), "cell address");
        }
        assertEq(Pot.held(s), 65_000_000e18, "held");
        assertEq(Pot.book(s), 65_000_000e18, "book");
        address next = Pot.at(s, 3);
        capped.mint(next, 9);
        assertEq(Pot.held(s), 65_000_000e18 + 9, "held counts the next cell to open");
        assertEq(Pot.book(s), 65_000_000e18, "book does not");

        uint256 top = capped.balanceOf(Pot.cell(s));
        assertEq(top, 15_000_000e18, "setup: the top cell is not full");
        Pot.lose(s, top + 1);
        assertEq(Pot.held(s), 50_000_000e18 - 1 + 9, "a loss across cells is exact");
        assertEq(capped.balanceOf(Pot.at(s, 1)), cap - 1, "the wei past the top cell came from the next one");
        assertEq(s.backing(), 50_000_000e18 - 1, "the contract reads the same loss");
    }

    function _book() external view returns (uint256) { return Pot.book(staking); }
    function _tooMuch() external { Pot.lose(staking, Pot.held(staking) + 1); }

    /// `book` refuses a backing() that the token does not confirm; `lose` refuses to invent tokens.
    function test_PotRefusesABackingTheTokenDoesNotConfirm() public {
        vm.prank(alice); staking.deposit(1_000e18, 90);
        assertEq(this._book(), 1_000e18);
        vm.mockCall(address(staking), abi.encodeWithSelector(staking.backing.selector), abi.encode(uint256(1_000e18 + 1)));
        vm.expectRevert(bytes("Pot: backing() is not what the live cells hold for the book"));
        this._book();
        vm.clearMockedCalls();
        vm.expectRevert(bytes("Pot: the loss is larger than the pot"));
        this._tooMuch();
    }
}
