// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// The block guard, as one statement. A position becomes free of debt, with stake in it, in block n: by
// a deposit, by a full repayment, or as what a liquidation leaves. For each of the three, and for each
// door that reads the stamp (withdraw, claimPureYield, lock):
//     blocks n .. n + MIN_DEPOSIT_BLOCKS    refused, by Staking__FlashLoanProtection;
//     block  n + MIN_DEPOSIT_BLOCKS + 1     settles.

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "../livetoken/LiveTokenMock.sol";
import {NewStaking} from "../livetoken/NewStaking.sol";

contract PureStakerStampTest is Test {
    uint256 constant S = 10_000_000e18;
    uint256 constant GUARD_BLOCKS = 10;          // the published value of MIN_DEPOSIT_BLOCKS
    LiveTokenMock token;
    BlazePhoenixStaking staking;
    address admin = address(0xA11CE);
    address alice = address(0x1);
    address keeper = address(0x4);
    uint256 _t = 1_900_000_000;
    uint256 _b = 100;

    function setUp() public {
        vm.warp(_t); vm.roll(_b);
        token = new LiveTokenMock();
        token.setMaxWalletBps(10_000);
        token.mint(admin, 135_000_000e18);
        token.mint(alice, 2 * S);
        vm.startPrank(admin);
        staking = NewStaking.make(address(token), address(0x713A5), type(uint256).max);
        token.approve(address(staking), type(uint256).max);
        staking.fundEmission(135_000_000e18);
        vm.stopPrank();
        vm.prank(alice); token.approve(address(staking), type(uint256).max);
    }

    function _skip(uint256 d) internal { _t += d; _b += GUARD_BLOCKS + 1; vm.warp(_t); vm.roll(_b); }

    /// Alice is free of debt since block `_b`: every door in `doors`, at n, n + 10 and n + 11.
    function _assertStamped(bytes[] memory doors) internal {
        (uint256 s, uint256 d, , , , , , , , , , , , ) = staking.getUserInfo(alice);
        assertGt(s, 0, "setup: no stake left");
        assertEq(d, 0, "setup: still in debt");
        uint256[3] memory off = [uint256(0), GUARD_BLOCKS, GUARD_BLOCKS + 1];
        for (uint256 i; i < doors.length; ++i) {
            for (uint256 k; k < 3; ++k) {
                uint256 id = vm.snapshotState();
                vm.roll(_b + off[k]);
                vm.prank(alice);
                (bool ok, bytes memory ret) = address(staking).call(doors[i]);
                string memory at = string.concat("door ", vm.toString(i), ", block n + ", vm.toString(off[k]));
                if (k == 2) assertTrue(ok, string.concat("the guard is over: ", at));
                else {
                    assertFalse(ok, string.concat("settled inside the guard: ", at));
                    assertEq(bytes4(ret), BlazePhoenixStaking.Staking__FlashLoanProtection.selector, at);
                }
                vm.revertToState(id);
            }
        }
    }

    function _doors(uint256 n) internal view returns (bytes[] memory d) {
        d = new bytes[](n);
        d[0] = abi.encodeCall(staking.withdraw, (1e18));
        d[1] = abi.encodeCall(staking.claimPureYield, ());
        if (n == 3) d[2] = abi.encodeCall(staking.lock, (365));
    }

    function _deposit() internal { vm.prank(alice); staking.deposit(S, 90); }
    function _borrow(uint256 a) internal { _skip(0); vm.prank(alice); staking.borrow(a); }

    function test_ADepositClosesTheThreeDoorsForTheGuardAndTheNextBlockOpensThem() public {
        _deposit();
        vm.warp(_t + 90 days);                   // the lock is over: only the block guard is left
        _assertStamped(_doors(3));
    }

    function test_AFullRepaymentClosesTheThreeDoorsForTheGuardAndTheNextBlockOpensThem() public {
        _deposit();
        _borrow(1_000_000e18);
        _skip(90 days);                          // the stamp of the deposit is long over
        vm.prank(alice); staking.repay(type(uint256).max);
        _assertStamped(_doors(3));
    }

    /// Interest is charged to the stake. Between 1.05 and 1.0526 times the debt (LIQ_BONUS_BPS and
    /// LIQ_THRESHOLD) a liquidation leaves stake behind. The programme is over by then: `lock` is closed.
    function test_WhatALiquidationLeavesIsClosedForTheGuardAndTheNextBlockOpensIt() public {
        _deposit();
        uint256 debt = S / 2;
        _borrow(debt);
        uint256 perYear = debt * staking.currentInterestRateBps() / 10_000;
        _skip((S - debt * 10_513 / 10_000) * 365 days / perYear);
        vm.prank(keeper); staking.liquidate(alice);
        _assertStamped(_doors(2));
    }
}
