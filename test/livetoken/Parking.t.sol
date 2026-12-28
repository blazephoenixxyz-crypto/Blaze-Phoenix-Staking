// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// E2 (payment), BlazePhoenixCustody.pay. For every payment, every receiver, every rule of the token:
//     delivered + parked[to] after == amount + parked[to] before,
//     balance() falls by exactly `amount`,
//     sum of the cells == backing() + excess + parkedTotal,   parkedTotal == sum of parked[r].
// What the token refuses is the receiver's, outside the book (no haircut reaches it), and every
// later payment to the same receiver offers it again: claimRewards() in a live book,
// emergencyWithdraw() in an emergency, a position or not.
//
// RED on 167eb9d (a refused transfer reverted the whole transaction with Staking__TransferFailed;
// emergencyWithdraw refused a caller without a position): see c5-red-parking.log.

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "./LiveTokenMock.sol";
import {NewStaking} from "./NewStaking.sol";

contract ParkingTest is Test {
    uint256 constant Q = 15_000_000e18;
    uint256 constant W = 25_000_000e18;
    uint256 constant BOOK = 0x33d60ae4ea70995b3598336e6d9a3bacf463b2a6d40580f8e2e464150874cffd;
    bytes4 constant TRANSFER_FAILED = bytes4(keccak256("Staking__TransferFailed()"));
    bytes4 constant INVARIANT = bytes4(keccak256("Staking__InvariantBreached()"));
    bytes4 constant PAID_INTO_BREACH = bytes4(keccak256("Staking__PaidIntoBreach()"));

    LiveTokenMock token;
    BlazePhoenixStaking staking;
    address admin = address(0xA11CE);
    address treasury = address(0x713A5);
    address sink = address(0x51);
    address guardian = address(0x6);
    address alice = address(0x1);
    address bob = address(0x2);
    address carol = address(0x3);
    address keeper = address(0x4);
    uint256 _t = 1_900_000_000;
    uint256 _b = 1;

    function setUp() public {
        vm.warp(_t);
        token = new LiveTokenMock();
        token.setExempt(admin, true);
        token.setExempt(sink, true);
        token.mint(admin, 135_000_000e18);
        token.mint(sink, 1_000_000_000e18 - 135_000_000e18);
        vm.startPrank(admin);
        staking = NewStaking.make(address(token), treasury, W);
        staking.grantRole(keccak256("GUARDIAN_ROLE"), guardian);
        token.approve(address(staking), type(uint256).max);
        staking.fundEmission(135_000_000e18);
        vm.stopPrank();
        address[4] memory who = [alice, bob, carol, keeper];
        for (uint256 i; i < 4; ++i) { vm.prank(who[i]); token.approve(address(staking), type(uint256).max); }
    }

    // ── the instrument: the token and the custody book, read directly ───────────────────────
    function _skip(uint256 d) internal { _t += d; _b += 11; vm.warp(_t); vm.roll(_b); }
    function _give(address who, uint256 a) internal { vm.prank(sink); token.transfer(who, a); }
    function _setWallet(address who, uint256 a) internal {
        uint256 has = token.balanceOf(who);
        if (has > a) { vm.prank(who); token.transfer(sink, has - a); } else if (a > has) _give(who, a - has);
    }
    function _parked(address who) internal view returns (uint256) {
        return uint256(vm.load(address(staking), keccak256(abi.encode(who, BOOK + 6))));
    }
    function _parkedTotal() internal view returns (uint256) { return uint256(vm.load(address(staking), bytes32(BOOK + 5))); }
    function _excess() internal view returns (uint256) { return uint256(vm.load(address(staking), bytes32(BOOK + 4))); }
    function _cells() internal view returns (uint256 sum) {
        address[] memory h = NewStaking.holders(staking, address(token));
        for (uint256 i; i < h.length; ++i) {
            uint256 x = token.balanceOf(h[i]);
            assertLe(x, W, "no cell above the token cap");
            sum += x;
        }
    }
    function _stake(address who, uint256 a) internal { _setWallet(who, a); vm.prank(who); staking.deposit(a, 90); }

    /// Alice: 15M staked, at least 12M of emission accrued, wallet empty.
    function _aliceWithTwelveOfReward() internal returns (uint256 due) {
        _stake(alice, Q);
        while ((due = staking.pendingRewards(alice)) < 12_000_000e18) _skip(7 days);
        assertLt(due, W, "one reward, under the cap by itself");
    }

    // ── withdraw 15M + 12M of reward: nothing reverts, all of it leaves in two transactions ──
    function test_ParkedHoldsWhatTheWalletRefusedAndTheNextClaimDeliversIt() public {
        uint256 due = _aliceWithTwelveOfReward();
        uint256 backing = staking.backing();
        vm.prank(alice); staking.withdraw(Q);                       // tx 1: reward + stake, 27M and more
        assertEq(token.balanceOf(alice), W, "delivered: the room of the wallet, to the wei");
        assertEq(_parked(alice), due + Q - W, "parked: the rest, to the wei");
        assertEq(backing - staking.backing(), due + Q, "the book moved by the whole amount");
        assertEq(_cells(), staking.backing() + _excess() + _parkedTotal(), "cells == book + excess + parked");
        assertEq(staking.pendingRewards(alice), 0, "nothing left credited in the staking");
        assertTrue(staking.isSolvent(), "solvent with the parked outside the book");

        _setWallet(alice, 0);
        backing = staking.backing();
        vm.prank(alice); staking.claimRewards();                    // tx 2
        assertEq(token.balanceOf(alice), due + Q - W, "the parked left whole");
        assertEq(_parked(alice), 0, "nothing parked");
        assertEq(_parkedTotal(), 0, "parkedTotal follows");
        assertEq(staking.backing(), backing, "collecting the parked does not move the book");
    }

    // ── two settles (emission, pure yield) in one transaction to one receiver ───────────────
    function test_ParkedTakesTheSecondSettleOfOneTransactionWhenTheFirstFilledTheWallet() public {
        _stake(alice, Q);
        _stake(bob, Q);
        uint256 loan = staking.maxBorrowOf(bob);
        vm.prank(bob); staking.borrow(loan);
        _skip(200 days);
        (uint256 e, uint256 p) = (staking.pendingRewards(alice), staking.pendingPureYield(alice));
        assertGt(e, 0, "an emission settle is due"); assertGt(p, 1, "a pure yield settle is due");
        _setWallet(alice, W - e - p / 2);                            // room: the first settle and half the second
        uint256 backing = staking.backing();
        vm.prank(alice); staking.claimRewards();
        assertEq(token.balanceOf(alice), W, "the wallet is full, not above");
        assertEq(_parked(alice), e + p - (e + p / 2), "parked: what the second settle could not deliver");
        assertEq(backing - staking.backing(), e + p, "the book moved by both settles");
        assertEq(_cells(), staking.backing() + _excess() + _parkedTotal(), "cells == book + excess + parked");
    }

    // ── the emergency: the parked is outside the pot and leaves whole, position or not ──────
    function test_ParkedLeavesWholeThroughEmergencyWithdrawAfterTheHolderLeft() public {
        uint256 due = _aliceWithTwelveOfReward();
        _stake(bob, Q);
        vm.prank(alice); staking.withdraw(Q);
        uint256 parked = _parked(alice);
        assertEq(parked, due + Q - W, "parked at the exit");
        vm.prank(guardian); staking.declareEmergency();
        _setWallet(alice, 0);
        uint256 pot = staking.backing();
        vm.prank(alice); staking.emergencyWithdraw();                // no position left: only the parked
        assertEq(token.balanceOf(alice), parked, "the parked left whole, no haircut");
        assertEq(_parkedTotal(), 0, "nothing parked");
        assertEq(staking.backing(), pot, "the pot the exits divide never held it");
        _setWallet(bob, 0);
        vm.prank(bob); staking.emergencyWithdraw();
        assertEq(token.balanceOf(bob), Q, "the staker exits whole");
    }

    // ── emergencyWithdraw without a position is a no-op on the book (spec changed in c5) ────
    // Specification changed in c5, accepted 21/12: a caller with no position no longer reverts with
    // Staking__NoStake; the call pays what custody parked for it (possibly 0) and moves no total.
    // RED on 167eb9d (Staking__NoStake). Every total the book keeps is compared, with and without
    // a parked amount, around the call.
    struct Book {
        uint256 staked; uint256 debt; uint256 protocolReserve; uint256 rewardReserve;
        uint256 boostedEff; uint256 boostedPure; uint256 positiveEquity;
        uint256 distributed; uint256 paid; uint256 badDebt; uint256 accR; uint256 accP;
        uint256 lockers; bytes32 lockerSet; uint256 borrowers; uint256 backing; uint256 owed; uint256 excess;
        uint256 overdraw; uint256 uncollected; uint256 interestGlobal; uint256 funded;
        uint256 liquidations;
    }
    function _book() internal view returns (Book memory k) {
        k.staked = staking.totalStaked(); k.debt = staking.totalDebt();
        k.protocolReserve = staking.protocolReserve(); k.rewardReserve = staking.rewardReserve();
        k.boostedEff = staking.totalBoostedEffective(); k.boostedPure = staking.totalBoostedPure();
        k.positiveEquity = staking.totalPositiveEquity();
        k.distributed = staking.totalRewardDistributed(); k.paid = staking.totalRewardsPaid();
        k.badDebt = staking.totalBadDebt();
        k.accR = staking.accRewardPerShare(); k.accP = staking.accPureYieldPerShare();
        k.lockers = staking.activeLockerCount();
        (address[] memory l,) = staking.getLockers(0, 64);
        k.lockerSet = keccak256(abi.encode(l));
        k.borrowers = staking.activeBorrowerCount();
        k.backing = staking.backing(); k.owed = staking.owed(); k.excess = _excess();
        k.overdraw = staking.stakedOverdraw(); k.uncollected = staking.totalUncollectedInterest();
        k.interestGlobal = staking.totalInterestAccruedGlobal(); k.funded = staking.totalEmissionFunded();
        k.liquidations = staking.totalLiquidations();
    }
    /// Field by field, so a red names the total that moved (the word index follows `Book`).
    /// `lastRewardTime` and `lastInterestTime` are not in `Book`: in an emergency emission and
    /// interest are frozen and every `_updateGlobal` slides both clocks to now with the
    /// accumulators unchanged (3326, by design, the same for any caller; measured in c6: the first
    /// no-position call moves those two words and no other). `_assertClockOnlySlid` checks that.
    function _assertSameBook(Book memory a, Book memory b) internal pure {
        bytes memory x = abi.encode(a);
        bytes memory y = abi.encode(b);
        for (uint256 i; i < x.length / 32; ++i) {
            uint256 u; uint256 v;
            assembly { u := mload(add(x, add(32, mul(i, 32)))) v := mload(add(y, add(32, mul(i, 32)))) }
            assertEq(u, v, string.concat("a total of the book moved: Book word ", vm.toString(i)));
        }
    }
    function _assertClockOnlySlid(Book memory a) internal view {
        assertEq(staking.lastRewardTime(), block.timestamp, "the frozen emission clock slid to now");
        assertEq(staking.accRewardPerShare(), a.accR, "and nothing was emitted over the slide");
        assertEq(staking.lastInterestTime(), block.timestamp, "the frozen interest clock slid to now");
    }
    /// Bob: 15M staked under a lock, 3M borrowed: a locker, a borrower, positive equity.
    function _bookWithALockerAndABorrower() internal {
        _stake(bob, Q);
        _skip(1 days);
        vm.prank(bob); staking.borrow(3_000_000e18);
        assertGt(staking.activeLockerCount(), 0, "a locker in the registry");
        assertGt(staking.activeBorrowerCount(), 0, "a borrower in the registry");
    }

    function test_ParkedNothingAndNoPositionMakesTheEmergencyExitMoveNothing() public {
        _bookWithALockerAndABorrower();
        vm.prank(guardian); staking.declareEmergency();
        _skip(3 days);                                         // the clock moves, the book must not
        Book memory before = _book();
        (uint256 cells, uint256 parkedTotal) = (_cells(), _parkedTotal());
        vm.prank(carol); staking.emergencyWithdraw();
        assertEq(token.balanceOf(carol), 0, "nothing paid");
        assertEq(_cells(), cells, "no cell moved");
        assertEq(_parkedTotal(), parkedTotal, "nothing parked moved");
        _assertSameBook(before, _book());
        _assertClockOnlySlid(before);
    }

    function test_ParkedOnlyLeavesWhenTheCallerHasNoPositionAndNoTotalMoves() public {
        _aliceWithTwelveOfReward();
        _bookWithALockerAndABorrower();                        // a day and bob's interest accrue after
        vm.prank(alice); staking.withdraw(Q);
        uint256 parked = _parked(alice);
        assertGt(parked, 0, "parked at the exit");
        vm.prank(guardian); staking.declareEmergency();
        _skip(3 days);
        _setWallet(alice, 0);
        Book memory before = _book();
        uint256 cells = _cells();
        vm.prank(alice); staking.emergencyWithdraw();
        assertEq(token.balanceOf(alice), parked, "the parked left whole");
        assertEq(cells - _cells(), parked, "the cells moved by exactly the parked");
        assertEq(_parkedTotal(), 0, "nothing parked");
        _assertSameBook(before, _book());                      // backing, owed, every total: unchanged
        _assertClockOnlySlid(before);
    }

    /// A breached book, not yet in emergency: bob stakes Q, alice left and `parked` is held for her.
    function _breachWithParked() internal returns (uint256 parked) {
        uint256 due = _aliceWithTwelveOfReward();
        _stake(bob, Q);
        vm.prank(alice); staking.withdraw(Q);
        parked = _parked(alice);
        assertEq(parked, due + Q - W, "parked at the exit");
        // the hidden loss: the cells lose all but half of bob's equity; the parked stays covered
        uint256 target = staking.totalPositiveEquity() / 2;
        uint256 loss = staking.backing() - target;
        address[] memory h = NewStaking.holders(staking, address(token));
        for (uint256 i; i < h.length && loss != 0; ++i) {
            uint256 x = token.balanceOf(h[i]);
            uint256 take = x < loss ? x : loss;
            vm.prank(h[i]); token.transfer(sink, take);
            loss -= take;
        }
        assertEq(staking.backing(), target, "pot = E / 2");
        assertEq(_cells(), target + parked + _excess(), "the parked is still in the cells");
        assertFalse(staking.isSolvent(), "the book reads a breach");
    }

    // ── the parked in an emergency IN BREACH: no haircut, and the pot of the others is unchanged ─
    // A hidden loss leaves the pot at half of the equity that draws from it; the breaker is
    // tripped by anyone (claimRewards is closed in breach: the parked leaves in two calls,
    // tripBreaker + emergencyWithdraw, see DEPLOY-NOTES-staking.md). The parked holder leaves
    // first and whole; the staker after it is paid exactly stake * pot / E, the pot it would have
    // been paid with no parked amount in custody at all.
    function test_ParkedLeavesWholeInABreachedEmergencyAndTheOthersPotDoesNotMove() public {
        uint256 parked = _breachWithParked();
        _setWallet(alice, 0);
        vm.prank(alice);
        vm.expectRevert(INVARIANT);
        staking.claimRewards();                                 // closed in breach
        vm.prank(carol); staking.tripBreaker();                 // open to anyone
        uint256 pot = staking.backing();
        uint256 e = staking.totalPositiveEquity();
        vm.prank(alice); staking.emergencyWithdraw();
        assertEq(token.balanceOf(alice), parked, "the parked left whole: no haircut");
        assertEq(staking.backing(), pot, "the pot the exits divide did not move");
        assertEq(staking.totalPositiveEquity(), e, "nor its denominator");
        _setWallet(bob, 0);
        vm.prank(bob); staking.emergencyWithdraw();
        assertEq(token.balanceOf(bob), Q * pot / e, "bob: stake * pot / E, the haircut engaged on the pot alone");
        assertLt(token.balanceOf(bob), Q, "the haircut engaged");
        assertEq(_parkedTotal(), 0, "nothing parked");
    }

    /// The other order: bob leaves while alice's parked is still in the cells. The pot his exit
    /// divides is the book's alone; with the parked in it he would be paid out of what is hers.
    function test_ParkedIsNotInThePotAnotherHolderDividesBeforeItLeaves() public {
        uint256 parked = _breachWithParked();
        vm.prank(carol); staking.tripBreaker();
        uint256 pot = staking.backing();
        uint256 e = staking.totalPositiveEquity();
        _setWallet(bob, 0);
        vm.prank(bob); staking.emergencyWithdraw();
        assertEq(token.balanceOf(bob), Q * pot / e, "bob: stake * pot / E, nothing of the parked");
        _setWallet(alice, 0);
        vm.prank(alice); staking.emergencyWithdraw();
        assertEq(token.balanceOf(alice), parked, "the parked left whole after the others");
        assertEq(_parkedTotal(), 0, "nothing parked");
    }

    // ── the token is the instrument: a receiver it does not cap is paid whole ───────────────
    function test_ParkedStaysZeroForAReceiverTheTokenDoesNotCap() public {
        uint256 due = _aliceWithTwelveOfReward();
        token.setExempt(alice, true);
        _setWallet(alice, 30_000_000e18);
        vm.prank(alice); staking.withdraw(Q);
        assertEq(token.balanceOf(alice), 30_000_000e18 + due + Q, "paid whole, above the cap of the others");
        assertEq(_parkedTotal(), 0, "nothing parked");
    }

    // ── extremes of the room: 0, 1 wei, exactly the amount ──────────────────────────────────
    function test_ParkedAtTheExtremesOfTheRoom() public {
        uint256 due = _aliceWithTwelveOfReward();
        _setWallet(alice, W);                                        // room 0
        vm.prank(alice); staking.claimRewards();
        assertEq(_parked(alice), due, "room 0: all of it parked");
        _setWallet(alice, W - 1);                                    // room 1 wei
        vm.prank(alice); staking.claimRewards();
        assertEq(token.balanceOf(alice), W, "room 1: one wei delivered");
        uint256 left = _parked(alice);
        assertEq(left + 1, due, "room 1: the rest parked, to the wei");
        _setWallet(alice, W - left);                                 // room == exactly what is parked
        vm.prank(alice); staking.claimRewards();
        assertEq(token.balanceOf(alice), W, "room == parked: delivered whole");
        assertEq(_parked(alice), 0, "and nothing left");
        assertEq(_parkedTotal(), 0, "parkedTotal follows");
    }

    // ── META-META: blind sequences over three receivers, wallets filled and emptied at random ─
    // Pre-registered failures: (1) any call reverting with TransferFailed, InvariantBreached or
    // PaidIntoBreach; (2) cells != backing + excess + parkedTotal; (3) parkedTotal != sum of parked;
    // (On 1: the payer of a repay is funded first. A run of c5 failed here with TransferFailed from
    // the PULL of a payer holding less than it repaid, which is the token refusing the payer.)
    // (4) a capped wallet above W; (5) not solvent; (6) parked left after each receiver empties its
    // wallet and claims: once for what is due, then once per W still parked. (On 6: it said twice
    // until a review counted the steps. Fourteen of them can park more than 2 W for one receiver.)
    // One bit of the first seed, which no step reads by itself, opens half of the sequences on dust.
    // The other half starts on the empty book and still reaches every receiver, door and amount.
    function testFuzz_ParkedPlusDeliveredEqualsPaidForEveryReceiverAndEverySequence(uint256[14] memory seeds) public { _walk(seeds); }

    /// The same walk over six sequences, picked out of sixteen drawn because they get there: the walk
    /// above is green when no door of it ever settles emission on dust, and this one is not. The first
    /// starts on the empty book and the others on dust. Six, for the default gas limit.
    function test_TheWalkOfTheParkedSettlesEmissionOnDust() public {
        uint256 dust; uint256 openings;
        uint256 id = vm.snapshotState();
        uint8[6] memory pick = [1, 3, 4, 9, 10, 11];
        for (uint256 i; i < pick.length; ++i) {
            uint256[14] memory seeds;
            for (uint256 k; k < seeds.length; ++k) seeds[k] = uint256(keccak256(abi.encode(uint256(pick[i]), k)));
            (uint256 d, bool opened) = _walk(seeds);
            dust += d;
            if (opened) ++openings;
            vm.revertToState(id);
            vm.warp(_t); vm.roll(_b);
        }
        assertGt(dust, 0, "vacuous walk: no door settled a window of emission on dust");
        assertTrue(openings != 0 && openings != pick.length, "vacuous walk: every sequence opens the same way");
    }

    /// A book that weighs less than MIN_EMISSION_WEIGHT, where every window of emission is damped. No
    /// deposit makes one, being at least that weight: alice stakes the minimum, her lock runs out, and
    /// she withdraws all but r of it, 1 wei to 999 tokens, in every order of magnitude.
    function _openOnDust(uint256 s) internal {
        uint256 h = uint256(keccak256(abi.encode(s, "dust")));
        uint256 r = 1 + ((h >> 8) >> (h % 248)) % 999e18;
        _stake(alice, 1_000e18);
        _skip(90 days + 22);                                    // the lock, and eleven blocks of 2 s
        vm.prank(alice); staking.withdraw(1_000e18 - r);
        assertTrue(_onDust(), "setup: the opening is not on dust");
    }
    function _onDust() internal view returns (bool) {
        uint256 w = staking.totalBoostedEffective();
        return w != 0 && w < staking.MIN_EMISSION_WEIGHT();
    }

    /// dust: the steps that settled a window of emission while the book was on dust.
    function _walk(uint256[14] memory seeds) internal returns (uint256 dust, bool opened) {
        address[3] memory who = [alice, bob, carol];
        opened = (seeds[0] >> 7) & 1 == 1;
        if (opened) _openOnDust(seeds[0]);
        for (uint256 k; k < seeds.length; ++k) {
            uint256 s = seeds[k];
            address a = who[s % 3];
            uint256 op = (s >> 8) % 8;
            // deposit and borrow start at their minimum; withdraw and repay carry the single wei
            uint256 x = bound(s >> 16, op == 2 ? 1_000e18 : op == 5 ? 4_000e18 : 1, Q);
            bool ok = true; bytes memory ret;
            (bool damped, uint256 acc) = (_onDust(), staking.accRewardPerShare());
            if (op == 0) { _setWallet(a, bound(s >> 16, 0, W)); }
            else if (op == 1) { _skip(bound(s >> 16, 1 days, 400 days)); }
            // The payer is funded: a pull the depositor cannot cover is the payer's refusal, not a
            // payment's. Pre-registration corrected AFTER the c6 counterexample (step 2, op 2,
            // Staking__TransferFailed, solvent): `bound` wrapped the top-up below x. Same class as the
            // c5 repay correction.
            else if (op == 2) { uint256 b0 = token.balanceOf(a); if (b0 < x) _give(a, x - b0); vm.prank(a); (ok, ret) = address(staking).call(abi.encodeCall(staking.deposit, (x, 90))); }
            else if (op == 3) { vm.prank(a); (ok, ret) = address(staking).call(abi.encodeCall(staking.withdraw, (x))); }
            else if (op == 4) { vm.prank(a); (ok, ret) = address(staking).call(abi.encodeCall(staking.claimRewards, ())); }
            else if (op == 5) { vm.prank(a); (ok, ret) = address(staking).call(abi.encodeCall(staking.borrow, (x / 4))); }
            else if (op == 6) { _setWallet(a, x); vm.prank(a); (ok, ret) = address(staking).call(abi.encodeCall(staking.repay, (x))); }
            else { address c = NewStaking.holders(staking, address(token))[0]; _give(c, bound(x, 0, W - _min(W, token.balanceOf(c)))); }
            if (!ok) {
                bytes4 sel = bytes4(ret);
                assertTrue(sel != TRANSFER_FAILED && sel != INVARIANT && sel != PAID_INTO_BREACH,
                    string.concat("a payment reverted: step ", vm.toString(k), " op ", vm.toString(op), " selector ", vm.toString(bytes32(sel)), staking.isSolvent() ? " solvent" : " in breach"));
            }
            if (damped && staking.accRewardPerShare() > acc) ++dust;
            assertEq(_cells(), staking.backing() + _excess() + _parkedTotal(), "cells == book + excess + parked");
            assertEq(_parked(alice) + _parked(bob) + _parked(carol) + _parked(treasury), _parkedTotal(), "parkedTotal == sum");
            for (uint256 i; i < 3; ++i) assertLe(token.balanceOf(who[i]), W, "a wallet above the cap");
            assertTrue(staking.isSolvent(), "solvent");
        }
        _skip(1);
        for (uint256 i; i < 3; ++i) {
            uint256 parked = _parked(who[i]);
            if (parked == 0) continue;
            _setWallet(who[i], 0);
            vm.prank(who[i]); staking.claimRewards();            // adds what is due, in this second and no other
            assertGe(token.balanceOf(who[i]), _min(parked, W), "the parked is delivered first");
            for (uint256 n = (_parked(who[i]) + W - 1) / W; n != 0; --n) {
                parked = _parked(who[i]);
                _setWallet(who[i], 0);
                vm.prank(who[i]); staking.claimRewards();
                assertEq(token.balanceOf(who[i]), _min(parked, W), "a claim delivers a full wallet, or all that is left");
            }
            assertEq(_parked(who[i]), 0, "parked left after a claim per wallet of it");
        }
        assertEq(_cells(), staking.backing() + _excess() + _parkedTotal(), "cells == book + excess + parked, at the end");
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) { return a < b ? a : b; }

    // ── measurement, not a guard: what a settle with nothing due costs (run with --isolate -vv) ─
    function test_GasOfADoorWhoseSettleHasNothingDue() public {
        _stake(alice, 1_000_000e18);
        _give(alice, 1_000_000e18);
        vm.prank(alice);
        uint256 g = gasleft();
        staking.deposit(1_000_000e18, 90);                           // same second: due == 0
        emit log_named_uint("gas deposit, settle with due == 0", g - gasleft());
    }
}
