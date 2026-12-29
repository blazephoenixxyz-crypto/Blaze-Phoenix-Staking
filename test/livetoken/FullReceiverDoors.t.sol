// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// E2 at the doors that pay a wallet: the keeper bonus of a `liquidate`, the loan of a `borrow`
// and the stake of an ordinary `withdraw`. For all three, with the receiver's wallet already at the
// token's cap W:
//     the call does not revert, delivered + parked[to] after == amount + parked[to] before,
//     the book moves by the whole amount (the debt is booked, the bonus leaves the book),
//     sum of the cells == backing() + excess + parkedTotal,
// and the receiver collects the parked with claimRewards() once its wallet has room.
// The liquidation needs a seizure WITH a surplus. The terminal-distress book of
// test/hardening/TerminalDistressOrdering.t.sol (two borrowers, 100 years untouched) was tried
// first: its seizure of bob pays a keeper bonus of 0 (measured in c6), so no payment reaches the
// keeper and the full wallet is never read. The book here: carol a pure staker, bob borrowing his
// maximum beside her; interest debits bob's stake (and is paid to carol) until bob crosses
// LIQ_THRESHOLD with stake > debt, found by walking `daysToLiquidation` to 0.
//
// RED on 167eb9d (a refused transfer reverted the whole call with Staking__TransferFailed):
// see c6-red-doors.log.

import {Test, Vm} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "./LiveTokenMock.sol";
import {NewStaking} from "./NewStaking.sol";

contract FullReceiverDoorsTest is Test {
    uint256 constant W = 25_000_000e18;
    uint256 constant STAKE = 1_000_000e18;
    uint256 constant BOOK = 0x33d60ae4ea70995b3598336e6d9a3bacf463b2a6d40580f8e2e464150874cffd;

    LiveTokenMock token;
    BlazePhoenixStaking staking;
    address admin = address(0xA11CE);
    address treasury = address(0x713A5);
    address sink = address(0x51);
    address bob = address(0x2);
    address carol = address(0x3);
    address keeper = address(0x4);
    uint256 _t = 1_900_000_000;
    uint256 _b = 1;

    function setUp() public {
        vm.warp(_t);
        token = new LiveTokenMock();
        token.setExempt(sink, true);
        token.mint(sink, 1_000_000_000e18);
        vm.prank(admin);
        staking = NewStaking.make(address(token), treasury, W);
        address[3] memory who = [bob, carol, keeper];
        for (uint256 i; i < 3; ++i) {
            _setWallet(who[i], STAKE);
            vm.prank(who[i]); token.approve(address(staking), type(uint256).max);
        }
    }

    // ── the instrument ──────────────────────────────────────────────────────────────────────
    function _roll(uint256 dt) internal { _t += dt; _b += 11; vm.warp(_t); vm.roll(_b); }
    function _setWallet(address who, uint256 a) internal {
        uint256 has = token.balanceOf(who);
        if (has > a) { vm.prank(who); token.transfer(sink, has - a); }
        else if (a > has) { vm.prank(sink); token.transfer(who, a - has); }
    }
    function _parked(address who) internal view returns (uint256) {
        return uint256(vm.load(address(staking), keccak256(abi.encode(who, BOOK + 6))));
    }
    function _parkedTotal() internal view returns (uint256) { return uint256(vm.load(address(staking), bytes32(BOOK + 5))); }
    function _excess() internal view returns (uint256) { return uint256(vm.load(address(staking), bytes32(BOOK + 4))); }
    function _assertCells() internal view {
        address[] memory h = NewStaking.holders(staking, address(token));
        uint256 sum;
        for (uint256 i; i < h.length; ++i) {
            uint256 x = token.balanceOf(h[i]);
            assertLe(x, W, "no cell above the token cap");
            sum += x;
        }
        assertEq(sum, staking.backing() + _excess() + _parkedTotal(), "cells == backing + excess + parked");
    }

    /// Bob at his max borrow beside carol, walked to the liquidation threshold.
    function _bookAtTheThreshold() internal {
        vm.prank(bob); staking.deposit(STAKE, 90);
        vm.prank(carol); staking.deposit(STAKE, 90);
        _roll(0);
        uint256 maxB = staking.maxBorrowOf(bob);
        vm.prank(bob); staking.borrow(maxB);
        _roll(0);
        for (uint256 k; k < 64; ++k) {
            uint256 d = staking.daysToLiquidation(bob);
            if (d == 0) break;
            _roll(d * 1 days);
        }
        _roll(1 days);
        assertEq(staking.daysToLiquidation(bob), 0, "setup: bob is at the threshold");
    }

    // ── liquidate: the keeper's wallet is full ──────────────────────────────────────────────
    function test_LiquidateWithTheKeeperWalletFullParksTheBonusAndSeizes() public {
        _bookAtTheThreshold();
        _setWallet(keeper, W);                                   // the keeper holds the token's cap
        uint256 backing0 = staking.backing();
        vm.recordLogs();
        vm.prank(keeper); staking.liquidate(bob);                // RED on 167eb9d: TransferFailed
        uint256 bonus = _bonusOf(vm.getRecordedLogs());
        assertGt(bonus, 0, "setup: bob is seized with a surplus, the keeper is owed a bonus");
        assertFalse(staking.isTrackedBorrower(bob), "the seizure happened");
        assertEq(token.balanceOf(keeper), W, "the full wallet took nothing");
        assertEq(_parked(keeper), bonus, "delivered + parked == bonus, to the wei");
        assertEq(backing0 - staking.backing(), bonus, "the bonus left the book whole");
        _assertCells();

        _setWallet(keeper, 0);
        vm.prank(keeper); staking.claimRewards();                // no position: only the parked
        assertEq(token.balanceOf(keeper), bonus, "the keeper collects the bonus whole");
        assertEq(_parkedTotal(), 0, "nothing parked");
        _assertCells();
    }

    function _bonusOf(Vm.Log[] memory logs) internal view returns (uint256 bonus) {
        bytes32 sig = keccak256("Liquidated(address,address,uint256,uint256,uint256,uint256,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(staking) && logs[i].topics[0] == sig) {
                (,, bonus,,) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256));
                return bonus;
            }
        }
        revert("no Liquidated event");
    }

    // ── borrow: the borrower's wallet is full ───────────────────────────────────────────────
    function test_BorrowToAFullWalletParksTheLoanAndBooksTheDebt() public {
        vm.prank(bob); staking.deposit(STAKE, 90);
        _roll(0);
        _setWallet(bob, W);
        uint256 amount = staking.maxBorrowOf(bob);
        (uint256 backing0, uint256 debt0) = (staking.backing(), staking.totalDebt());
        vm.prank(bob); staking.borrow(amount);                   // RED on 167eb9d: TransferFailed
        assertEq(token.balanceOf(bob), W, "the full wallet took nothing");
        assertEq(_parked(bob), amount, "the loan is parked whole for the borrower");
        assertEq(staking.totalDebt() - debt0, amount, "the debt is booked: the loan left the book");
        assertEq(backing0 - staking.backing(), amount, "the book moved by the loan");
        _assertCells();

        _setWallet(bob, W - amount / 2);                         // room for half of it
        vm.prank(bob); staking.claimRewards();
        assertEq(token.balanceOf(bob), W, "the room is filled");
        assertEq(_parked(bob), amount - amount / 2, "the rest stays parked");
        _setWallet(bob, 0);
        vm.prank(bob); staking.claimRewards();
        assertEq(token.balanceOf(bob), amount - amount / 2, "and leaves on the next claim");
        assertEq(_parkedTotal(), 0, "nothing parked");
        _assertCells();
    }

    // ── withdraw: the staker's own wallet is full ───────────────────────────────────────────
    /// The ordinary exit, after the lock, into a wallet with room for `room` of the stake.
    function _exitWithRoomFor(uint256 room) internal {
        vm.prank(bob); staking.deposit(STAKE, 90);
        vm.prank(carol); staking.deposit(STAKE, 90);
        _roll(91 days);
        _setWallet(bob, W - room);
        (uint256 backing0, uint256 staked0) = (staking.backing(), staking.totalStaked());
        vm.prank(bob); staking.withdraw(STAKE);
        assertEq(token.balanceOf(bob), W, "the wallet took exactly what it had room for");
        assertEq(_parked(bob), STAKE - room, "delivered + parked == the stake, to the wei");
        assertEq(staked0 - staking.totalStaked(), STAKE, "the stake left the book");
        assertEq(backing0 - staking.backing(), STAKE, "the book moved by the whole stake");
        _assertCells();
    }

    function test_WithdrawIntoAFullWalletParksTheStakeAndDeliversItLater() public {
        _exitWithRoomFor(0);

        vm.prank(bob); staking.claimRewards();                   // still full: nothing moves
        assertEq(_parked(bob), STAKE, "a claim without room keeps it parked");

        _setWallet(bob, 0);
        vm.prank(bob); staking.claimRewards();
        assertEq(token.balanceOf(bob), STAKE, "the stake arrives whole");
        assertEq(_parkedTotal(), 0, "nothing parked");
        _assertCells();
    }

    function test_WithdrawFillsTheRoomAndParksOnlyTheRest() public {
        uint256 room = STAKE / 4 + 1;
        _exitWithRoomFor(room);

        _setWallet(bob, 0);
        vm.prank(bob); staking.claimRewards();
        assertEq(token.balanceOf(bob), STAKE - room, "the rest arrives whole");
        assertEq(_parkedTotal(), 0, "nothing parked");
        _assertCells();
    }

    /// Control: with room for the whole stake nothing is parked.
    function test_WithdrawWithRoomForTheWholeStakeParksNothing() public {
        _exitWithRoomFor(STAKE);
        assertEq(_parkedTotal(), 0, "nothing parked");
    }
}
