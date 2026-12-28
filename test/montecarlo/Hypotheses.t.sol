// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================
//  HYPOTHESIS GRID — the named layer on top of the blind walk (docs/MONTE_CARLO.md).
//
//  Each test states one hypothesis of the grid (number of stakers, amounts from dust
//  to the cap, lock durations, halving and programme boundaries, loss and emergency
//  exit, the reward-debt rebase) and asserts a named invariant against a closed form
//  written here from the schedule as documented (8 years: a linear base of 90M, 11.25M a
//  year, plus a bonus of 24M, 12M, 6M, 3M over four 2-year periods; 135M in all), never
//  read back from the contract.
//
//  Run: forge test --match-path test/montecarlo/Hypotheses.t.sol -vv
//  Mutants: .github/scripts/mutants.py, "montecarlo" block, one per test.
// =============================================================================

import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {Base} from "../BlazePhoenixStaking.t.sol";
import {Pot} from "../Pot.sol";

contract HypothesesTest is Base {
    uint256 internal constant DUST = 1e10;
    uint256 internal constant T0 = 1_900_000_000;
    uint256 internal constant P = 63_072_000;                  // 2 * 365 days
    uint256 internal constant L = 4 * P;                       // the programme, 2920 days
    uint256 internal constant B = 90_000_000e18;              // the linear base
    uint256 internal constant S = 48_000_000e18;               // the bonus series
    uint256 internal constant RB = 356_735_159_817_351_598;    // floor(B / L)
    uint256 internal constant RX = 380_517_503_805_175_038;    // floor((S / 2) / P)
    uint256 internal constant TOTAL = 135_000_000e18;
    uint256 internal constant MINW = 1_000e18;
    uint256 internal constant CAP = 15_000_000e18;

    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        staking.fundEmission(TOTAL);
    }

    /// The schedule as documented: the base at RB throughout, the bonus at RX >> p in period p
    /// (p = 0..3) with each completed period booked exactly (S - (S >> p)), closed at 135M.
    function _closed(uint256 ts) internal pure returns (uint256) {
        if (ts <= T0) return 0;
        uint256 dt = ts - T0;
        if (dt >= L) return TOTAL;
        uint256 p = dt / P;
        return RB * dt + (S - (S >> p)) + (RX >> p) * (dt - p * P);
    }

    function _settle(address who) internal {
        vm.prank(who);
        staking.claimRewards();
    }

    // ── H1: one staker above MIN weight, eight years, every boundary ±1 s ────
    /// MC-CLOSED with D == 0: a lone staker whose weight is above the damping mark is paid the
    /// closed form exactly at every halving and programme boundary, and 135M at the close.
    function test_H1_oneStakerAboveMinWeight_distributedEqualsTheClosedFormAtEveryBoundary() public {
        assertEq(RB, B / L, "precondition: RB is the floored base rate");
        assertEq(RX, (S / 2) / P, "precondition: RX is the floored opening bonus rate");
        assertEq(B + S - (S >> 4), TOTAL, "precondition: base + bonus series close on 135M");
        vm.prank(alice);
        staking.deposit(10_000e18, 90);
        uint256[19] memory at = [
            T0 + 1, T0 + 90 days,
            T0 + P - 1, T0 + P, T0 + P + 1, T0 + P + 400 days,
            T0 + 2 * P - 1, T0 + 2 * P, T0 + 2 * P + 1, T0 + 2 * P + 400 days,
            T0 + 3 * P - 1, T0 + 3 * P, T0 + 3 * P + 1, T0 + 3 * P + 400 days,
            T0 + 4 * P - 1, T0 + 4 * P, T0 + 4 * P + 1, T0 + 4 * P + 365 days, T0 + 6 * P
        ];
        for (uint256 i = 0; i < at.length; i++) {
            vm.warp(at[i]);
            _settle(alice);
            assertEq(staking.totalRewardDistributed(), _closed(at[i]), "H1: distributed != closed form");
            uint256 paid = staking.totalRewardsPaid();
            assertLe(paid, staking.totalRewardDistributed(), "H1: paid above distributed");
            assertLe(staking.totalRewardDistributed() - paid, DUST, "H1: rounding residue above DUST");
            assertEq(staking.auditInvariants(), 0, "H1: auditInvariants not zero");
        }
        assertEq(staking.totalRewardDistributed(), TOTAL, "H1: the programme did not close at 135M");
        assertEq(staking.rewardReserve(), 0, "H1: reserve left after a fully absorbed programme");
    }

    // ── H2: dust staker is damped by weight / MIN_EMISSION_WEIGHT ────────────
    function test_H2_dustStakerBelowMinWeight_isPaidTheClosedFormScaledByWeightOverMin() public {
        // The lock outlives every window read here: a lapsed lock is priced against the clock
        // (v3.1), so the weight the damping reads would otherwise change inside a window.
        // No deposit is this small: 1 BZPX is what an exit leaves of a minimum deposit once its 90
        // days are over. Built on a contract that is not funded yet, so those days release nothing.
        vm.startPrank(admin);
        staking = new BlazePhoenixStaking(address(token), treasury, type(uint256).max);
        token.mint(admin, TOTAL);
        token.approve(address(staking), type(uint256).max);
        vm.stopPrank();
        assertEq(staking.emissionStart(), T0, "setup: the programme does not start at T0");
        vm.startPrank(alice);
        token.approve(address(staking), type(uint256).max);
        staking.deposit(MINW, 90);
        uint256 t0 = T0 + 90 days + 132;
        vm.warp(t0); vm.roll(block.number + 11);
        staking.withdraw(MINW - 1e18);
        staking.lock(2555);
        vm.stopPrank();
        (uint256 left,,,,,,,,,,,,,) = staking.getUserInfo(alice);
        assertEq(left, 1e18, "setup: 1 BZPX staked");
        vm.prank(admin);
        staking.fundEmission(TOTAL);
        assertEq(staking.totalRewardDistributed(), 0, "setup: nothing released before the funding");
        uint256 tbe = staking.totalBoostedEffective();
        assertLt(tbe, MINW, "H2: fixture is not below the mark");
        uint256[6] memory at = [t0 + 1, t0 + 30 days, T0 + P + 1, T0 + 2 * P + 1, T0 + 3 * P + 1, t0 + 2555 days - 1];
        uint256 expected = 0;
        uint256 last = t0;
        for (uint256 i = 0; i < at.length; i++) {
            vm.warp(at[i]);
            uint256 w = staking.totalBoostedEffective();
            assertEq(w, tbe, "H2: the weight moved inside the lock");
            expected += (_closed(at[i]) - _closed(last)) * w / MINW;
            _settle(alice);
            last = at[i];
            assertEq(staking.totalRewardDistributed(), expected, "H2: damped emission != closed form * w / MIN");
        }
        assertLt(staking.totalRewardDistributed(), TOTAL / 100, "H2: dust absorbed more than 1% of the programme");
        assertEq(staking.auditInvariants(), 0, "H2: auditInvariants not zero");
    }

    // ── H3: N stakers, amounts from dust to the cap, random locks and claims ─
    /// MC-SHARE: paid + pending never exceeds distributed, and the residue is pro-protocol.
    /// A draw below the deposit minimum is reached by an exit: a minimum deposit that runs out its
    /// 90 days leaves the drawn amount behind and locks it for the drawn days. The others deposit
    /// that same second, so the book the window opens on is the one drawn, from 1 wei to the cap.
    function testFuzz_H3_nStakers_paidPlusPendingNeverExceedsDistributed(uint256 seed, uint8 nRaw, uint32 jump) public {
        uint256 n = bound(uint256(nRaw), 1, 100);
        uint256 dt = bound(uint256(jump), 1, L + 1 days);
        address[] memory who = new address[](n);
        uint256[] memory amts = new uint256[](n);
        uint256[] memory lds = new uint256[](n);
        uint256 rng = seed;
        for (uint256 i = 0; i < n; i++) {
            who[i] = address(uint160(uint256(keccak256(abi.encodePacked("h3", seed, i)))));
            token.mint(who[i], CAP);
            vm.prank(who[i]); token.approve(address(staking), type(uint256).max);
            rng = uint256(keccak256(abi.encodePacked(rng)));
            uint256 bits = 1 + rng % 85;                       // log-uniform 1 wei .. ~3.8e25
            uint256 amt = (uint256(1) << (bits - 1)) | (rng >> 128) & ((uint256(1) << (bits - 1)) - 1);
            if (amt > CAP) amt = CAP;
            amts[i] = amt;
            lds[i] = 90 + (rng >> 200) % 2466;                 // 90..2555
            if (amt < MINW) { vm.prank(who[i]); staking.deposit(MINW, 90); }
        }
        uint256 t0 = T0 + 90 days + 132;
        vm.warp(t0); vm.roll(vm.getBlockNumber() + 11);
        for (uint256 i = 0; i < n; i++) {
            vm.startPrank(who[i]);
            if (amts[i] < MINW) { staking.withdraw(MINW - amts[i]); staking.lock(lds[i]); }
            else staking.deposit(amts[i], lds[i]);
            vm.stopPrank();
            (uint256 st,,,,,,,,,,,,,) = staking.getUserInfo(who[i]);
            assertEq(st, amts[i], "setup: the stake is not the one drawn");
        }
        vm.warp(t0 + dt); vm.roll(vm.getBlockNumber() + 11);   // past the flash-loan guard
        for (uint256 i = 0; i < n; i++) {
            rng = uint256(keccak256(abi.encodePacked(rng)));
            if (rng % 2 == 0) { vm.prank(who[i]); try staking.claimRewards() {} catch {} }
        }
        // MC-SHARE is read at a settled instant (A1 in docs/MONTE_CARLO.md): one more claim
        // settles the window whatever the earlier draws did (a claim with nothing pending does
        // not revert; a deposit would, past the end of the programme).
        vm.prank(who[0]); staking.claimRewards();
        assertEq(staking.lastRewardTime(), block.timestamp, "H3: the window is not settled");
        uint256 sum = 0;
        for (uint256 i = 0; i < n; i++) sum += staking.pendingRewards(who[i]);
        uint256 dist = staking.totalRewardDistributed();
        uint256 paid = staking.totalRewardsPaid();
        assertLe(paid + sum, dist + DUST, "H3: paid + pending above distributed");
        assertLe(dist, _closed(t0 + dt), "H3: distributed above the schedule");
        assertEq(staking.rewardReserve() + dist, TOTAL, "H3: reserve + distributed != funded");
        assertEq(staking.auditInvariants() & 0x1D, 0, "H3: auditInvariants raised (bit 1 excluded)");
    }

    // ── H4: a window that straddles each of the three halving boundaries ─────
    /// One window per turn k = 1, 2, 3 (start + 2k years), each from k * P - pre to k * P + post.
    /// pre and post are drawn per turn and bounded by 360 days, so the windows never overlap
    /// (k * P + 360 days < (k + 1) * P - 360 days, P = 730 days). The lock (2555 days) outlives
    /// the last window (3 * P + 360 days = 2550 days).
    function testFuzz_H4_windowAcrossTheHalvingBoundary_equalsTheClosedFormDelta(uint32 pre, uint32 post) public {
        vm.prank(alice);
        staking.deposit(10_000e18, 2555);
        for (uint256 k = 1; k <= 3; k++) {
            uint256 t1 = T0 + k * P - bound(uint256(keccak256(abi.encode(pre, k))), 0, 360 days);
            uint256 t2 = T0 + k * P + bound(uint256(keccak256(abi.encode(post, k))), 0, 360 days);
            vm.warp(t1); _settle(alice);
            uint256 d1 = staking.totalRewardDistributed();
            vm.warp(t2); _settle(alice);
            uint256 d2 = staking.totalRewardDistributed();
            assertEq(d1, _closed(t1), "H4: distributed at t1 != closed form");
            assertEq(d2 - d1, _closed(t2) - _closed(t1), "H4: window across the boundary != closed-form delta");
        }
    }

    // ── H5: a loss, the breaker, and every emergency exit ────────────────────
    /// MC-EMG: in a BREACHED emergency (the pot below the positive equity it owes) every exit is
    /// the pro-rata haircut `principal * pot / E` (H-05), never more; no exit pays above the
    /// position, and the exits never exceed the backing at entry. The loss is sized so the
    /// haircut engages: with the 135M emission funded, a 30% loss leaves the pot far above E.
    function test_H5_lossThenBreaker_everyEmergencyExitIsBoundedByThePositionAndTheBacking() public {
        address[10] memory who = [alice, bob, carol, keeper, address(0x51), address(0x52), address(0x53), address(0x54), address(0x55), address(0x56)];
        for (uint256 i = 4; i < 10; i++) _fund(who[i]);
        for (uint256 i = 0; i < 10; i++) {
            vm.prank(who[i]); staking.deposit(10_000e18 * (i + 1), 90 + 200 * i);
            if (i % 3 == 0) { vm.prank(who[i]); staking.borrow(1_000e18 * (i + 1)); }
        }
        vm.warp(T0 + 400 days);
        for (uint256 i = 0; i < 10; i++) { vm.prank(who[i]); staking.claimRewards(); }   // attribute everyone
        uint256 equity = staking.totalPositiveEquity();
        Pot.lose(staking, Pot.held(staking) - equity / 4);                                 // pot = E / 4
        vm.prank(keeper);
        staking.tripBreaker();
        assertTrue(staking.emergencyMode(), "H5: breaker did not open the emergency");
        uint256 backingAtEntry = Pot.book(staking);
        for (uint256 i = 0; i < 10; i++) staking.syncEquity(who[i]);
        assertLt(backingAtEntry, staking.totalPositiveEquity(), "H5: fixture is not breached");
        uint256 paidSum = 0;
        for (uint256 i = 0; i < 10; i++) {
            (uint256 st, uint256 db,,,,, uint256 pr, uint256 py,,,,,,) = staking.getUserInfo(who[i]);
            uint256 pot = Pot.held(staking);
            uint256 e = staking.totalPositiveEquity();
            uint256 before = token.balanceOf(who[i]);
            vm.prank(who[i]);
            staking.emergencyWithdraw();                                                     // must not revert
            uint256 paid = token.balanceOf(who[i]) - before;
            uint256 principal = st - db;
            assertLe(paid, principal * pot / e + DUST, "H5: an exit paid above its pro-rata share of the pot");
            assertLe(paid, st + pr + py + DUST, "H5: an exit paid above the position");
            paidSum += paid;
        }
        assertGt(paidSum, 0, "H5: nothing was paid, the hypothesis is vacuous");
        assertLe(paidSum, backingAtEntry, "H5: exits above the backing at entry");
    }

    // ── H6: the reward-debt rebase (lock extension, top-up) moves no reward ──
    function test_H6_lockExtensionAndTopUp_rebaseTheRewardDebtWithoutMovingPendingRewards() public {
        vm.prank(alice); staking.deposit(10_000e18, 90);
        vm.prank(bob);   staking.deposit(10_000e18, 90);
        vm.warp(T0 + 60 days); vm.roll(block.number + 11);
        uint256 p0 = staking.pendingRewards(alice);
        assertGt(p0, 0, "H6: nothing pending to rebase");
        // a settle pays or defers the pending credit; the rebase must neither create nor destroy it
        uint256 b0 = token.balanceOf(alice);
        vm.prank(alice); staking.lock(365);                   // rebase onto the new weight
        uint256 c1 = staking.pendingRewards(alice) + (token.balanceOf(alice) - b0);
        assertLe(p0 > c1 ? p0 - c1 : c1 - p0, DUST, "H6: lock extension moved the reward credit");
        vm.roll(block.number + 11);
        uint256 q1 = staking.pendingRewards(alice);
        uint256 b1 = token.balanceOf(alice);
        vm.prank(alice); staking.deposit(5_000e18, 365);      // top-up rebases again
        uint256 c2 = staking.pendingRewards(alice) + (token.balanceOf(alice) + 5_000e18 - b1);
        assertLe(q1 > c2 ? q1 - c2 : c2 - q1, DUST, "H6: top-up moved the reward credit");
        uint256 p2 = staking.pendingRewards(alice);
        vm.warp(T0 + 61 days); vm.roll(block.number + 11);
        assertGt(staking.pendingRewards(alice), p2, "H6: the rebased position stopped earning");
        assertEq(staking.auditInvariants(), 0, "H6: auditInvariants not zero");
    }
}
