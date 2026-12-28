// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// A window is an instant in which code that is not the protocol's runs inside one of its doors: the
// token calls its reward tracker on every transfer, and a cell calls it when it opens.
//
//   W1  for every door and every window of it, a book that is solvent reads solvent:
//           backing() + CONSERVATION_DUST >= owed(),
//       and no transition of the book (emergency, write-off) starts there.
//   W2  for every door, every window and every amount g >= 0 that reaches a cell in it, the door ends
//       as it ends with g = 0: same result, positions, wallets, parked amounts, backing() and owed();
//       what the cells hold outside the book grows by g, to the wei.
//
// `conserves` is an equality: a claim that falls with no payment is refused as well. W2 is kept by
// custody, in the move that sees the money arrive (BlazePhoenixCustody.pull and pay).

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "./LiveTokenMock.sol";
import {NewStaking} from "./NewStaking.sol";
import {Pot} from "../Pot.sol";

/// Stands in the token's reward-tracker slot and runs one programme in each window of an armed door:
/// read the book, take and give back `loan`, send `calls` to the staking, pay `gift` to `cell`.
contract WindowTracker {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    LiveTokenMock internal immutable token;
    BlazePhoenixStaking internal staking;
    mapping(address => bool) public renounced;
    bool internal armed;
    bool internal busy;

    address internal cell;
    uint256 internal gift;
    uint256 internal loan;
    bytes[] internal calls;
    bytes32 internal slot;    // a word of the staking that falls by `less` in the first window
    uint256 internal less;

    bytes4[] public got;      // the answer to each call: its revert selector, 0xffffffff if it settled
    uint256 public windows;   // windows seen
    uint256 public short_;    // windows in which the book read short
    uint256 public given;     // what `cell` received

    constructor(LiveTokenMock t, BlazePhoenixStaking s) { token = t; staking = s; }

    function arm(address cell_, uint256 gift_, uint256 loan_, bytes[] memory calls_) external {
        (cell, gift, loan, windows, short_, given, less) = (cell_, gift_, loan_, 0, 0, 0, 0);
        delete calls;
        delete got;
        for (uint256 i; i < calls_.length; ++i) calls.push(calls_[i]);
        armed = true;
    }
    function lower(bytes32 slot_, uint256 less_) external { (slot, less) = (slot_, less_); }
    function disarm() external { armed = false; }
    function gotLength() external view returns (uint256) { return got.length; }

    function renounceShares() external { renounced[msg.sender] = true; _window(); }
    function debit(address) external view {}
    function ping(address, address, uint256) external { _window(); }

    function _window() private {
        if (!armed || busy) return;
        busy = true;
        ++windows;
        if (less != 0) { vm.store(address(staking), slot, bytes32(uint256(vm.load(address(staking), slot)) - less)); less = 0; }
        address low = Pot.at(staking, 0);                       // full, whatever the door pays
        if (loan != 0) { vm.prank(low); token.transfer(address(this), loan); }
        else if (!staking.isSolvent()) ++short_;
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = address(staking).call(calls[i]);
            got.push(ok ? bytes4(0xffffffff) : bytes4(ret));
        }
        if (loan != 0) token.transfer(low, loan);
        if (gift != 0 && token.balanceOf(cell) + gift <= token.walletCap()) { token.transfer(cell, gift); given += gift; }
        busy = false;
    }
}

contract ForeignWindowTest is Test {
    uint256 constant Q = 15_000_000e18;
    uint256 constant W = 25_000_000e18;
    uint256 constant BOOK = 0x33d60ae4ea70995b3598336e6d9a3bacf463b2a6d40580f8e2e464150874cffd;
    bytes4 constant GUARD = bytes4(keccak256("ReentrancyGuardReentrantCall()"));
    bytes4 constant SETTLED = 0xffffffff;

    LiveTokenMock token;
    BlazePhoenixStaking staking;
    WindowTracker tracker;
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
        staking.fundEmission(100_000_000e18);
        vm.stopPrank();
        address[4] memory who = [alice, bob, carol, keeper];
        for (uint256 i; i < 4; ++i) { vm.prank(who[i]); token.approve(address(staking), type(uint256).max); }
        // The tracker is switched on over cells that are already open.
        tracker = new WindowTracker(token, staking);
        token.setExempt(address(tracker), true);
        vm.prank(sink); token.transfer(address(tracker), 100_000_000e18);
        token.setRewardTracker(address(tracker));
    }

    // ── the instrument ──────────────────────────────────────────────────────────────────────
    function _skip(uint256 d) internal { _t += d; _b += 11; vm.warp(_t); vm.roll(_b); }
    function _setWallet(address who, uint256 a) internal {
        uint256 has = token.balanceOf(who);
        if (has > a) { vm.prank(who); token.transfer(sink, has - a); }
        else if (a > has) { vm.prank(sink); token.transfer(who, a - has); }
    }
    function _stake(address who, uint256 a, uint256 days_) internal { _setWallet(who, a); vm.prank(who); staking.deposit(a, days_); }
    function _parked(address who) internal view returns (uint256) {
        return uint256(vm.load(address(staking), keccak256(abi.encode(who, BOOK + 6))));
    }
    function _parkedTotal() internal view returns (uint256) { return uint256(vm.load(address(staking), bytes32(BOOK + 5))); }
    function _excess() internal view returns (uint256) { return uint256(vm.load(address(staking), bytes32(BOOK + 4))); }
    function _one(bytes memory c) internal pure returns (bytes[] memory a) { a = new bytes[](1); a[0] = c; }

    /// Alice staked, her lock lapsed, rewards of both kinds due, and an earlier reward parked for her
    /// (her wallet was full then; it is empty now). Bob is a borrower, so pure yield flows.
    function _aliceWithParked() internal returns (uint256 parked) {
        _stake(alice, Q, 90);
        _stake(bob, Q, 365);
        vm.prank(bob); staking.borrow(3_000_000e18);
        _skip(30 days);
        _setWallet(alice, W);
        vm.prank(alice); staking.claimRewards();
        _setWallet(alice, 0);
        parked = _parked(alice);
        assertGt(parked, 0, "setup: nothing parked for alice");
        _skip(90 days);
        assertGt(staking.pendingRewards(alice), 0, "setup: no emission due");
        assertGt(staking.pendingPureYield(alice), 0, "setup: no pure yield due");
        assertTrue(staking.isSolvent(), "setup: solvent");
    }

    // ── W1: no transition of the book starts inside a door ──────────────────────────────────
    function test_NoEmergencyStartsInsideThePaymentOfAParkedAmount() public {
        _aliceWithParked();
        tracker.arm(address(0), 0, 0, _one(abi.encodeCall(staking.tripBreaker, ())));
        vm.prank(alice); staking.claimRewards();
        tracker.disarm();
        assertGt(tracker.windows(), 0, "setup: the door had no window");
        for (uint256 i; i < tracker.gotLength(); ++i) assertTrue(tracker.got(i) != SETTLED, "the breaker settled inside a door");
        assertFalse(staking.emergencyMode(), "an emergency is open on a solvent book");
        assertEq(_parked(alice), 0, "the parked amount left");
    }

    /// The anchor of an emergency (rewards distributed up to it) is taken between doors, so an admin
    /// can always cancel an emergency of a solvent book. Alice's lock has lapsed: the pure-yield
    /// settle of the same door still moves the distributed side after the first payment.
    function test_AnEmergencyOfASolventBookIsCancelledWhateverADoorTriedInItsWindow() public {
        _aliceWithParked();
        tracker.arm(address(0), 0, 0, _one(abi.encodeCall(staking.tripBreaker, ())));
        vm.prank(alice); staking.claimRewards();
        tracker.disarm();
        if (!staking.emergencyMode()) { vm.prank(guardian); staking.declareEmergency(); }
        assertTrue(staking.isSolvent(), "solvent");
        vm.prank(admin); staking.cancelEmergency();
        assertFalse(staking.emergencyMode(), "cancelled");
    }

    /// A shortfall that is real while the window lasts: a whole cell is missing, more than the door
    /// has still to pay. The reading is true, so only the guard keeps the transition out of the door.
    /// Outside a door a shortfall of one token is enough for the breaker to open.
    function test_ARealShortfallInsideAWindowOpensNoEmergencyThereAndOneOutsideDoes() public {
        _aliceWithParked();
        tracker.arm(address(0), 0, W, _one(abi.encodeCall(staking.tripBreaker, ())));
        vm.prank(alice); staking.claimRewards();
        tracker.disarm();
        assertGt(tracker.gotLength(), 0, "setup: no window");
        for (uint256 i; i < tracker.gotLength(); ++i) assertEq(tracker.got(i), GUARD, "a transition inside a door is refused by the guard");
        assertFalse(staking.emergencyMode(), "no emergency");
        Pot.lose(staking, 1e18);
        staking.tripBreaker();
        assertTrue(staking.emergencyMode(), "a shortfall outside a door opens it");
    }

    function test_NoWriteOffStartsInsideAnEmergencyExit() public {
        _aliceWithParked();
        vm.prank(guardian); staking.declareEmergency();
        tracker.arm(address(0), 0, 0, _one(abi.encodeCall(staking.syncEquity, (bob))));
        vm.prank(alice); staking.emergencyWithdraw();
        tracker.disarm();
        assertGt(tracker.gotLength(), 0, "setup: no window");
        for (uint256 i; i < tracker.gotLength(); ++i) assertEq(tracker.got(i), GUARD, "syncEquity ran inside an exit");
        staking.syncEquity(bob);                                // outside a door: anyone
    }

    // ── W2, one door at a time: the same state run twice, with and without g ────────────────
    struct Seen { bool ok; bytes32 ret; uint256 outside; uint256 given; uint256 short_; uint256 windows; uint256[] w; }

    /// Every total of the book, and what each account has: wallet, parked, position, claims.
    function _words() internal view returns (uint256[] memory w) {
        address[5] memory who = [alice, bob, carol, keeper, treasury];
        w = new uint256[](20 + who.length * 9);
        w[0] = staking.backing(); w[1] = staking.owed(); w[2] = staking.totalStaked(); w[3] = staking.totalDebt();
        w[4] = staking.rewardReserve(); w[5] = staking.protocolReserve(); w[6] = staking.totalBadDebt();
        w[7] = staking.totalRewardDistributed(); w[8] = staking.totalRewardsPaid(); w[9] = staking.stakedOverdraw();
        w[10] = staking.totalBoostedEffective(); w[11] = staking.totalBoostedPure(); w[12] = staking.totalPositiveEquity();
        w[13] = staking.accRewardPerShare(); w[14] = staking.accPureYieldPerShare(); w[15] = _parkedTotal();
        w[16] = staking.totalUncollectedInterest(); w[17] = staking.totalLiquidations();
        w[18] = staking.emergencyMode() ? 1 : 0; w[19] = staking.activeLockerCount() << 128 | staking.activeBorrowerCount();
        for (uint256 i; i < who.length; ++i) {
            uint256 k = 20 + i * 9;
            w[k] = token.balanceOf(who[i]); w[k + 1] = _parked(who[i]);
            (uint256 s, uint256 d, , uint256 mb, uint256 h, , uint256 r, uint256 p, , , uint256 un, , , ) = staking.getUserInfo(who[i]);
            w[k + 2] = s; w[k + 3] = d; w[k + 4] = mb; w[k + 5] = h; w[k + 6] = r; w[k + 7] = p; w[k + 8] = un;
        }
    }

    /// Tokens in the cells that are nobody's: the excess, and what the next cell to open already holds.
    function _outside() internal view returns (uint256) { return Pot.held(staking) - Pot.book(staking) - _parkedTotal(); }

    function _run(address who, bytes memory data, uint256 g, address cell) internal returns (Seen memory r) {
        tracker.arm(cell, g, 0, new bytes[](0));
        vm.prank(who);
        bytes memory ret;
        (r.ok, ret) = address(staking).call(data);
        tracker.disarm();
        (r.ret, r.given, r.short_, r.windows) = (keccak256(ret), tracker.given(), tracker.short_(), tracker.windows());
        r.outside = _outside();
        r.w = _words();
    }

    /// Runs the door twice from the state it is called in and leaves the state of the run with g.
    function _twin(string memory door, address who, bytes memory data, uint256 g, address cell) internal returns (Seen memory b) {
        (bool sound, uint256 outside) = (staking.isSolvent(), _outside());
        uint256 id = vm.snapshotState();
        Seen memory a = _run(who, data, 0, cell);
        vm.revertToState(id);
        b = _run(who, data, g, cell);
        string memory at = string.concat(door, ", g = ", vm.toString(g));
        assertEq(b.ok, a.ok, string.concat("W2: the result changed with an inflow: ", at));
        assertEq(b.ret, a.ret, string.concat("W2: the answer changed: ", at));
        for (uint256 i; i < a.w.length; ++i) {
            if (a.w[i] != b.w[i]) assertEq(b.w[i], a.w[i], string.concat("W2: word ", vm.toString(i), " moved with an inflow: ", at));
        }
        assertEq(a.outside, outside, string.concat("W2: with no inflow, what the door moves is not what it books: ", door));
        assertEq(b.outside, a.outside + b.given, string.concat("W2: g is not outside the book to the wei: ", at));
        if (sound && staking.isSolvent()) assertEq(a.short_ + b.short_, 0, string.concat("W1: a solvent book read short in a window: ", at));
    }

    /// One door against every amount (one wei, both sides of CONSERVATION_DUST, more) and every cell,
    /// the next one to open included. A cell with no room for one wei in any window has none for more.
    /// The door has to settle, and an amount has to arrive.
    function _everyAmountEveryCell(string memory door, address who, bytes memory data) internal {
        uint256[5] memory g = [uint256(1), 1e10, 1e10 + 1, 1e18, 1_000_000e18];
        uint256 n = Pot.opened(staking);
        uint256 arrived;
        for (uint256 c; c <= n; ++c) {
            address cell = Pot.at(staking, c);
            for (uint256 i; i < 5; ++i) {
                uint256 id = vm.snapshotState();
                Seen memory b = _twin(door, who, data, g[i], cell);
                assertTrue(b.ok, string.concat("setup: the door is refused: ", door));
                assertGt(b.windows, 0, string.concat("setup: no window: ", door));
                vm.revertToState(id);
                if (b.given == 0) break;
                arrived += b.given;
            }
        }
        assertGt(arrived, 0, string.concat("setup: nothing arrived: ", door));
    }

    /// Three stakes, two of them with a lapsed lock, a borrower, and an amount parked for alice.
    function _world() internal {
        _stake(carol, Q, 90);
        _aliceWithParked();
        _setWallet(bob, 5_000_000e18);
        _setWallet(keeper, Q);
    }

    function test_AnInflowInsideADoorThatTakesOrLendsIsOutsideTheBookToTheWei() public {
        _world();
        _everyAmountEveryCell("repay", bob, abi.encodeCall(staking.repay, (1_000_000e18)));
        _everyAmountEveryCell("deposit", keeper, abi.encodeCall(staking.deposit, (Q, 90)));   // opens a cell
        _everyAmountEveryCell("fundEmission", admin, abi.encodeCall(staking.fundEmission, (35_000_000e18)));
        _everyAmountEveryCell("borrow", bob, abi.encodeCall(staking.borrow, (1_000_000e18)));
        _everyAmountEveryCell("repay all", bob, abi.encodeCall(staking.repay, (type(uint256).max)));
        _everyAmountEveryCell("lock", alice, abi.encodeCall(staking.lock, (365)));
    }

    function test_AnInflowInsideADoorThatPaysIsOutsideTheBookToTheWei() public {
        _world();
        _everyAmountEveryCell("claimRewards", alice, abi.encodeCall(staking.claimRewards, ()));
        _everyAmountEveryCell("claimPureYield", alice, abi.encodeCall(staking.claimPureYield, ()));
        _everyAmountEveryCell("withdraw", alice, abi.encodeCall(staking.withdraw, (Q)));
        _everyAmountEveryCell("withdraw 1 wei", alice, abi.encodeCall(staking.withdraw, (1)));
        _everyAmountEveryCell("pokeExpiredLock", keeper, abi.encodeCall(staking.pokeExpiredLock, (alice)));
    }

    function test_AnInflowInsideAnEmergencyExitOrAReserveWithdrawalIsOutsideTheBookToTheWei() public {
        _world();
        uint256 id = vm.snapshotState();
        vm.prank(guardian); staking.declareEmergency();
        _everyAmountEveryCell("emergencyWithdraw", alice, abi.encodeCall(staking.emergencyWithdraw, ()));
        _everyAmountEveryCell("emergencyWithdraw of a borrower", bob, abi.encodeCall(staking.emergencyWithdraw, ()));
        vm.revertToState(id);
        vm.prank(bob); staking.claimRewards();                  // bob's interest is collected
        _everyAmountEveryCell("withdrawReserve", admin, abi.encodeCall(staking.withdrawReserve, (type(uint256).max)));
    }

    function test_AnInflowInsideTheSweepOfTheProgrammeIsOutsideTheBookToTheWei() public {
        uint256 end = staking.emissionEnd();
        vm.warp(end - 90 days);                                 // nobody staked before: a residue to sweep
        _stake(alice, 1_000e18, 90);
        vm.warp(end + 1);
        _everyAmountEveryCell("sweepUndistributedEmission", admin, abi.encodeCall(staking.sweepUndistributedEmission, ()));
    }

    /// Bob's interest carries his position past the threshold, then past his stake: a liquidation
    /// that pays a bonus, one that books bad debt, and the door that absorbs it.
    function test_AnInflowInsideALiquidationOrARecapitalisationIsOutsideTheBookToTheWei() public {
        _stake(alice, Q, 365);
        _stake(bob, Q, 365);
        uint256 loan = staking.maxBorrowOf(bob);
        vm.prank(bob); staking.borrow(loan);
        uint256 perYear = loan * staking.currentInterestRateBps() / 10_000;
        _skip((Q - loan * 1025 / 1000) * 365 days / perYear);
        _setWallet(keeper, 0);
        _everyAmountEveryCell("liquidate", keeper, abi.encodeCall(staking.liquidate, (bob)));
        _skip(40 * 365 days);
        vm.prank(keeper); staking.liquidate(bob);
        assertGt(staking.totalBadDebt(), 0, "setup: no bad debt");
        _setWallet(keeper, W);
        _everyAmountEveryCell("absorbBadDebt", keeper, abi.encodeCall(staking.absorbBadDebt, (type(uint256).max)));
    }

    /// A deposit credits what the depositor sent. What reaches the cells inside it, below or above
    /// CONSERVATION_DUST, is credited to nobody: every staker leaves with its own amount, and what is
    /// left in the cells is the reserve and the inflow.
    function test_ADepositCreditsItsOwnAmountAndNothingThatArrivesInsideIt() public {
        uint256[4] memory g = [uint256(1), 1e10, 1e10 + 1, 7e18];
        _stake(alice, Q, 90);
        for (uint256 i; i < 4; ++i) {
            uint256 id = vm.snapshotState();
            uint256 a = 2_000_000e18;
            _setWallet(bob, a);
            (uint256 backing, uint256 staked, uint256 excess) = (staking.backing(), staking.totalStaked(), _excess());
            tracker.arm(Pot.cell(staking), g[i], 0, new bytes[](0));
            vm.prank(bob); staking.deposit(a, 90);
            tracker.disarm();
            assertGe(tracker.given(), g[i], "setup: nothing arrived");
            (uint256 s, , , , , , , , , , , , , ) = staking.getUserInfo(bob);
            assertEq(s, a, "bob is credited with what he sent");
            assertEq(staking.totalStaked() - staked, a, "so is the total");
            assertEq(staking.backing() - backing, a, "and the backing");
            assertEq(_excess() - excess, tracker.given(), "the inflow is excess to the wei");
            _skip(91 days);
            // the first exit sweeps the other lapsed lock and pays what it earned: read both before it
            (uint256 dueA, uint256 dueB) = (staking.pendingRewards(alice), staking.pendingRewards(bob));
            vm.prank(alice); staking.withdraw(Q);
            vm.prank(bob); staking.withdraw(a);
            assertEq(token.balanceOf(alice), Q + dueA, "alice leaves with her own");
            assertEq(token.balanceOf(bob), a + dueB, "bob leaves with his own");
            assertEq(Pot.held(staking), staking.backing() + excess + tracker.given(), "the cells keep the reserve and the inflow");
            vm.revertToState(id);
        }
    }

    // ── the other side of the equality ──────────────────────────────────────────────────────
    /// A claim that falls with no payment is refused like a shortfall: the emission reserve is lowered
    /// inside a deposit, by CONSERVATION_DUST and by one wei more.
    function test_AClaimThatFallsWithNoPaymentIsRefused() public {
        _setWallet(alice, Q);
        vm.record();
        uint256 reserve = staking.rewardReserve();
        (bytes32[] memory slot, ) = vm.accesses(address(staking));
        tracker.arm(address(0), 0, 0, new bytes[](0));
        tracker.lower(slot[0], 1e10 + 1);
        vm.prank(alice);
        vm.expectRevert(BlazePhoenixStaking.Staking__InvariantBreached.selector);
        staking.deposit(Q, 90);
        tracker.arm(address(0), 0, 0, new bytes[](0));
        tracker.lower(slot[0], 1e10);
        vm.prank(alice); staking.deposit(Q, 90);
        tracker.disarm();
        assertEq(reserve - staking.rewardReserve(), 1e10, "setup: the reserve did not fall in the window");
    }

    // ── META-META: blind sequences, every door run twice ────────────────────────────────────
    // Pre-registered failures, for any sequence of 10 steps, any door, any amount from 0 to the whole
    // room of any cell (the next one to open included): (1) a result, an answer, a total, a wallet, a
    // parked amount or a position that differs between the run with g and the run with 0; (2) g not
    // outside the book to the wei, or anything set aside by the run with 0; (3) a window in which a
    // book solvent before and after the door reads short; (4) backing() that is not what the live
    // cells hold less the excess and the parked (Pot.book); (5) a shape that is not
    // ceil(sum / cellCap) live cells; (6) an emergency.
    // One bit of the first seed, which no step reads by itself, opens half of the sequences on dust.
    // The other half starts on the empty book and still reaches every holder, door and amount.
    function testFuzz_EveryDoorEndsAsWithoutTheInflow(uint256[10] memory seeds) public { _walk(seeds); }

    /// The same walk over six sequences, picked out of sixteen drawn because they get there: the walk
    /// above is green when no door of it ever settles emission on dust, and this one is not. The first
    /// starts on the empty book and the others on dust. Six, for the default gas limit.
    function test_TheWalkOfEveryDoorSettlesEmissionOnDust() public {
        uint256 dust; uint256 openings;
        uint256 id = vm.snapshotState();
        uint8[6] memory pick = [1, 3, 4, 9, 10, 11];
        for (uint256 i; i < pick.length; ++i) {
            uint256[10] memory seeds;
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

    /// The repayment that settles a window of emission on dust, against every amount and every cell. The
    /// walk above draws one in thousands of doors, so the book is scripted: alice borrows the minimum
    /// against the least stake that carries it, and a year past her lock the interest has taken her
    /// weight under MIN_EMISSION_WEIGHT. No stake leaves while its loan is open, so nothing else does,
    /// and no borrow settles such a window: on dust nobody has room for a loan of the minimum.
    function test_ARepaymentThatSettlesEmissionOnDustEndsAsWithoutTheInflow() public {
        _stake(alice, 2_000e18, 90);
        vm.prank(alice); staking.borrow(1_000e18);
        _skip(455 days);
        vm.prank(alice); staking.claimRewards();                // past the lock, she weighs her net stake
        _skip(1 days);
        assertTrue(_onDust(), "setup: the book is not on dust");
        _everyAmountEveryCell("repay on dust", alice, abi.encodeCall(staking.repay, (1)));

        // the window it settles is the schedule times w / MIN_EMISSION_WEIGHT, and no more
        (uint256 w, uint256 acc) = (staking.totalBoostedEffective(), staking.accRewardPerShare());
        uint256 window = staking.emittedAt(_t) - staking.emittedAt(staking.lastRewardTime());
        assertGt(window, 0, "setup: the window is empty");
        (, uint256 debt,,,,,,,,,,,,) = staking.getUserInfo(alice);
        vm.prank(alice); staking.repay(1);
        assertEq(staking.accRewardPerShare() - acc, window * w / staking.MIN_EMISSION_WEIGHT() * 1e18 / w,
            "the window of the repayment was not damped");
        (, uint256 left,,,,,,,,,,,,) = staking.getUserInfo(alice);
        assertEq(left, debt - 1, "the wei was not repaid");
    }

    /// A book that weighs less than MIN_EMISSION_WEIGHT, where every window of emission is damped. No
    /// deposit makes one, being at least that weight: alice stakes the minimum, her lock runs out, and
    /// she withdraws all but r of it, 1 wei to 999 tokens, in every order of magnitude.
    function _openOnDust(uint256 s) internal {
        uint256 h = uint256(keccak256(abi.encode(s, "dust")));
        uint256 r = 1 + ((h >> 8) >> (h % 248)) % 999e18;
        _stake(alice, 1_000e18, 90);
        _skip(90 days + 22);                                    // the lock, and eleven blocks of 2 s
        vm.prank(alice); staking.withdraw(1_000e18 - r);
        assertTrue(_onDust(), "setup: the opening is not on dust");
    }
    function _onDust() internal view returns (bool) {
        uint256 w = staking.totalBoostedEffective();
        return w != 0 && w < staking.MIN_EMISSION_WEIGHT();
    }

    /// dust: the doors that settled a window of emission while the book was on dust.
    function _walk(uint256[10] memory seeds) internal returns (uint256 dust, bool opened) {
        address[3] memory who = [alice, bob, carol];
        opened = (seeds[0] >> 7) & 1 == 1;
        if (opened) _openOnDust(seeds[0]);
        for (uint256 k; k < seeds.length; ++k) {
            uint256 s = seeds[k];
            address a = who[s % 3];
            uint256 op = (s >> 8) % 7;
            // deposit and borrow start at their minimum; withdraw and repay carry the single wei
            uint256 x = bound(s >> 16, op == 2 ? 1_000e18 : op == 6 ? 4_000e18 : 1, Q);
            if (op == 0) { _setWallet(a, bound(s >> 16, 0, W)); continue; }
            if (op == 1) { _skip(bound(s >> 16, 1 days, 200 days)); continue; }
            if (op == 2 || op == 5) { if (token.balanceOf(a) < x) _setWallet(a, x); }
            bytes memory data = op == 2 ? abi.encodeCall(staking.deposit, (x, 90))
                : op == 3 ? abi.encodeCall(staking.withdraw, (x))
                : op == 4 ? abi.encodeCall(staking.claimRewards, ())
                : op == 5 ? abi.encodeCall(staking.repay, (x))
                : abi.encodeCall(staking.borrow, (x / 4));
            uint256 h = uint256(keccak256(abi.encode(s)));
            address cell = Pot.at(staking, h % (Pot.opened(staking) + 1));
            uint256 g = ((h >> 8) >> (h % 248)) % (W + 1);      // every order of magnitude, 0 included
            (bool damped, uint256 acc) = (_onDust(), staking.accRewardPerShare());
            _twin(string.concat("step ", vm.toString(k), " op ", vm.toString(op)), a, data, g, cell);
            if (damped && staking.accRewardPerShare() > acc) ++dust;
            assertEq(Pot.live(staking), Pot.needed(staking), "shape");
            assertFalse(staking.emergencyMode(), "no emergency");
        }
    }
}
