// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// A cell's address is a CREATE2 address: anyone can send BZPX to a cell that is not counted yet
// (not opened, or drained and out of the live count). The book is the truth:
//
//   E1-entry  for every cell c and every amount d it already holds when it joins the count,
//             backing() moves by exactly what the pull moved, never by d. d is custody excess.
//   E1-sum    sum of balanceOf over the cells in the count == backing() + excess, and over
//             every cell == what was pulled - what was paid + what was donated, at all times.
//
// RED on bec3ad8 (a cell joined the count with whatever it already held, inside `conserves`):
// every test below failed there, with Staking__InvariantBreached above 1e10 wei of dust and with
// a wrong backing() below it.

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCustody} from "../../src/BlazePhoenixCustody.sol";
import {LiveTokenMock} from "./LiveTokenMock.sol";
import {NewStaking} from "./NewStaking.sol";

contract CellDustTest is Test {
    uint256 constant Q = 15_000_000e18;
    uint256 constant W = 25_000_000e18;
    // keccak256("blazephoenix.staking.custody") - 1, field 4 of the custody book
    bytes32 constant EXCESS_SLOT = bytes32(uint256(0x33d60ae4ea70995b3598336e6d9a3bacf463b2a6d40580f8e2e464150874cffd) + 4);

    LiveTokenMock token;
    BlazePhoenixStaking staking;
    address admin = address(0xA11CE);
    address treasury = address(0x713A5);
    address sink = address(0x51);
    address alice = address(0x1);
    address bob = address(0x2);

    uint256 _t = 1_900_000_000;
    uint256 _b = 1;
    function _skip() internal { _t += 91 days; _b += 11; vm.warp(_t); vm.roll(_b); }

    function setUp() public {
        vm.warp(_t);
        token = new LiveTokenMock();
        token.setExempt(admin, true);
        token.setExempt(sink, true);
        token.mint(admin, 135_000_000e18);
        token.mint(alice, 20_000_000e18);
        token.mint(bob, 20_000_000e18);
        token.mint(sink, 1_000_000_000e18 - 175_000_000e18);
        vm.prank(admin);
        staking = NewStaking.make(address(token), treasury, W);
        address[3] memory who = [admin, alice, bob];
        for (uint256 i; i < 3; ++i) { vm.prank(who[i]); token.approve(address(staking), type(uint256).max); }
    }

    function _cell(uint256 i) internal view returns (address) {
        return BlazePhoenixCustody.cellAt(address(staking), address(token), i);
    }
    /// The address first: `cellAt` is a library call and would consume the prank.
    function _donate(uint256 i, uint256 a) internal { address c = _cell(i); vm.prank(sink); token.transfer(c, a); }
    function _excess() internal view returns (uint256) { return uint256(vm.load(address(staking), EXCESS_SLOT)); }

    /// E1-sum, read from the token over every cell that has code or a balance among the first `n`.
    function _held(uint256 n) internal view returns (uint256 sum) {
        for (uint256 i; i < n; ++i) {
            uint256 b = token.balanceOf(_cell(i));
            assertLe(b, W, "a custody address above the token cap");
            sum += b;
        }
    }

    // ── the cell that is not opened yet ─────────────────────────────────────────────────────
    function test_DustInTheUnopenedFirstCellIsExcessAndTheDepositSettles() public {
        _donate(0, 1e12);                                   // above the conservation dust
        vm.prank(alice); staking.deposit(1_000_000e18, 90);
        assertEq(staking.backing(), 1_000_000e18, "backing() is the book, not the donation");
        assertEq(_excess(), 1e12, "the donation is custody excess");
        assertEq(_held(4), staking.backing() + _excess(), "cells == book + excess");
    }

    function test_OneWeiInTheUnopenedFirstCellIsExcessToo() public {
        _donate(0, 1);
        vm.prank(alice); staking.deposit(1_000_000e18, 90);
        assertEq(staking.backing(), 1_000_000e18, "one wei does not enter the book either");
        assertEq(_excess(), 1, "excess is exact, not a threshold");
    }

    // ── the cell that was drained and left the count ────────────────────────────────────────
    function test_DustInADrainedCellIsExcessAndTheNextDepositSettles() public {
        vm.prank(alice); staking.deposit(1_000_000e18, 90);
        _skip();
        vm.prank(alice); staking.withdraw(1_000_000e18);    // cell 0 drained: out of the count
        _donate(0, 1e12);
        assertEq(staking.backing(), 0, "a cell out of the count is not custody");
        vm.prank(bob); staking.deposit(2_000_000e18, 90);
        assertEq(staking.backing(), 2_000_000e18, "backing() is the book");
        assertEq(_excess(), 1e12, "the donation is custody excess");
        _skip();
        vm.prank(bob); staking.withdraw(2_000_000e18);
        assertEq(token.balanceOf(bob), 20_000_000e18, "bob whole");
        assertEq(_held(4), staking.backing() + _excess(), "cells == book + excess");
    }

    // ── the next cell, while the top one fills ──────────────────────────────────────────────
    function test_DustInTheNextCellIsExcessWhenAPullSpillsIntoIt() public {
        vm.prank(alice); staking.deposit(Q, 90);            // cell 0: 15M
        _donate(1, 1e12);                                   // cell 1: not opened
        vm.prank(bob); staking.deposit(Q, 90);              // 10M into cell 0, 5M into cell 1
        assertEq(staking.backing(), 2 * Q, "backing() is the book");
        assertEq(_excess(), 1e12, "the donation is custody excess");
        assertEq(token.balanceOf(_cell(1)), 5_000_000e18 + 1e12, "the part and the donation share the cell");
    }

    // ── a next cell donated full: skipped, and all of it is excess ──────────────────────────
    function test_ANextCellDonatedFullIsSkippedAndCountedAsExcess() public {
        vm.prank(alice); staking.deposit(Q, 90);
        _donate(1, W);                                      // cell 1 holds the cap before it opens
        vm.prank(bob); staking.deposit(Q, 90);              // 10M into cell 0, 5M into cell 2
        assertEq(staking.backing(), 2 * Q, "backing() is the book");
        assertEq(_excess(), W, "a cell filled by a donation is all excess");
        assertEq(token.balanceOf(_cell(2)), 5_000_000e18, "the pull went past the full cell");
        _skip();
        vm.prank(bob); staking.withdraw(Q);
        vm.prank(alice); staking.withdraw(Q);
        assertEq(staking.backing(), 0, "the book is paid in full");
        assertEq(_held(4), _excess(), "what is left in the cells is the excess");
    }

    // ── META-META: any amount, any cell outside the count, any order ────────────────────────
    /// Pre-registered failure, after any donation of any size to any of the first 4 cells: a
    /// refused in-cap move; backing() != stakes + what was donated to a cell while it was in the
    /// count; the cells not holding stakes + every donation; excess above what was donated to
    /// cells outside the count.
    function testFuzz_ADonationToAnyCellNeverEntersTheBookThroughThePull(uint256[10] memory seeds) public {
        address[2] memory who = [alice, bob];
        uint256[2] memory staked;
        uint256 donatedLive;                                // donations to a counted cell: in backing()
        uint256 donated;
        for (uint256 k; k < 10; ++k) {
            uint256 u = seeds[k] & 1;
            uint256 op = (seeds[k] >> 1) % 3;
            _skip();
            if (op == 0 && staked[u] <= Q - 1_000e18) {
                uint256 a = bound(seeds[k] >> 8, 1_000e18, Q - staked[u]);
                vm.prank(who[u]); staking.deposit(a, 90);
                staked[u] += a;
                if (staked[u] >= 2_000e18) {
                    // no deposit pulls less than 1,000 tokens over the dust: a repayment pulls a single wei
                    vm.startPrank(who[u]);
                    staking.borrow(1_000e18); staking.repay(1);
                    assertEq(staking.backing() + 1_000e18 - 1, staked[0] + staked[1] + donatedLive, "a wei repaid is not in the book");
                    staking.repay(1_000e18 - 1);
                    vm.stopPrank();
                }
            } else if (op == 1 && staked[u] != 0) {
                uint256 a = bound(seeds[k] >> 8, 1, staked[u]);
                vm.prank(who[u]); staking.withdraw(a);
                staked[u] -= a;
            } else {
                uint256 i = (seeds[k] >> 8) % 4;
                uint256 room = W - token.balanceOf(_cell(i));
                uint256 a = bound(seeds[k] >> 16, 0, room);  // from 0 up to filling the cell
                uint256 before = staking.backing();
                _donate(i, a);
                donatedLive += staking.backing() - before;   // counted only if the cell is live
                donated += a;
                assertTrue(staking.backing() == before || staking.backing() == before + a, "a donation counts whole or not at all");
            }
            assertEq(staking.backing(), staked[0] + staked[1] + donatedLive, "backing() != stakes + live donations");
            assertEq(_held(8), staked[0] + staked[1] + donated, "cells != stakes + donations");
            assertLe(_excess(), donated - donatedLive, "excess above the donations made outside the count");
            assertEq(token.balanceOf(alice) + staked[0], 20_000_000e18, "alice: wallet + stake moved");
            assertEq(token.balanceOf(bob) + staked[1], 20_000_000e18, "bob: wallet + stake moved");
        }
    }
}
