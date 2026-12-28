// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// The 135M emission funded in tranches, by push: `fundEmission(amount)` as many times as the funder
// likes, in parts of any size.
//
//   T1  for every split p_1..p_N of any F <= TOTAL_REWARDS, in any order and at any time:
//         totalEmissionFunded == sum p_i   and   rewardReserve + totalRewardDistributed == sum p_i
//       (with no borrower and no sweep: a funded token is in the reserve or distributed, never else)
//   T2  for every tranche a:  totalEmissionFunded + a > TOTAL_REWARDS  =>  refused with
//       Staking__CapExceeded before any token moves.
//   T3  the curve is a function of time, not of the funding: with the reserve never short of the
//       window it has to pay, the accumulator and every payment are the same to the wei whether
//       the 135M came in 1 tranche or in 135.
//   T4  a window the reserve could not pay is capped at what the reserve held; the tranche that
//       arrives later pays nothing back for it, and no stake ever waits for funding.

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock} from "./LiveTokenMock.sol";
import {NewStaking} from "./NewStaking.sol";

contract EmissionTranchesTest is Test {
    uint256 constant STAKE    = 15_000_000e18;
    uint256 constant W        = 25_000_000e18;    // token wallet cap: 1e27 * 250 / 10 000
    uint256 constant EMISSION = 135_000_000e18;   // the published budget, as a literal
    uint256 constant T0       = 1_900_000_000;

    LiveTokenMock token;
    address admin = address(0xA11CE);     // the funder: holds what it is about to push
    address treasury = address(0x713A5);
    address sink = address(0x51);         // exempt, stands for the pool: where wallets empty to
    address alice = address(0x1);
    address bob = address(0x2);

    uint256 _t = T0;
    uint256 _b = 1;

    function setUp() public {
        vm.warp(T0);
        token = new LiveTokenMock();
        token.setExempt(admin, true);
        token.setExempt(sink, true);
        token.mint(alice, STAKE);
        token.mint(bob, STAKE);
        token.mint(sink, 1_000_000_000e18 - 2 * STAKE);   // supply 1e27 -> cap 25M
        assertEq(token.walletCap(), W, "the mock's cap is the live one");
    }

    /// A fresh staking and a funder holding exactly `hold` (the supply, and so the cap, unchanged).
    function _deploy(uint256 hold) internal returns (BlazePhoenixStaking s) {
        vm.prank(admin);
        s = NewStaking.make(address(token), treasury, W);
        address[3] memory who = [admin, alice, bob];
        for (uint256 i; i < 3; ++i) { vm.prank(who[i]); token.approve(address(s), type(uint256).max); }
        uint256 has = token.balanceOf(admin);
        if (has > hold) { vm.prank(admin); token.transfer(sink, has - hold); }
        if (has < hold) { vm.prank(sink);  token.transfer(admin, hold - has); }
    }

    function _fund(BlazePhoenixStaking s, uint256 a) internal { vm.prank(admin); s.fundEmission(a); }

    function _to(uint256 t) internal { _t = t; _b += 11; vm.warp(_t); vm.roll(_b); }

    function _empty(address who) internal {
        uint256 b = token.balanceOf(who);
        vm.prank(who); token.transfer(sink, b);
    }

    /// `n` parts, each above zero, summing to `total`; unequal, drawn from `seed`.
    function _split(uint256 total, uint256 n, uint256 seed) internal pure returns (uint256[] memory p) {
        p = new uint256[](n);
        uint256[] memory w = new uint256[](n);
        uint256 sumW;
        for (uint256 i; i < n; ++i) { w[i] = 1 + uint256(keccak256(abi.encode(seed, i))) % 1_000; sumW += w[i]; }
        uint256 left = total;
        for (uint256 i; i + 1 < n; ++i) { p[i] = total * w[i] / sumW; left -= p[i]; }
        p[n - 1] = left;
    }

    /// T1 and the custody read: the book after funding `total`, whatever the split was.
    function _assertFunded(BlazePhoenixStaking s, uint256 total, string memory tag) internal view {
        assertEq(s.totalEmissionFunded(), total, string.concat(tag, ": funded is not the sum of the tranches"));
        assertEq(s.rewardReserve() + s.totalRewardDistributed(), total, string.concat(tag, ": a funded token left the reserve unpaid"));
        address[] memory h = NewStaking.holders(s, address(token));
        uint256 sum;
        for (uint256 i; i < h.length; ++i) {
            assertLe(token.balanceOf(h[i]), W, string.concat(tag, ": a cell above the token cap"));
            sum += token.balanceOf(h[i]);
        }
        assertEq(sum, s.backing(), string.concat(tag, ": backing() is not what the cells hold"));
        assertTrue(s.isSolvent(), string.concat(tag, ": not solvent"));
    }

    // ── T1: N equal tranches, N in {1, 6, 27, 135} ──────────────────────────────────────────
    function test_TheEmissionFundsInOneSixTwentySevenOrOneHundredThirtyFiveEqualTranches() public {
        uint256[4] memory ns = [uint256(1), 6, 27, 135];
        for (uint256 k; k < 4; ++k) {
            BlazePhoenixStaking s = _deploy(EMISSION);
            uint256 part = EMISSION / ns[k];
            assertEq(part * ns[k], EMISSION, "the four counts divide the budget exactly");
            for (uint256 i; i < ns[k]; ++i) {
                _fund(s, part);
                _assertFunded(s, part * (i + 1), vm.toString(ns[k]));
            }
            assertEq(s.rewardReserve(), EMISSION, "the reserve is the whole budget");
            assertEq(s.backing(), EMISSION, "custody holds the whole budget");
            assertEq(NewStaking.holders(s, address(token)).length, 6, "135M at 25M a cell is six cells, for every N");
            assertEq(token.balanceOf(admin), 0, "the funder paid exactly the budget");
        }
    }

    // ── T1: N unequal tranches ──────────────────────────────────────────────────────────────
    function test_TheEmissionFundsInSixTwentySevenOrOneHundredThirtyFiveUnequalTranches() public {
        uint256[3] memory ns = [uint256(6), 27, 135];
        for (uint256 k; k < 3; ++k) {
            BlazePhoenixStaking s = _deploy(EMISSION);
            uint256[] memory p = _split(EMISSION, ns[k], 0xB1A2E + k);
            uint256 run;
            bool unequal;
            for (uint256 i; i < ns[k]; ++i) {
                if (p[i] != p[0]) unequal = true;
                _fund(s, p[i]);
                run += p[i];
                _assertFunded(s, run, vm.toString(ns[k]));
            }
            assertTrue(unequal, "the split is not an equal one");
            assertEq(run, EMISSION, "the parts sum to the budget");
            assertEq(s.rewardReserve(), EMISSION, "the reserve is the whole budget");
            assertEq(NewStaking.holders(s, address(token)).length, 6, "six cells, for every split");
        }
    }

    /// T1 and T2, blind: any count, any split, any total up to the budget; then what is left to
    /// the wei settles and one wei more is refused.
    function testFuzz_AnySplitOfAnyTotalFundsToTheSameBookAndTheBudgetClosesToTheWei(uint256 seed, uint8 n_, uint256 total)
        public
    {
        uint256 n = 1 + uint256(n_) % 135;
        total = bound(total, n, EMISSION);
        BlazePhoenixStaking s = _deploy(EMISSION);
        uint256[] memory p = _split(total, n, seed);
        for (uint256 i; i < n; ++i) if (p[i] != 0) _fund(s, p[i]);
        _assertFunded(s, total, "fuzz");
        assertEq(s.rewardReserve(), total, "the reserve is the sum of the tranches");
        uint256 left = EMISSION - total;
        vm.prank(sink); token.transfer(admin, 1);          // the funder can afford the wei too much
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        vm.prank(admin); s.fundEmission(left + 1);
        if (left != 0) _fund(s, left);
        _assertFunded(s, EMISSION, "fuzz, closed");
    }

    // ── T2: the tranche that lifts the total above the budget ───────────────────────────────
    function test_ATrancheThatLiftsTheTotalAboveTheBudgetIsRefusedBeforeAnyTransfer() public {
        BlazePhoenixStaking s = _deploy(EMISSION);
        _fund(s, 100_000_000e18);
        _fund(s, 34_000_000e18);
        // No allowance left: a contract that pulled first would fail on the transfer, with another
        // error. The refusal is the budget's, so it was read before any token was asked to move.
        vm.prank(admin); token.approve(address(s), 0);
        uint256 funderBefore = token.balanceOf(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        vm.prank(admin); s.fundEmission(1_000_000e18 + 1);
        assertEq(token.balanceOf(admin), funderBefore, "a refused tranche moved tokens");
        _assertFunded(s, 134_000_000e18, "refused");
        // The same amount less one wei is the budget exactly: only the allowance stands in its way.
        vm.expectRevert(BlazePhoenixStaking.Staking__TransferFailed.selector);
        vm.prank(admin); s.fundEmission(1_000_000e18);
        vm.prank(admin); token.approve(address(s), type(uint256).max);
        _fund(s, 1_000_000e18);
        _assertFunded(s, EMISSION, "closed");
        // Closed for good: the budget is cumulative, not what the reserve holds now.
        vm.prank(sink); token.transfer(admin, 1);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        vm.prank(admin); s.fundEmission(1);
    }

    function test_TheBudgetIsCumulativeSoPaidOutEmissionMakesNoRoomForMore() public {
        BlazePhoenixStaking s = _deploy(EMISSION);
        _fund(s, EMISSION);
        vm.prank(alice); s.deposit(STAKE, 90);
        _to(T0 + 91 days);
        vm.prank(alice); s.claimRewards();
        assertLt(s.rewardReserve(), EMISSION - 5_000_000e18, "a quarter of emission left the reserve");
        vm.prank(sink); token.transfer(admin, 1);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        vm.prank(admin); s.fundEmission(1);
    }

    // ── tranches between stakes and claims, over the eight years ────────────────────────────
    function test_TwentySevenTranchesBetweenStakesClaimsAndExitsKeepTheBook() public {
        BlazePhoenixStaking s = _deploy(EMISSION);
        uint256[] memory p = _split(EMISSION, 27, 0x7A2);
        uint256 end = s.emissionEnd();
        uint256 run;
        _fund(s, p[0]); run = p[0];
        vm.prank(alice); s.deposit(STAKE, 90);
        for (uint256 i = 1; i < 27; ++i) {
            _to(T0 + i * 100 days);
            if (i % 3 == 1) { vm.prank(bob); s.deposit(STAKE, 90); }                // bob comes
            else { vm.prank(bob); s.claimRewards(); _empty(bob); }
            if (i % 3 == 0) { vm.prank(bob); s.withdraw(STAKE); }                   // and goes, lock over
            vm.prank(alice); s.claimRewards();
            _assertFunded(s, run, "before the tranche");
            _fund(s, p[i]); run += p[i];
            _assertFunded(s, run, "after the tranche");
            assertEq(s.auditInvariants(), 0, "the audit read a violation");
            assertLe(token.balanceOf(alice), W, "alice above the cap");
            assertLe(token.balanceOf(bob), W, "bob above the cap");
            _empty(alice);
        }
        assertEq(run, EMISSION, "the 27 tranches are the budget");
        _to(end + 1);
        vm.prank(alice); s.claimRewards();
        _assertFunded(s, EMISSION, "at the close");
        assertEq(s.totalRewardsPaid() + (s.totalRewardDistributed() - s.totalRewardsPaid()) + s.rewardReserve(), EMISSION,
            "paid + accrued + reserve is the budget");
    }

    // ── T3: the curve with 1 tranche and with 135 ───────────────────────────────────────────
    /// B is funded just in time: tranche k is exactly what the curve releases in epoch k, so its
    /// reserve reads zero at the end of every epoch and one wei short would show.
    function test_TheEightYearCurveIsTheSameToTheWeiWithOneTrancheOrOneHundredThirtyFive() public {
        BlazePhoenixStaking a = _deploy(2 * EMISSION);
        vm.prank(admin); BlazePhoenixStaking b = NewStaking.make(address(token), treasury, W);
        vm.prank(admin); token.approve(address(b), type(uint256).max);
        vm.prank(alice); token.approve(address(b), type(uint256).max);
        uint256 start = a.emissionStart();
        uint256 epoch = (a.emissionEnd() - start) / 135;
        assertEq(epoch * 135, a.emissionEnd() - start, "135 whole epochs");
        assertEq(b.emissionStart(), start, "the two programmes share a clock");

        _fund(a, EMISSION);                                                          // A: one tranche
        uint256 funded = a.emittedAt(start + epoch);                                 // B: the first epoch's need
        _fund(b, funded);
        vm.prank(alice); a.deposit(STAKE, 90);
        vm.prank(sink);  token.transfer(alice, STAKE);                               // one stake in each
        vm.prank(alice); b.deposit(STAKE, 90);

        uint256 paidA; uint256 paidB;
        for (uint256 k = 1; k <= 135; ++k) {
            _to(start + k * epoch);
            vm.prank(alice); a.claimRewards();
            paidA += token.balanceOf(alice); _empty(alice);
            vm.prank(alice); b.claimRewards();
            paidB += token.balanceOf(alice); _empty(alice);

            assertEq(b.accRewardPerShare(), a.accRewardPerShare(), "the accumulators differ");
            assertEq(b.totalRewardDistributed(), a.totalRewardDistributed(), "the distributed totals differ");
            assertEq(paidB, paidA, "the two stakers were paid differently");
            // B holds what A holds less what B has not funded yet, to the wei: zero while the lock
            // runs, then only what the lapsed-lock settle handed back to the reserve in both.
            assertEq(b.rewardReserve() + (EMISSION - funded), a.rewardReserve(), "B is not A less the tranches to come");
            if (_t < start + 90 days) {
                assertEq(b.rewardReserve(), 0, "B was funded for exactly this epoch");
                assertEq(b.totalRewardDistributed(), a.emittedAt(_t), "an epoch did not release what the curve says");
            }
            if (k < 135) {
                uint256 need = a.emittedAt(start + (k + 1) * epoch) - a.emittedAt(_t);
                _fund(b, need); funded += need;
            }
        }
        assertEq(funded, EMISSION, "the 135 tranches are the budget");
        assertEq(b.totalEmissionFunded(), EMISSION, "B is fully funded");
        assertEq(a.totalRewardDistributed() + a.rewardReserve(), EMISSION, "the curve closed at the budget");
        assertEq(paidA, a.totalRewardsPaid(), "what the staker received is what the book paid");
        assertGt(paidA, 134_000_000e18, "the staker was paid the programme");
    }

    // ── T4: a window with nothing behind it ─────────────────────────────────────────────────
    function test_ADryWindowPaysNothingBackWhenTheTrancheArrivesAndNeverHoldsAStake() public {
        BlazePhoenixStaking s = _deploy(EMISSION);
        vm.prank(alice); s.deposit(STAKE, 90);
        vm.prank(bob);   s.deposit(STAKE, 90);
        _to(T0 + 91 days);
        uint256 dry = s.emittedAt(_t);
        assertGt(dry, 5_000_000e18, "the schedule released millions into the dry quarter");
        assertEq(s.pendingRewards(alice), 0, "an unfunded window accrued");
        // No stake waits for funding: the whole 15M leaves with the reserve at zero.
        vm.prank(bob); s.withdraw(STAKE);
        assertEq(token.balanceOf(bob), STAKE, "bob's stake was held");
        // The tranche arrives nine days on, with those nine dry days not yet read by anyone.
        // It pays nothing back for them, nor for the quarter before.
        _to(T0 + 100 days);
        dry = s.emittedAt(_t);
        _fund(s, 5_000_000e18);
        assertEq(s.pendingRewards(alice), 0, "the tranche paid back a window it was not there for");
        vm.prank(alice); s.claimRewards();
        assertEq(token.balanceOf(alice), 0, "the claim paid back a window the reserve could not pay");
        // From here the schedule runs on the reserve: a quarter that wants more than 5M gets 5M.
        _to(T0 + 191 days);
        assertGt(s.emittedAt(_t) - dry, 5_000_000e18, "the second quarter wants more than the tranche");
        vm.prank(alice); s.claimRewards();
        uint256 got = token.balanceOf(alice);
        // One floor in the accumulator: at most weight / WAD below the 5M (15e24 / 1e18 wei).
        assertLe(got, 5_000_000e18, "a short window paid above what the reserve held");
        assertGe(got + STAKE / 1e18, 5_000_000e18, "a short window paid less than the reserve held");
        assertEq(s.rewardReserve(), 0, "the reserve is spent");
        // What the dry windows did not pay is still fundable: the budget is untouched by them.
        _fund(s, EMISSION - 5_000_000e18);
        _assertFunded(s, EMISSION, "funded late");
        vm.prank(alice); s.withdraw(STAKE);
        assertEq(token.balanceOf(alice), got + STAKE, "alice's stake was held");
    }
}
