// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {LiveCreator} from "./LiveCreator.sol";
import {Test, console2} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {Pot} from "../Pot.sol";

interface IBzpx {
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
    function maxWalletBps() external view returns (uint16);
    function rewardTracker() external view returns (address);
    function exemptFromMaxWallet(address) external view returns (bool);
}

/// The token calls `debit` on its tracker in every transfer and does not catch it: a tracker that
/// refuses stops the whole token. That is the one switch by which BZPX can freeze.
contract RefusingTracker {
    error Frozen();
    function renounceShares() external {}
    function debit(address) external pure { revert Frozen(); }
}

// The live BZPX on Base, at the block the other fork suite uses. Two questions it left open: funding
// by an ordinary wallet, which the token holds to 25M, and a token that freezes with money inside.
// Skipped without DRPC_KEY.
contract BzpxFrozenAndTranchesForkTest is LiveCreator {
    IBzpx   internal constant T = IBzpx(0x2a05F61D75B0ef417B25D321Da86a420aE4A6222);
    address internal creator;
    uint256 internal constant BLOCK = 73429632;
    uint256 internal constant BOOK = uint256(keccak256("blazephoenix.staking.custody")) - 1;
    bytes32 internal constant GUARDIAN = keccak256("GUARDIAN_ROLE");

    BlazePhoenixStaking internal s;
    uint256 internal cap;
    address internal admin    = makeAddr("fork-plain-admin");     // no exemption: an ordinary wallet
    address internal treasury = makeAddr("fork-plain-treasury");
    address internal alice    = makeAddr("fork-freeze-alice");
    address internal bob      = makeAddr("fork-freeze-bob");
    address internal dave     = makeAddr("fork-freeze-dave");
    bytes32 internal trackerSlot; bytes32 internal trackerWas;

    function setUp() public {
        string memory key = vm.envOr("DRPC_KEY", string(""));
        if (bytes(key).length == 0) { vm.skip(true); return; }
        vm.createSelectFork(string.concat("https://lb.drpc.live/base/", key), BLOCK);
        creator = _creator(address(T));
        cap = T.totalSupply() * T.maxWalletBps() / 10_000;
        assertEq(cap, 25_000_000e18, "setup: the live cap is 25M");
        assertFalse(T.exemptFromMaxWallet(admin), "setup: the funder is held to the cap");
        deal(address(T), creator, 400_000_000e18);
        vm.startPrank(admin);
        s = new BlazePhoenixStaking(address(T), treasury, cap);
        T.approve(address(s), type(uint256).max);
        vm.stopPrank();
    }
    function _give(address to, uint256 a) internal { vm.prank(creator); T.transfer(to, a); }
    function _parked(address who) internal view returns (uint256) { return uint256(vm.load(address(s), keccak256(abi.encode(who, BOOK + 6)))); }
    function _stake(address who, uint256 a, uint256 d) internal {
        _give(who, a);
        vm.startPrank(who); T.approve(address(s), type(uint256).max); s.deposit(a, d); vm.stopPrank();
    }
    /// A door that must open: its own sentence says which one did not, instead of the error of the contract.
    function _does(address who, bytes memory data, string memory why) internal { vm.prank(who); (bool ok, ) = address(s).call(data); assertTrue(ok, why); }
    function _on(uint256 dt) internal { vm.warp(vm.getBlockTimestamp() + dt); vm.roll(vm.getBlockNumber() + dt * 5 + 11); }

    // ── tranches from an ordinary wallet ────────────────────────────────────────────────────────
    function test_FORK_AnOrdinaryWalletFundsTheProgrammeInTranchesOf25M_AndNotOneWeiMoreInOne() public {
        uint256 funded;
        for (uint256 i; i < 6; ++i) {
            uint256 part = i < 5 ? cap : 10_000_000e18;
            _give(admin, part);
            if (part == cap) {
                vm.prank(creator); (bool more, ) = address(T).call(abi.encodeCall(IBzpx.transfer, (admin, 1)));
                assertFalse(more, "the live token refuses one wei over the cap");
                vm.expectRevert(BlazePhoenixStaking.Staking__TransferFailed.selector);
                vm.prank(admin); s.fundEmission(cap + 1);
                assertEq(T.balanceOf(admin), cap, "a refused tranche moves nothing");
            }
            _does(admin, abi.encodeCall(s.fundEmission, (part)), "an ordinary wallet funds the next tranche");
            funded += part;
            assertEq(T.balanceOf(admin), 0, "the wallet is empty for the next one");
            assertEq(s.totalEmissionFunded(), funded, "funded"); assertEq(s.backing(), funded, "backing");
            assertEq(Pot.live(s), i + 1, "a cell a tranche");
            for (uint256 k; k <= i; ++k) assertLe(T.balanceOf(Pot.at(s, k)), cap, "no cell above the live cap");
        }
        assertEq(funded, 135_000_000e18, "the whole programme");
        _give(admin, 1);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        vm.prank(admin); s.fundEmission(1);
    }

    // ── the token freezes with money inside ─────────────────────────────────────────────────────
    function _tracker(address to) internal {
        for (uint256 slot; slot < 64; ++slot) {
            uint256 was = uint256(vm.load(address(T), bytes32(slot)));
            for (uint256 at; at <= 96; at += 8) {
                if ((was >> at) & type(uint160).max != 0) continue;
                vm.store(address(T), bytes32(slot), bytes32(was | (uint256(uint160(to)) << at)));
                if (T.rewardTracker() == to) { trackerSlot = bytes32(slot); trackerWas = bytes32(was); return; }
            }
            vm.store(address(T), bytes32(slot), bytes32(was));
        }
        revert("setup: the tracker slot was not found");
    }
    function _moves() internal returns (bool ok) {
        vm.prank(creator); (ok, ) = address(T).call(abi.encodeCall(IBzpx.transfer, (address(0xCAFE), 1)));
    }

    function test_FORK_AFrozenToken_ClosesWhatPullsParksWhatPays_AndAnEmergencyReturnsEverythingOnceItThaws() public {
        _give(admin, cap); vm.prank(admin); s.fundEmission(cap);
        _stake(alice, 15_000_000e18, 90); _stake(bob, 3_000_000e18, 90); _stake(dave, 1_000_000e18, 90);
        uint256 loan = s.maxBorrowOf(bob);
        assertEq(loan, 1_000_000e18 * 3 / 2, "setup: half of the stake");
        vm.prank(bob); s.borrow(loan);
        _on(30 days);
        _give(dave, 1_000e18); _give(admin, 10);
        assertTrue(_moves(), "setup: the token moves");
        _tracker(address(new RefusingTracker()));
        assertFalse(_moves(), "setup: the token is frozen");

        // what pulls is closed, by the custody's own error; the clock of the debt is not
        bytes4 no = BlazePhoenixStaking.Staking__TransferFailed.selector;
        vm.expectRevert(no); vm.prank(dave); s.deposit(1_000e18, 90);
        vm.expectRevert(no); vm.prank(bob); s.repay(1);
        vm.expectRevert(no); vm.prank(admin); s.fundEmission(10);
        uint256 health = s.healthFactor(bob);
        _on(60 days);
        assertLt(s.healthFactor(bob), health, "the loan still pays interest while it cannot be repaid");

        // what pays settles, and waits for its owner
        uint256 due = s.pendingRewards(dave) + s.pendingPureYield(dave);
        uint256 had = T.balanceOf(dave);
        _does(dave, abi.encodeCall(s.claimRewards, ()), "a claim settles while the token is frozen");
        assertGt(due, 0, "setup: something was due");
        assertEq(_parked(dave), due, "the whole claim waits"); assertEq(T.balanceOf(dave), had, "and nothing reached the wallet");
        _does(alice, abi.encodeCall(s.withdraw, (5_000_000e18)), "an exit settles while the token is frozen");
        uint256 aliceWaits = _parked(alice);
        assertGe(aliceWaits, 5_000_000e18, "the principal waits with the reward");

        // the emergency needs a guardian, and nobody is born one
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, admin, GUARDIAN));
        vm.prank(admin); s.declareEmergency();
        vm.prank(admin); s.grantRole(GUARDIAN, admin);
        vm.prank(admin); s.declareEmergency();
        uint256 index = s.accInterestPerDebt();
        (uint256 st, uint256 debt,,,,,,,,,,,,) = s.getUserInfo(bob);   // the stored stake, before the ninety days of interest
        health = s.healthFactor(bob);
        _on(365 days);
        _does(dave, abi.encodeCall(s.emergencyWithdraw, ()), "a creditor leaves the emergency of a frozen token");
        assertEq(s.accInterestPerDebt(), index, "a year of emergency charges nothing");
        assertEq(s.healthFactor(bob), health, "and moves no health");
        assertEq(_parked(dave), due + 1_000_000e18, "a creditor's principal waits with the claim");
        _does(bob, abi.encodeCall(s.emergencyWithdraw, ()), "and so does a borrower");
        uint256 bobWaits = _parked(bob);
        assertGt(bobWaits, 0, "a borrower leaves without repaying"); assertLe(bobWaits, st - debt, "with the stake less the loan");
        assertGe(bobWaits, (st - debt) * 99 / 100, "less only the interest of ninety days");
        assertEq(T.balanceOf(dave), had, "still nothing moves"); assertTrue(s.isSolvent(), "solvent");

        // the thaw: a second exit pays, to the wei; so does a claim once the emergency is cancelled
        vm.store(address(T), trackerSlot, trackerWas);
        assertTrue(_moves(), "setup: the token moves again");
        uint256 b0 = T.balanceOf(bob);
        vm.prank(dave); s.emergencyWithdraw(); vm.prank(bob); s.emergencyWithdraw();
        assertEq(T.balanceOf(dave), had + due + 1_000_000e18, "dave has the claim and the principal");
        assertEq(T.balanceOf(bob), b0 + bobWaits, "bob has what waited");
        vm.expectRevert(BlazePhoenixStaking.Staking__EmergencyActive.selector);
        vm.prank(alice); s.claimRewards();
        vm.startPrank(admin); s.cancelEmergency(); s.unpause(); vm.stopPrank();
        uint256 a0 = T.balanceOf(alice); uint256 more = s.pendingRewards(alice) + s.pendingPureYield(alice);
        vm.prank(alice); s.claimRewards();
        assertEq(T.balanceOf(alice), a0 + aliceWaits + more, "alice has what waited and what she earned since");
        assertEq(_parked(alice) + _parked(bob) + _parked(dave), 0, "nobody waits any more");
        vm.prank(alice); s.withdraw(10_000_000e18);
        assertEq(s.totalStaked(), 0, "everybody is out"); assertEq(Pot.book(s), s.backing(), "the cells are the backing");
        console2.log("interest-free loan kept by the borrower", loan);
    }
}
