// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Base, MockERC20} from "../BlazePhoenixStaking.t.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {Pot} from "../Pot.sol";

/// @notice Stateful handler: stake / unstake / claim / warp over four debt-free actors, deposits from
///         the 1,000 minimum to 5M and exits from 1 wei, time from 0 s to 400 days a step, across the
///         whole curve and past it. Weights under MIN_EMISSION_WEIGHT come from exits: a season empties
///         the book together and leaves crumbs behind.
///         Ghost fair share: each window's literal-curve emission split by the weights in force
///         during it (weights move only inside a call, and the ghost integrates before each call),
///         with the MIN_EMISSION_WEIGHT floor in the denominator.
contract EmissionShareHandler is Test {
    // 8-year emission from literals: a 90M linear base plus a bonus that halves every two years
    // (24M, 12M, 6M, 3M; series S with S - (S >> 4) = 45M).
    uint256 internal constant BASE = 90_000_000e18;
    uint256 internal constant S = 48_000_000e18;
    uint256 internal constant P = 2 * 365 days;
    uint256 internal constant L = 4 * P;
    uint256 internal constant RB = BASE / L;
    uint256 internal constant RX = (S / 2) / P;
    uint256 internal constant MINW = 1_000e18;

    BlazePhoenixStaking public staking;
    MockERC20 public token;
    address[4] public actors = [address(0x1001), address(0x1002), address(0x1003), address(0x1004)];
    uint256[4] public share;   // ghost fair share, wei
    uint256[4] public windows; // windows integrated while the actor had weight (rounding slack)
    uint256 public calls;      // handler calls: each settles at most the four actors
    uint256 public clock;
    uint256 public blk;
    uint256 internal t0;
    uint256 internal ghostT;
    uint256 internal constant START_BAL = 100_000_000e18;

    // Counted, not asserted: a failed assertion inside a handler is a discarded call. The campaigns
    // assert the counts.
    uint256 public refused;       // deposits under the minimum, refused with the exact selector
    uint256 public minimumMissed; // under the minimum and let in, or refused for another reason
    uint256 public seasons;       // collective exits that left the book in dust
    uint256 public dustWindows;   // settled windows of a book with 0 < weight < MIN_EMISSION_WEIGHT
    uint256 public seasonWindows; // those of them in a dust that a season left
    bool internal immutable walks; // the campaign walks through seasons; a replay calls only what it names
    uint256 internal steps;
    bool internal inDust;
    bool internal bySeason;
    uint256 internal seenAt;

    constructor(BlazePhoenixStaking s, MockERC20 t, bool walks_) {
        staking = s; token = t; walks = walks_;
        t0 = s.emissionStart(); clock = block.timestamp; blk = block.number; ghostT = clock;
        for (uint256 i = 0; i < 4; i++) {
            t.mint(actors[i], START_BAL);
            vm.prank(actors[i]); t.approve(address(s), type(uint256).max);
        }
    }

    function curve(uint256 x) public view returns (uint256) {
        if (x <= t0) return 0;
        uint256 dt = x - t0;
        if (dt >= L) return BASE + S - (S >> 4);
        uint256 p = dt / P;
        return RB * dt + (S - (S >> p)) + (RX >> p) * (dt - p * P);
    }

    function _weight(address a) internal view returns (uint256) {
        (uint256 st, , , , , , , , , uint256 ld, , , , ) = staking.getUserInfo(a);
        return st * staking.boostByDays(ld) / 10000;
    }

    /// Integrates the window since the last call at the weights it ran with.
    function _accrue() internal {
        calls++;
        uint256 d = curve(clock) - curve(ghostT);
        ghostT = clock;
        uint256 tbe = staking.totalBoostedEffective();
        if (d == 0 || tbe == 0) return;
        uint256 den = tbe < MINW ? MINW : tbe;
        for (uint256 i = 0; i < 4; i++) {
            uint256 w = _weight(actors[i]);
            if (w == 0) continue;
            share[i] += d * w / den;
            windows[i]++;
        }
    }

    /// After every call that settled: did it close a window that was open in dust, and is one open now?
    function _settled() internal {
        uint256 at = staking.lastRewardTime();
        if (inDust && at > seenAt && seenAt < staking.emissionEnd()) {
            dustWindows++;
            if (bySeason) seasonWindows++;
        }
        uint256 tbe = staking.totalBoostedEffective();
        inDust = tbe != 0 && tbe < MINW && staking.rewardReserve() != 0;
        if (!inDust) bySeason = false;
        seenAt = at;
    }

    function _stakeOf(address a) internal view returns (uint256 st, uint256 ut) {
        (st, , , , , , , , , , ut, , , ) = staking.getUserInfo(a);
    }

    /// Under the minimum is refused, and for that reason, whatever else holds.
    function _refusesLess(address a, uint256 amt) internal {
        vm.prank(a);
        try staking.deposit(amt % MINW, 90) { minimumMissed++; }
        catch (bytes memory why) {
            if (bytes4(why) == BlazePhoenixStaking.Staking__BelowMinimum.selector) refused++;
            else minimumMissed++;
        }
    }

    function _go(uint256 dt) internal {
        clock += dt; blk += 11;
        vm.warp(clock); vm.roll(blk);
        _accrue();
    }

    function _withdraw(address a, uint256 amt) internal {
        vm.prank(a); staking.withdraw(amt);
        _settled();
    }

    /// The weight is the TOTAL, so the exit is collective: everybody waits for the last unlock (90 days
    /// at most, no lock here is longer) and leaves; one wallet, or each holder, keeps a crumb of one wei,
    /// of a few or of a fraction of the minimum. A few windows settle in dust and one stays open.
    function _season(uint256 seed) internal {
        seed = uint256(keccak256(abi.encode(seed, steps)));
        _refusesLess(actors[seed % 4], seed >> 8);
        if (clock + 100 days >= staking.emissionEnd()) return;   // no room for a lock and what follows it
        uint256 keeper = seed % 4;
        for (uint256 i = 0; i < 4; i++) {
            (uint256 has, ) = _stakeOf(actors[keeper]);
            if (has != 0) break;
            keeper = (keeper + 1) % 4;
        }
        if (staking.totalStaked() == 0) {
            vm.prank(actors[keeper]); staking.deposit(MINW, 90);
            _settled();
        }
        uint256 last = clock;
        for (uint256 i = 0; i < 4; i++) {
            (, uint256 ut) = _stakeOf(actors[i]);
            if (ut > last) last = ut;
        }
        _go(last - clock);
        uint256 most = [uint256(1), 1e4, 1e10, 249e18][(seed >> 16) % 4];
        for (uint256 i = 0; i < 4; i++) {
            (uint256 st, ) = _stakeOf(actors[i]);
            uint256 keep = i == keeper || (seed >> 24) % 2 == 0
                ? 1 + uint256(keccak256(abi.encode(seed, i))) % most : 0;
            if (st > keep) _withdraw(actors[i], st - keep);
        }
        if (!inDust) return;
        seasons++;
        bySeason = true;
        for (uint256 k = 0; k < 2 + (seed >> 32) % 3; k++) {
            uint256 r = uint256(keccak256(abi.encode(seed, "window", k)));
            _go(1 hours + r % 3 days);
            address a = actors[(r >> 64) % 4];
            (uint256 st, ) = _stakeOf(a);
            if (st > 1 && (r >> 128) % 2 == 0) {
                _withdraw(a, 1 + (r >> 136) % (st - 1 < 8 ? st - 1 : 8));   // a checkpoint at another weight
            } else {
                vm.prank(a); staking.claimRewards();
                _settled();
            }
        }
        _go(1 hours + (seed >> 40) % 1 days);
    }

    /// One exit in four is everybody's, and a walk has had its first season by its sixth step, before
    /// the clock can run out.
    function _step(uint256 seed, bool drawn) internal {
        _accrue();
        if (!walks) return;
        steps++;
        if (drawn || (seasons == 0 && steps >= 6)) _season(seed);
    }

    function gain(uint256 i) public view returns (uint256) {
        (uint256 st, , , , , , , , , , , , , ) = staking.getUserInfo(actors[i]);
        return token.balanceOf(actors[i]) + st - START_BAL;
    }

    function stake(uint256 who, uint256 amt) external {
        _step(amt, false);
        address a = actors[who % 4];
        _refusesLess(a, amt);
        (uint256 st, ) = _stakeOf(a);
        uint256 room = 15_000_000e18 - st;
        if (room < MINW || clock >= staking.emissionEnd() || staking.maxLockDaysAvailable() < 90) return;
        amt = who % 3 == 0 ? bound(amt, MINW, 2_000e18) : bound(amt, MINW, 5_000_000e18);
        vm.prank(a); staking.deposit(amt < room ? amt : room, 90);
        _settled();
    }

    function unstake(uint256 who, uint256 amt) external {
        _step(amt, uint256(keccak256(abi.encode(who, amt))) % 4 == 0);
        address a = actors[who % 4];
        (uint256 st, , , , , , , , , uint256 ld, uint256 ut, , , ) = staking.getUserInfo(a);
        if (st == 0 || (ld > 0 && clock < ut)) return;
        blk += 11; vm.roll(blk);
        _withdraw(a, bound(amt, 1, st));
    }

    function claim(uint256 who) external {
        _step(who, false);
        vm.prank(actors[who % 4]); staking.claimRewards();
        _settled();
    }

    function warp(uint256 dt) external {
        _step(dt, false);
        clock += bound(dt, 0, 400 days);
        blk += 11;
        vm.warp(clock); vm.roll(blk);
    }
}

contract EmissionShareInvariantTest is Base {
    EmissionShareHandler h;

    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        staking.fundEmission(135_000_000e18);
        h = new EmissionShareHandler(staking, token, true);
        targetContract(address(h));
    }

    /// Every walk refused a deposit under the minimum for that reason, and settled windows under
    /// MIN_EMISSION_WEIGHT that a collective exit opened (the book opens empty, so none came from here).
    function afterInvariant() public view {
        assertEq(h.minimumMissed(), 0, "ATK-INV: a deposit under the minimum was not refused as one");
        assertGt(h.refused(), 0, "vacuous run: nothing under the minimum was asked");
        assertGt(h.seasons(), 0, "vacuous run: the book was never left in dust");
        assertGe(h.seasonWindows(), 2, "vacuous run: no window settled under the minimum emission weight");
        assertGe(h.dustWindows(), h.seasonWindows(), "the windows of the seasons are among all of them");
    }

    /// Σ paid ≤ distributed ≤ literal curve(now) ≤ TOTAL_REWARDS, and backing covers owed.
    /// Strict, no per-settle slack: `_checkpoint` rounds the debts up (I7), so no resync hands a
    /// dust position the dropped fraction. Red at fdc9a3f, where the debts were floored (the
    /// shrunk sequence is test/attack/DebtRoundsUp.t.sol).
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 40
    function invariant_ATK_INV_paidLeDistributedLeCurveLeCap() public view {
        uint256 paid = staking.totalRewardsPaid();
        uint256 dist = staking.totalRewardDistributed();
        uint256 c = h.curve(h.clock());
        assertLe(paid, dist, "ATK-INV: paid above distributed");
        assertLe(dist, c, "ATK-INV: distributed above the literal curve");
        assertLe(c, staking.TOTAL_REWARDS(), "ATK-INV: curve above the cap");
        assertGe(Pot.book(staking) + 1e10, staking.owed(), "ATK-INV: backing below owed");
    }

    /// No actor ever receives more than its time-weighted share of the literal curve. Slack
    /// [derived]: the ghost floor loses < 1 wei a window; the payout telescopes per constant-weight
    /// segment and its floor can sit < 1 wei above the exact share per segment (≤ windows + 1).
    /// forge-config: default.invariant.runs = 48
    /// forge-config: default.invariant.depth = 40
    function invariant_ATK_INV_noActorAboveItsShare() public view {
        for (uint256 i = 0; i < 4; i++) {
            assertLe(h.gain(i), h.share(i) + 2 * h.windows(i) + 2, "ATK-INV: an actor received above its share");
        }
    }
}
