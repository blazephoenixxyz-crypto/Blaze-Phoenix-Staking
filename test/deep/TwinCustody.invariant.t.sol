// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCell} from "../../src/BlazePhoenixCell.sol";
import {LiveTokenMock} from "../livetoken/LiveTokenMock.sol";

// Two deployments walk the same sequence. The token of the first has no tracker; the token of the
// second pushes BZPX into the cell each transfer touches, inside the transfer. Both tokens cap a
// wallet at 2.5 % of the supply, so the book spans several cells.
//
// Nothing here asks the contract whether it is healthy: the cells are read at addresses computed in
// this file, principal comes from the walk's own ledger, and the emission curve is written from the
// four literals of the programme. The equations hold to the wei, with no tolerance.
//
// Mutants that turn it red (each applied to src/ by hand): the inflow is not set aside in `pull`;
// `withdraw` refuses while anybody owes; the emission curve pays 101 %.

/// Pays the cell a transfer touches, inside that transfer. It never lets a cell renounce.
contract PushTracker {
    LiveTokenMock public immutable token;
    uint256 public pushed;
    uint256 private n;
    bool private busy;

    constructor(LiveTokenMock t) { token = t; }
    function renounceShares() external {}
    function debit(address) external {}
    function ping(address from, address to, uint256 a) external {
        if (msg.sender != address(token) || busy) return;
        address c = from.code.length != 0 ? from : to;
        if (c.code.length == 0) return;
        uint256 r = uint256(keccak256(abi.encode(++n, a)));
        uint256 g = r % 4 == 0 ? 1 : r % 4 == 1 ? 1e10 + 1 : (r >> 8) % 300_000e18;
        busy = true;
        try token.transfer(c, g) { pushed += g; } catch {}      // a full cell takes nothing more
        busy = false;
    }
}

contract TwinHandler is Test {
    uint256 internal constant BOOK = uint256(keccak256("blazephoenix.staking.custody")) - 1;
    uint256 internal constant EIGHT_YEARS = 8 * 365 days;

    BlazePhoenixStaking[2] public s;
    LiveTokenMock[2] public t;
    PushTracker public tracker;
    bytes32[2] internal cellHash;
    uint256 public immutable start;
    uint256 public immutable horizon;       // the walk never advances past it
    uint256 public immutable longest;       // the longest single silence

    address[] public users;
    address public constant ADMIN = address(0xA11CE);
    address public constant GUARDIAN = address(0x6A2D);
    address public constant TREASURY = address(0x713A5);
    address internal constant SINK = address(0x51AC);

    mapping(address => uint256) public principal;   // deposits minus withdrawals, this walk's own ledger
    mapping(address => bool) public everBorrowed;
    string public broken;                           // the first property that failed inside a call
    uint256 public swept;                           // residue the treasury took after the end
    uint256 internal fifth;                         // fifths of a second not yet on the clock

    // witnesses of the regimes the walk is about
    uint256 public liveMax;
    uint256 public silenceMax;
    uint256 public pauseMax;
    uint256 public parkedSeen;
    uint256 public probes;
    uint256 public probesWithDebt;
    uint256 public secondTry;
    uint256 internal constant AGAIN = 1; uint256 internal constant PAID = 2; uint256 internal constant CREDIT = 4; uint256 internal constant BONUS = 8;
    uint256 public withCredit;                      // exits that also paid a credit deferred before
    uint256 public withBonus;                       // exits whose own sweep closed somebody else's position
    uint256 public lossPaid;                        // probes that had to pay a booked loss first
    uint256 internal earned;                        // bonuses the wallet that leaves was paid by its own sweeps
    uint256 public settled;
    uint256 public ratioMax;
    uint256 public dustWindows;                     // settled windows over a book with 0 < weight < 1_000e18 and emission left
    uint256 public dustSeasons;                     // times everybody left and one wallet kept a remainder
    uint256 public seasonWindows;                   // of those, the ones a collective exit of the walk itself opened
    bool internal bySeason;                         // the dust standing now was left by the walk, from a book at or over the least
    bool internal walks;                            // the opening is over
    uint256 internal steps;
    uint256 internal constant FIRST_SEASON = 20;
    bool internal wasDust;
    bool internal seeks;                            // a deposit or a loan the drawn wallet has no room for goes to the next one
    uint256 internal clockThen;

    constructor(uint256 horizon_, uint256 longest_) {
        start = vm.getBlockTimestamp(); horizon = horizon_; longest = longest_;
        for (uint256 i; i < 6; ++i) users.push(address(uint160(0x1000 + i)));
        for (uint256 k; k < 2; ++k) {
            t[k] = new LiveTokenMock();
            t[k].mint(SINK, 1_000_000_000e18);
            t[k].setExempt(SINK, true);
            uint256 cap = t[k].walletCap();
            require(cap == 25_000_000e18, "setup: the live cap is 25M");
            vm.prank(ADMIN); s[k] = new BlazePhoenixStaking(address(t[k]), TREASURY, cap);
            vm.startPrank(ADMIN);
            s[k].grantRole(keccak256("GUARDIAN_ROLE"), GUARDIAN);
            t[k].approve(address(s[k]), type(uint256).max);
            vm.stopPrank();
            for (uint256 i; i < users.length; ++i) { vm.prank(users[i]); t[k].approve(address(s[k]), type(uint256).max); }
            cellHash[k] = keccak256(abi.encodePacked(type(BlazePhoenixCell).creationCode, abi.encode(address(t[k]))));
        }
        tracker = new PushTracker(t[1]);
        vm.prank(SINK); t[1].transfer(address(tracker), 20_000_000e18);
        t[1].setRewardTracker(address(tracker));
        fund(25_000_000e18); fund(25_000_000e18);
    }

    // ── both deployments, one call ──────────────────────────────────────────────────────────────
    function _both(address who, bytes memory data) internal returns (bool ok) {
        bytes memory r0; bytes memory r1; bool ok1;
        vm.prank(who); (ok, r0) = address(s[0]).call(data);
        vm.prank(who); (ok1, r1) = address(s[1]).call(data);
        if (ok != ok1 || keccak256(r0) != keccak256(r1)) _break("a push changed what a door answers");
        if (ok) { ++settled; _noteDust(); }
        for (uint256 k; k < 2; ++k) if (_word(k, 2) > liveMax) liveMax = _word(k, 2);
        if (_word(1, 5) != 0) ++parkedSeen;
        _watch();
    }
    /// The largest debt / stake seen, projected to now: kept here because what an invariant writes is undone.
    function _watch() internal {
        for (uint256 i; i < users.length; ++i) {
            uint256 h = s[0].healthFactor(users[i]);
            if (1e18 - h > ratioMax) ratioMax = 1e18 - h;
        }
    }
    /// After every call that settled: did it close a window that was open in dust, and is one open now?
    function _noteDust() internal {
        uint256 clock = s[0].lastRewardTime();
        if (wasDust && clock > clockThen) { ++dustWindows; if (bySeason) ++seasonWindows; }
        uint256 w = s[0].totalBoostedEffective();
        if (w == 0 || w >= LEAST) bySeason = false;
        wasDust = w != 0 && w < LEAST && s[0].rewardReserve() != 0 && !s[0].emergencyMode();
        clockThen = clock;
    }
    function _break(string memory why) internal { if (bytes(broken).length == 0) broken = why; }
    function _word(uint256 k, uint256 off) internal view returns (uint256) { return uint256(vm.load(address(s[k]), bytes32(BOOK + off))); }
    function parked(uint256 k, address who) public view returns (uint256) {
        return uint256(vm.load(address(s[k]), keccak256(abi.encode(who, BOOK + 6))));
    }
    function cell(uint256 k, uint256 i) public view returns (address) { return vm.computeCreate2Address(bytes32(i), cellHash[k], address(s[k])); }
    function userCount() external view returns (uint256) { return users.length; }
    uint256 internal constant LEAST = 1_000e18;      // the least a deposit or a loan may be
    /// Under the least, both deployments refuse, and for that reason: a pause or an emergency answers before it.
    function _refusesLess(address who, bytes memory data) internal {
        if (s[0].paused() || s[0].emergencyMode()) return;
        for (uint256 k; k < 2; ++k) {
            vm.prank(who); (bool ok, bytes memory r) = address(s[k]).call(data);
            if (ok || bytes4(r) != BlazePhoenixStaking.Staking__BelowMinimum.selector) _break("a door took less than the least, or refused it for another reason");
        }
    }
    function _user(uint256 x) internal view returns (address) { return users[x % users.length]; }
    /// The supply never moves: what a walker needs comes out of the sink, over the cap if it has to.
    function _give(uint256 k, address to, uint256 a) internal {
        t[k].setExempt(to, true); vm.prank(SINK); t[k].transfer(to, a); t[k].setExempt(to, false);
    }
    function _mint(address to, uint256 a) internal { _give(0, to, a); _give(1, to, a); }

    // ── the doors ───────────────────────────────────────────────────────────────────────────────
    function deposit(uint256 x, uint256 amt, uint256 d) external {
        _step(x);
        address u = _user(x);
        _refusesLess(u, abi.encodeCall(BlazePhoenixStaking.deposit, ((amt >> 8) % LEAST, 90)));
        uint256 room = s[0].remainingStakeCapacity(u);
        for (uint256 i = 1; seeks && room < LEAST && i < users.length; ++i) { u = _user(x % users.length + i); room = s[0].remainingStakeCapacity(u); }
        if (room < LEAST) return;
        uint256 a = amt % 5 == 0 ? LEAST : amt % 5 == 1 ? room : amt % 5 == 2 ? _min(room, 1e10) : 1 + (amt >> 8) % room;
        if (a < LEAST) a = LEAST;                    // the smallest a door takes; dust is reached by leaving, below
        uint256 most = s[0].maxLockDaysAvailable();
        d = d % 3 == 0 || _short() ? 90 : d % 3 == 1 ? most : 90 + (d >> 8) % (most > 90 ? most - 89 : 1);
        _mint(u, a);
        if (_both(u, abi.encodeCall(BlazePhoenixStaking.deposit, (a, d)))) principal[u] += a;
    }
    function borrow(uint256 x, uint256 amt) external {
        _step(x);
        address u = _user(x);
        _refusesLess(u, abi.encodeCall(BlazePhoenixStaking.borrow, ((amt >> 8) % LEAST)));
        uint256 m = s[0].maxBorrowOf(u);
        for (uint256 i = 1; seeks && m == 0 && i < users.length; ++i) { u = _user(x % users.length + i); m = s[0].maxBorrowOf(u); }   // whoever can owe
        if (m == 0) return;
        uint256 a = amt % 3 == 0 ? m : amt % 3 == 1 ? LEAST : 1 + (amt >> 8) % m;
        if (a < LEAST) a = LEAST;
        if (_both(u, abi.encodeCall(BlazePhoenixStaking.borrow, (a)))) everBorrowed[u] = true;
    }
    function repay(uint256 x, uint256 amt) external {
        _step(x);
        address u = _user(x);
        (, uint256 debt,,,,,,,,,,,,) = s[0].getUserInfo(u);
        if (debt == 0) return;
        uint256 a = amt % 3 == 0 ? debt : amt % 3 == 1 && debt > 1 ? debt - 1 : 1 + (amt >> 8) % debt;     // whole, all but one wei, any
        _mint(u, a);
        _both(u, abi.encodeCall(BlazePhoenixStaking.repay, (a)));
    }
    function withdraw(uint256 x, uint256 amt) external {
        _step(x);
        address u = _user(x);
        (uint256 st,,,,,,,,,,,,,) = s[0].getUserInfo(u);
        if (st == 0) return;
        uint256 a = amt % 3 == 0 ? st : amt % 3 == 1 && st > 1 ? st - 1 : 1 + (amt >> 8) % st;
        if (_both(u, abi.encodeCall(BlazePhoenixStaking.withdraw, (a)))) principal[u] -= _min(principal[u], a);
    }
    /// Everybody repays and leaves, and one wallet keeps a remainder: the book under the minimum emission
    /// weight, where no deposit lands by itself. The weight is the total, so the exit is collective. Only when
    /// the last lock ends within 120 days: a longer wait would eat the clock the deposits need.
    function leaveDust(uint256 seed) external { _leaveDust(seed); }
    /// The recorded walks of the long tail name their wallets, so only the campaigns that ask for it seek.
    function seekRoom() external { seeks = true; }
    /// From here on what settles in dust is the walk's: the opening it was handed does not count.
    function ownSeasons() external { walks = true; }
    /// Until the walk has had a season of its own, every lock is the shortest, so that everybody can leave.
    function _short() internal view returns (bool) { return walks && seasonWindows == 0; }
    /// Called first by the doors the fuzzer drives: from the twentieth step on, a walk without a season of its own
    /// tries for one at every step. Never from `fund`, which an emergency calls too.
    function _step(uint256 seed) internal {
        if (walks && ++steps >= FIRST_SEASON && seasonWindows == 0) _leaveDust(uint256(keccak256(abi.encode(seed, steps))) | 1);
    }
    function _leaveDust(uint256 seed) internal {
        if (seed % 2 == 0) return;
        address keeps = _user(seed >> 8);
        uint256 last = vm.getBlockTimestamp();
        uint256 limit = last + 120 days;
        (uint256 st, uint256 debt,,,,,,,,,,,,) = s[0].getUserInfo(keeps);
        if (st == 0) last += 90 days;
        for (uint256 i; i < users.length; ++i) {
            (, uint256 un,,) = s[0].lockInfoOf(users[i]);
            if (un > last) last = un;
        }
        if (last > limit || last + 1 > start + horizon) return;
        if (st == 0) {
            _mint(keeps, LEAST);
            if (!_both(keeps, abi.encodeCall(BlazePhoenixStaking.deposit, (LEAST, 90)))) return;
            principal[keeps] += LEAST;
        }
        _pass(last + 1 - vm.getBlockTimestamp());
        vm.roll(vm.getBlockNumber() + 11);
        for (uint256 i; i < users.length; ++i) {
            (, debt,,,,,,,,,,,,) = s[0].getUserInfo(users[i]);
            if (debt == 0) continue;
            _mint(users[i], debt);
            _both(users[i], abi.encodeCall(BlazePhoenixStaking.repay, (type(uint256).max)));
        }
        vm.roll(vm.getBlockNumber() + 11);
        bool whole = walks && s[0].totalBoostedEffective() >= LEAST;
        uint256 r = seed >> 16;
        uint256 keep = r % 4 == 0 ? 1 : r % 4 == 1 ? 1 + (r >> 8) % 1e10 : r % 4 == 2 ? 1 + (r >> 8) % 500e18 : 999e18;
        for (uint256 i; i < users.length; ++i) {
            address u = users[i];
            (st,,,,,,,,,,,,,) = s[0].getUserInfo(u);
            uint256 left = u == keeps ? keep : 0;
            if (st > left && _both(u, abi.encodeCall(BlazePhoenixStaking.withdraw, (st - left)))) principal[u] -= _min(principal[u], st - left);
        }
        if (!wasDust) return;                       // a booked loss held a door, or the reserve is spent
        ++dustSeasons;
        if (whole) bySeason = true;
        for (uint256 i; i < 8 + (r >> 4) % 12; ++i) {
            _pass(1 hours + (r >> (16 + 8 * i)) % 1 days);
            if ((r >> (i + 8)) % 2 == 0) _both(keeps, abi.encodeCall(BlazePhoenixStaking.claimRewards, ()));
            else _both(keeps, abi.encodeCall(BlazePhoenixStaking.lock, (90)));
        }
        _pass(1 days);                              // the next call that settles closes a window in dust
    }
    function claimRewards(uint256 x) external { _step(x); _both(_user(x), abi.encodeCall(BlazePhoenixStaking.claimRewards, ())); }
    function claimPureYield(uint256 x) external { _both(_user(x), abi.encodeCall(BlazePhoenixStaking.claimPureYield, ())); }
    function lock(uint256 x, uint256 d) external { _step(x); _both(_user(x), abi.encodeCall(BlazePhoenixStaking.lock, (_short() ? 90 : 90 + d % 2466))); }
    function poke(uint256 x, uint256 y) external {
        if (y % 2 == 0) { _both(_user(x), abi.encodeCall(BlazePhoenixStaking.pokeExpiredLock, (_user(y >> 8)))); return; }
        _both(_user(x), abi.encodeCall(BlazePhoenixStaking.pokeExpiredLocks, (users)));
    }
    function liquidate(uint256 x, uint256 y) external { _step(x); _both(_user(x), abi.encodeCall(BlazePhoenixStaking.liquidate, (_user(y)))); }
    function fund(uint256 a) public {
        a = _min(a % 25_000_001e18, 135_000_000e18 - s[0].totalEmissionFunded());
        if (a == 0) return;
        _mint(ADMIN, a);
        _both(ADMIN, abi.encodeCall(BlazePhoenixStaking.fundEmission, (a)));
    }
    function treasuryDoors(uint256 a) external {
        if (a % 2 == 0) _both(ADMIN, abi.encodeCall(BlazePhoenixStaking.withdrawReserve, (a)));
        else {
            uint256 had = t[0].balanceOf(TREASURY) + parked(0, TREASURY);
            if (_both(ADMIN, abi.encodeCall(BlazePhoenixStaking.sweepUndistributedEmission, ()))) swept += t[0].balanceOf(TREASURY) + parked(0, TREASURY) - had;
        }
    }
    /// The wallet at the cap, one wei under it, or empty: the next payment parks, parks all but one, or lands.
    function wallet(uint256 x, uint256 how) external {
        address u = _user(x);
        for (uint256 k; k < 2; ++k) {
            uint256 want = how % 3 == 0 ? 25_000_000e18 : how % 3 == 1 ? 25_000_000e18 - 1 : 0;
            uint256 has = t[k].balanceOf(u);
            if (has < want) { vm.prank(SINK); t[k].transfer(u, want - has); }
            else if (has > want) { vm.prank(u); t[k].transfer(SINK, has - want); }
        }
    }

    // ── time ────────────────────────────────────────────────────────────────────────────────────
    function _pass(uint256 d) internal returns (uint256) {
        uint256 now_ = vm.getBlockTimestamp();
        if (now_ + d > start + horizon) d = start + horizon - now_;
        vm.warp(now_ + d); vm.roll(vm.getBlockNumber() + d * 5);
        require(vm.getBlockTimestamp() == now_ + d, "setup: the clock did not move");
        return d;
    }
    /// Where the doors that move the clock stop. A walk still without a season of its own keeps the last 120
    /// days for it: the longest wait `_leaveDust` accepts, so no draw of silences can leave it without one.
    function _last() internal view returns (uint256 end) {
        end = start + horizon;
        if (_short() && horizon > 120 days) end -= 120 days;
        if (end < vm.getBlockTimestamp()) end = vm.getBlockTimestamp();
    }
    /// Blocks of 0.2 s: the clock moves one second in five blocks.
    function tick(uint256 blocks) external {
        _step(blocks);
        blocks = 1 + blocks % 30;
        fifth += blocks;
        vm.warp(_min(vm.getBlockTimestamp() + fifth / 5, _last()));
        vm.roll(vm.getBlockNumber() + blocks);
        fifth %= 5;
    }
    function silence(uint256 d) external {
        _step(d);
        d = _pass(_min(d % longest, _last() - vm.getBlockTimestamp()));
        if (d > silenceMax) silenceMax = d;
        _watch();
    }
    function longPause(uint256 d, uint256 x) external {
        _both(GUARDIAN, abi.encodeCall(BlazePhoenixStaking.pause, ()));
        d = _pass(_min(d % 200 days, _last() - vm.getBlockTimestamp()));
        if (d > pauseMax) pauseMax = d;
        _both(_user(x), abi.encodeCall(BlazePhoenixStaking.claimRewards, ()));    // the exits stay open
        _both(ADMIN, abi.encodeCall(BlazePhoenixStaking.unpause, ()));
    }

    // ── the properties ──────────────────────────────────────────────────────────────────────────
    /// 90M at a constant rate over eight years, and 24M, 12M, 6M, 3M, one per two years.
    function curve(uint256 dt) public pure returns (uint256 e) {
        if (dt > EIGHT_YEARS) dt = EIGHT_YEARS;
        e = 90_000_000e18 * dt / EIGHT_YEARS;
        uint256 b = 24_000_000e18;
        for (uint256 p; p < 4; ++p) {
            uint256 in_ = dt > p * 730 days ? _min(dt - p * 730 days, 730 days) : 0;
            e += b * in_ / 730 days;
            b /= 2;
        }
    }
    function check() external returns (string memory) {
        if (bytes(broken).length != 0) return broken;
        for (uint256 k; k < 2; ++k) {
            uint256 all; uint256 live;
            for (uint256 i; i <= _word(k, 3); ++i) {
                uint256 b = t[k].balanceOf(cell(k, i));
                all += b;
                if (i < _word(k, 2)) live += b;
                if (b > 25_000_000e18) return "a cell above the token cap";
            }
            uint256 out = t[k].balanceOf(SINK) + t[k].balanceOf(ADMIN) + t[k].balanceOf(TREASURY) + (k == 1 ? t[1].balanceOf(address(tracker)) : 0);
            for (uint256 i; i < users.length; ++i) out += t[k].balanceOf(users[i]);
            if (all + out != t[k].totalSupply()) return "a token left for an address nobody here holds";
            uint256 lhs = live + s[k].totalDebt() + s[k].totalBadDebt() + s[k].stakedOverdraw();
            uint256 rhs = s[k].totalStaked() + s[k].rewardReserve() + s[k].protocolReserve()
                + s[k].totalRewardDistributed() - s[k].totalRewardsPaid() + _word(k, 4) + _word(k, 5);
            if (lhs != rhs) return "the live cells are not the book plus what was set aside, to the wei";
            if (s[k].totalEmissionFunded() - s[k].rewardReserve() - swept > curve(vm.getBlockTimestamp() - start)) return "more emission left the reserve than the curve had released";
        }
        if (s[0].totalStaked() != s[1].totalStaked() || s[0].totalDebt() != s[1].totalDebt()
            || s[0].rewardReserve() != s[1].rewardReserve() || s[0].protocolReserve() != s[1].protocolReserve()
            || s[0].totalRewardDistributed() != s[1].totalRewardDistributed() || s[0].totalRewardsPaid() != s[1].totalRewardsPaid()
            || s[0].accRewardPerShare() != s[1].accRewardPerShare() || s[0].accInterestPerDebt() != s[1].accInterestPerDebt()
            || s[0].backing() != s[1].backing()) return "a push moved a total of the book";
        for (uint256 i; i < users.length; ++i) {
            address u = users[i];
            (bool a, bytes memory x) = address(s[0]).staticcall(abi.encodeCall(BlazePhoenixStaking.getUserInfo, (u)));
            (bool b, bytes memory y) = address(s[1]).staticcall(abi.encodeCall(BlazePhoenixStaking.getUserInfo, (u)));
            if (!a || !b || keccak256(x) != keccak256(y)) return "a push moved somebody's position";
            if (t[0].balanceOf(u) + parked(0, u) != t[1].balanceOf(u) + parked(1, u)) return "a push moved somebody's money";
        }
        _watch();
        return "";
    }

    /// In a state that is undone afterwards: every lock ends, whoever owes repays, and everybody takes the
    /// whole stake out, plus what it was quoted before the first of them moved, plus the bonus of any position
    /// its own sweeps closed. A wallet that never borrowed takes the principal of the ledger. All to the wei.
    /// Each probe lets somebody else go first: who books a loss, and in what order, must cost nobody a credit.
    function probeExits() external returns (string memory why) {
        uint256 id = vm.snapshotState();
        uint256 last = vm.getBlockTimestamp();
        uint256 owing;
        for (uint256 i; i < users.length; ++i) {
            (, uint256 un,,) = s[1].lockInfoOf(users[i]);
            if (un > last) last = un;
            if (s[1].isTrackedBorrower(users[i])) ++owing;
        }
        vm.warp(last); vm.roll(vm.getBlockNumber() + 20);
        uint256[] memory had = new uint256[](users.length);      // in hand, parked and quoted, all in one second
        uint256[] memory debts = new uint256[](users.length);
        for (uint256 i; i < users.length; ++i) {
            had[i] = _has(users[i]) + _quoted(users[i]);
            (, debts[i],,,,,,,,,,,,) = s[1].getUserInfo(users[i]);
        }
        uint256 retries; uint256 losses; uint256 credits; uint256 bonuses;   // the snapshot takes back what the handler counts
        for (uint256 i; i < users.length && bytes(why).length == 0; ++i) {
            uint256 how;
            uint256 x = (probes + i) % users.length;
            (why, how) = _exit(users[x], had[x], debts);
            if (how & AGAIN != 0) ++retries;
            if (how & PAID != 0) ++losses;
            if (how & CREDIT != 0) ++credits;
            if (how & BONUS != 0) ++bonuses;
        }
        vm.revertToState(id);
        ++probes;
        if (owing != 0) ++probesWithDebt;
        secondTry += retries; lossPaid += losses; withCredit += credits; withBonus += bonuses;
        if (bytes(why).length != 0) _break(why);
    }
    /// One wallet leaves: repay, claim, withdraw, and the booked losses paid if they hold the door. `had` was read
    /// before anybody left, so a credit lost to this exit, or to the sweep of an earlier one, shows.
    function _exit(address u, uint256 had, uint256[] memory debts) internal returns (string memory why, uint256 how) {
        delete earned;
        vm.roll(vm.getBlockNumber() + 11);   // a position an earlier sweep closed waits its blocks, as any entry
        (, uint256 debt,,,,,,,,,,,,) = s[1].getUserInfo(u);
        if (debt != 0) {
            _give(1, u, debt);
            if (!_act(u, abi.encodeCall(BlazePhoenixStaking.repay, (type(uint256).max)), debts)) return ("a borrower with the money cannot repay", 0);
            vm.roll(vm.getBlockNumber() + 11);
        }
        _claim(u, debts);
        (uint256 st,,,,,,,,,,,,,) = s[1].getUserInfo(u);
        if (!everBorrowed[u] && st != principal[u]) return ("a wallet that never borrowed does not have its principal", 0);
        if (st == 0) {
            // Nothing staked: the claim above is the whole exit, and what it was quoted has to be in hand, not quoted still.
            for (uint256 k; _quoted(u) != 0 && k < users.length; ++k) {
                uint256 loss = s[1].totalBadDebt();
                if (loss == 0) break;
                vm.startPrank(SINK); t[1].approve(address(s[1]), loss);
                (bool paid, ) = address(s[1]).call(abi.encodeCall(BlazePhoenixStaking.absorbBadDebt, (loss))); vm.stopPrank();
                if (!paid) return ("the booked loss cannot be paid", how);
                how |= PAID;
                _claim(u, debts);
            }
            if (_quoted(u) != 0) return ("a claim is still owed to a wallet with nothing staked", how);
            return (_off("a claim", _has(u), had + earned), how);
        }
        (bool ok, bool deferred) = _leave(u, st, debts);
        if (!ok) { how = AGAIN; _claim(u, debts); (ok, deferred) = _leave(u, st, debts); }
        // A booked loss shuts this door for everybody (docs/KNOWN_ISSUES.md). Nothing else may, and paying
        // it has to open it; the claim in between lets the sweep book the next one, if there is one.
        for (uint256 k; !ok && k < users.length; ++k) {
            uint256 loss = s[1].totalBadDebt();
            if (loss == 0) return ("a staker with no debt and no lock cannot take the principal out", how);
            vm.startPrank(SINK); t[1].approve(address(s[1]), loss);
            (ok, ) = address(s[1]).call(abi.encodeCall(BlazePhoenixStaking.absorbBadDebt, (loss))); vm.stopPrank();
            if (!ok) return ("the booked loss cannot be paid", how);
            how |= PAID;
            (ok, deferred) = _leave(u, st, debts);
            if (!ok) _claim(u, debts);
        }
        if (!ok) return ("the booked losses were paid and the exit stays shut", how);
        if (deferred) how |= CREDIT;
        if (earned != 0) how |= BONUS;
        if (_quoted(u) != 0) return ("something is still owed to a wallet that left", how);
        why = _off("an exit", _has(u), had + st + earned);
    }
    function _has(address u) internal view returns (uint256) { return t[1].balanceOf(u) + parked(1, u); }
    function _quoted(address u) internal view returns (uint256) { return s[1].pendingRewards(u) + s[1].pendingPureYield(u); }
    function _off(string memory what, uint256 got, uint256 owed) internal pure returns (string memory) {
        if (got == owed) return "";
        return string.concat(what, " left the wallet with ", vm.toString(got), " and not ", vm.toString(owed));
    }
    /// One call of the wallet that leaves. When the call sweeps, its caller earns the bonus of the positions it
    /// closes: read from the event the sweep emits after paying, and never past 5 % of the debt that position
    /// had before the exit began.
    function _act(address u, bytes memory data, uint256[] memory debts) internal returns (bool ok) {
        vm.recordLogs();
        vm.prank(u); (ok, ) = address(s[1]).call(data);
        Vm.Log[] memory l = vm.getRecordedLogs();
        for (uint256 i; ok && i < l.length; ++i) {
            if (l[i].emitter != address(s[1]) || l[i].topics[0] != BlazePhoenixStaking.MaintenanceSwept.selector) continue;
            if (l[i].topics[1] != bytes32(uint256(uint160(u)))) continue;
            uint256 bonus = abi.decode(l[i].data, (uint256));
            for (uint256 j; j < users.length; ++j) {
                if (l[i].topics[2] == bytes32(uint256(uint160(users[j]))) && bonus * 100 <= debts[j] * 5) earned += bonus;
            }
        }
    }
    function _claim(address u, uint256[] memory debts) internal { _act(u, abi.encodeCall(BlazePhoenixStaking.claimRewards, ()), debts); }
    /// The whole stake out in one withdrawal. `deferred`: the claim before it had left a credit unpaid.
    function _leave(address u, uint256 st, uint256[] memory debts) internal returns (bool ok, bool deferred) {
        deferred = _quoted(u) != 0;
        ok = _act(u, abi.encodeCall(BlazePhoenixStaking.withdraw, (st)), debts);
    }
    function _min(uint256 a, uint256 b) internal pure returns (uint256) { return a < b ? a : b; }

    function report(string memory tag) external {
        string memory f = vm.envOr("DEEP_LOG", string(""));
        if (bytes(f).length == 0) return;
        uint256[13] memory v = [tracker.pushed(), liveMax, silenceMax / 1 days, pauseMax / 1 days, parkedSeen, probes, probesWithDebt,
            secondTry, settled, ratioMax, s[1].totalLiquidations(), s[1].totalBadDebt(), (vm.getBlockTimestamp() - start) / 1 days];
        string memory line = string.concat(tag, "\t", vm.envOr("DEEP_SEED", string("-")));
        for (uint256 i; i < v.length; ++i) line = string.concat(line, "\t", vm.toString(v[i]));
        vm.writeLine(f, line);
        vm.writeLine(f, string.concat("BP\t", vm.envOr("DEEP_SEED", string("-")), "\t", vm.toString(lossPaid), "\t", vm.toString(withCredit), "\t", vm.toString(withBonus)));
    }
}

abstract contract TwinCampaign is Test {
    TwinHandler internal h;
    function _tag() internal pure virtual returns (string memory);
    function _target() internal {
        bytes4[] memory f = new bytes4[](16);
        f[0] = h.deposit.selector; f[1] = h.borrow.selector; f[2] = h.repay.selector; f[3] = h.withdraw.selector;
        f[4] = h.claimRewards.selector; f[5] = h.claimPureYield.selector; f[6] = h.lock.selector; f[7] = h.poke.selector;
        f[8] = h.liquidate.selector; f[9] = h.fund.selector; f[10] = h.treasuryDoors.selector; f[11] = h.wallet.selector;
        f[12] = h.tick.selector; f[13] = h.silence.selector; f[14] = h.longPause.selector; f[15] = h.probeExits.selector;
        targetContract(address(h));
        targetSelector(FuzzSelector({addr: address(h), selectors: f}));
    }
    /// The walk opens in dust and the fuzzer may bring it back there; the windows the opening settled do not count.
    uint256 internal opening;
    function _opensInDust() internal {
        bytes4[] memory f = new bytes4[](1); f[0] = h.leaveDust.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: f}));
        h.seekRoom();
        h.leaveDust(1);
        opening = h.dustWindows();
        h.ownSeasons();
        assertEq(h.dustSeasons(), 1, "setup: the walk opens under the minimum emission weight");
    }
    function _wentThroughDust() internal view {
        assertGt(h.seasonWindows(), 0, "vacuous run: no window settled under the minimum emission weight from the walk's own exit");
        assertGe(h.dustWindows(), opening + h.seasonWindows(), "the windows of the walk are among those after the opening");
    }
    function afterInvariant() public virtual {
        string memory why = h.probeExits();
        assertEq(why, "", "at the end of the walk");
        h.report(_tag());
    }
}

/// Eight years, silences of up to 400 days and pauses of up to 200.
contract TwinCustodyEightYearsTest is TwinCampaign {
    function _tag() internal pure override returns (string memory) { return "B8"; }
    function setUp() public {
        vm.warp(1_900_000_000); vm.roll(50_000_000);
        h = new TwinHandler(8 * 365 days, 400 days);
        _target(); _opensInDust();
    }
    function afterInvariant() public override { _wentThroughDust(); super.afterInvariant(); }
    /// The longest silences first, more than the eight years hold: the walk still has its own season.
    function test_SilencesThatFillTheYearsLeaveRoomForTheSeason() public {
        for (uint256 i; i < 12; ++i) h.silence(400 days - 1);
        for (uint256 i; i < 40 && h.seasonWindows() == 0; ++i) h.tick(i);
        _wentThroughDust();
    }
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 120
    function invariant_APushInsideADoorIsOutsideTheBook_AndDebtNeverHoldsPrincipal_EightYears() public {
        assertEq(h.check(), "", "a property of the walk");
        assertLe(h.ratioMax(), 0.586895e18, "a debt passed the eight-year bound of its stake");
    }
}

/// Debts opened inside the programme and left alone for twenty-five years after it; the walk goes on to the
/// hundredth: liquidations happen here, and nowhere inside the eight years.
abstract contract LongTail is TwinCampaign {
    function _staked(uint256 i) private view returns (uint256 st) { (st,,,,,,,,,,,,,) = h.s(1).getUserInfo(h.users(i)); }
    function _owes(uint256 i) private view returns (bool) { (, uint256 debt,,,,,,,,,,,,) = h.s(1).getUserInfo(h.users(i)); return debt != 0; }
    function _tag() internal pure override returns (string memory) { return "BL"; }
    function setUp() public {
        vm.warp(1_900_000_000); vm.roll(50_000_000);
        h = new TwinHandler(108 * 365 days, 10 * 365 days);
        for (uint256 i; i < 6; ++i) h.deposit(i, 3 + 5 * (i + 1) * 1e25 * 256, 0);
        h.silence(5 * 365 days - 1);
        h.withdraw(2, 1); h.withdraw(5, 1);          // two of the six keep one wei: their lock is long over and they owe nothing
        assertEq(_staked(2), 1, "setup: one wei of stake"); assertEq(_staked(5), 1, "setup: and another");
        for (uint256 i; i < 4; ++i) h.borrow(i, i % 2 == 0 ? 0 : 2 + 3 * 256 * 7e23);
        assertTrue(_owes(0) && _owes(1) && _owes(3), "setup: three loans are open");
        assertFalse(_owes(2), "setup: one wei borrows nothing");
        h.silence(3 * 365 days + 1);
        assertEq(vm.getBlockTimestamp(), h.start() + 8 * 365 days, "setup: the programme has ended");
        h.silence(10 * 365 days - 1); h.silence(10 * 365 days - 1); h.silence(5 * 365 days);
        assertGt(h.s(1).totalDebt(), 0, "setup: debts are open twenty-five years after it");
        assertEq(h.s(1).totalLiquidations(), 0, "setup: and nobody was liquidated yet");
        assertGt(h.ratioMax(), 0.6e18, "setup: a loan has aged past any it could be opened at");
        _target();
    }
}
contract TwinCustodyLongTailTest is LongTail {
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 120
    function invariant_APushInsideADoorIsOutsideTheBook_AndOnlyABookedLossHoldsPrincipal_LongTail() public {
        assertEq(h.check(), "", "a property of the walk");
    }
}
