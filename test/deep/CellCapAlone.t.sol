// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "../livetoken/LiveTokenMock.sol";
import {Pot} from "../Pot.sol";

// A token that caps wallets hides who keeps a cell under its cap: with a broken custody the token
// refuses the transfer and the test dies of the contract's error. Here the cells are exempt, so the
// token would take anything and custody alone holds the line.
contract CellCapAloneTest is Test {
    uint256 internal constant CAP = 25_000_000e18;
    BlazePhoenixStaking internal s;
    LiveTokenMock internal t;

    function setUp() public {
        t = new LiveTokenMock();
        t.mint(address(this), 1_000_000_000e18);
        s = new BlazePhoenixStaking(address(t), address(0x713A5), CAP);
        t.approve(address(s), type(uint256).max);
        for (uint256 i; i < 8; ++i) t.setExempt(Pot.at(s, i), true);
        assertTrue(t.transfer(Pot.at(s, 7), CAP + 1), "setup: the token lets a cell pass the cap");
    }
    function _held(uint256 i) internal view returns (uint256) { return t.balanceOf(Pot.at(s, i)); }

    function test_CustodyAloneKeepsEachCellAtItsCap_WhenTheTokenWouldTakeMore() public {
        s.fundEmission(135_000_000e18);
        for (uint256 i; i < 5; ++i) assertEq(_held(i), CAP, "a full cell holds the cap, to the wei");
        assertEq(_held(5), 10_000_000e18, "the last holds the rest");
        assertEq(_held(6), 0, "and no other was needed"); assertEq(Pot.live(s), 6, "six cells");
    }
    function test_AtTheCapOneCellIsEnough_AndOneWeiMoreOpensTheSecond() public {
        s.fundEmission(CAP);
        assertEq(Pot.live(s), 1, "exactly the cap: one cell"); assertEq(_held(0), CAP, "full");
        s.fundEmission(1);
        assertEq(Pot.live(s), 2, "one wei more: two cells");
        assertEq(_held(0), CAP, "the first is untouched"); assertEq(_held(1), 1, "the wei is in the second");
    }
}
