// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// Custody under a token that caps what any single address may hold (the live BZPX: 250 bps of a
// 1 000 000 000e18 supply = 25 000 000e18, checked on the receiver, no exemption for the protocol).
//
//   E1  for every cell c, after every transfer in:  balanceOf(c) <= cellCap <= token cap
//       and  sum_c balanceOf(c) == backing()
//   E2  every payment delivers what the receiver can hold and parks the rest in its name
//       (BlazePhoenixCustody.pay; see Parking.t.sol): delivered + parked' == amount + parked.
//
// RED on 0d3e121 (one contract holds every stake and the 135M; cap 30M): see the commit message.

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {LiveTokenMock, LiveTrackerMock} from "./LiveTokenMock.sol";
import {NewStaking} from "./NewStaking.sol";
import {Pot} from "../Pot.sol";

contract CellCustodyTest is Test {
    uint256 constant CAP_LITERAL = 15_000_000e18;   // per-wallet stake cap, published
    uint256 constant W           = 25_000_000e18;   // token wallet cap: 1e27 * 250 / 10 000
    uint256 constant EMISSION    = 135_000_000e18;

    LiveTokenMock token;
    BlazePhoenixStaking staking;
    address admin = address(0xA11CE);      // funder: exempt today (the creator), holds the emission
    address treasury = address(0x713A5);   // NOT exempt
    address sink = address(0x51);          // exempt, stands for the pool: where wallets empty to
    address alice = address(0x1);
    address bob = address(0x2);
    address guardian = address(0x6);

    function setUp() public {
        vm.warp(1_900_000_000);
        token = new LiveTokenMock();
        token.setExempt(admin, true);
        token.setExempt(sink, true);
        token.mint(admin, EMISSION);
        token.mint(alice, 20_000_000e18);
        token.mint(bob, 20_000_000e18);
        token.mint(sink, 1_000_000_000e18 - EMISSION - 40_000_000e18);   // supply 1e27 -> cap 25M
        assertEq(token.walletCap(), W, "the mock's cap is the live one");
        staking = _deploy(W);
    }

    function _deploy(uint256 cellCap) internal returns (BlazePhoenixStaking s) {
        vm.startPrank(admin);
        s = NewStaking.make(address(token), treasury, cellCap);
        s.grantRole(keccak256("GUARDIAN_ROLE"), guardian);
        vm.stopPrank();
        address[3] memory who = [admin, alice, bob];
        for (uint256 i; i < 3; ++i) { vm.prank(who[i]); token.approve(address(s), type(uint256).max); }
    }

    /// E1, read from the token: no custody address above the cap, and the parts sum to `backing()`.
    function _assertCustody(BlazePhoenixStaking s) internal view returns (uint256 n) {
        address[] memory h = NewStaking.holders(s, address(token));
        uint256 sum;
        for (uint256 i; i < h.length; ++i) {
            uint256 b = token.balanceOf(h[i]);
            assertLe(b, token.walletCap(), "a custody address above the token cap");
            sum += b;
        }
        assertEq(sum, s.backing(), "backing() is not the sum of what the cells hold");
        return h.length;
    }

    /// The same read with donations in play: every cell under the cap, and the cells hold `total`.
    function _assertCells(BlazePhoenixStaking s, uint256 total) internal view {
        address[] memory h = NewStaking.holders(s, address(token));
        uint256 sum;
        for (uint256 i; i < h.length; ++i) {
            uint256 b = token.balanceOf(h[i]);
            assertLe(b, token.walletCap(), "a custody address above the token cap");
            sum += b;
        }
        assertEq(sum, total, "the cells do not hold stakes + donations");
    }

    uint256 _t = 1_900_000_000;
    uint256 _b = 1;
    /// Explicit clock: under via-IR a `block.timestamp` read after a warp may be the cached one.
    function _skip() internal { _t += 91 days; _b += 11; vm.warp(_t); vm.roll(_b); }

    function _empty(address who) internal {
        uint256 b = token.balanceOf(who);
        vm.prank(who); token.transfer(sink, b);
    }

    // ── the 15M per-wallet cap ──────────────────────────────────────────────────────────────
    function test_WalletCapFifteenMillionSettlesAndOneWeiMoreIsRefused() public {
        vm.prank(alice); staking.deposit(CAP_LITERAL - 1_000e18, 90);
        vm.prank(alice);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.deposit(1_000e18 + 1, 90);
        vm.prank(alice); staking.deposit(1_000e18, 90);
        (uint256 staked, , , , , , , , , , , , , ) = staking.getUserInfo(alice);
        assertEq(staked, CAP_LITERAL, "exactly the cap settled");
        vm.prank(alice);
        vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector);
        staking.deposit(1_000e18, 90);
    }

    // ── two stakers at the cap: 30M in custody, above what one address may hold ─────────────
    function test_TwoStakersOfFifteenMillionSpanCellsUnderTheTokenCap() public {
        vm.prank(alice); staking.deposit(CAP_LITERAL, 90);
        vm.prank(bob);   staking.deposit(CAP_LITERAL, 90);
        assertEq(staking.backing(), 2 * CAP_LITERAL, "30M held");
        assertEq(_assertCustody(staking), 2, "30M at 25M a cell is two cells");
        _skip();
        vm.prank(alice); staking.withdraw(CAP_LITERAL);
        vm.prank(bob);   staking.withdraw(CAP_LITERAL);
        assertEq(token.balanceOf(alice), 20_000_000e18, "alice whole");
        assertEq(token.balanceOf(bob), 20_000_000e18, "bob whole");
        assertEq(staking.backing(), 0, "nothing left behind");
        assertEq(Pot.live(staking), 0, "a drained cell leaves the live count");
    }

    // ── the hatch pays a whole 15M position while 30M is in custody ─────────────────────────
    function test_EmergencyWithdrawOfFifteenMillionPaysAFreshWallet() public {
        vm.prank(alice); staking.deposit(CAP_LITERAL, 90);
        vm.prank(bob);   staking.deposit(CAP_LITERAL, 90);
        vm.prank(guardian); staking.declareEmergency();
        _empty(alice);
        vm.prank(alice); staking.emergencyWithdraw();
        assertEq(token.balanceOf(alice), CAP_LITERAL, "the hatch paid the whole position");
        vm.prank(bob); staking.emergencyWithdraw();      // bob still holds 5M: 20M <= 25M
        assertEq(token.balanceOf(bob), 20_000_000e18, "bob whole");
        _assertCustody(staking);
    }

    // ── the 135M: funded in one call, no address above the cap ──────────────────────────────
    function test_FundingTheFullEmissionNeverPutsACellAboveTheTokenCap() public {
        vm.prank(admin); staking.fundEmission(EMISSION);
        assertEq(staking.rewardReserve(), EMISSION, "reserve");
        assertEq(staking.backing(), EMISSION, "backing");
        assertEq(_assertCustody(staking), 6, "135M at 25M a cell is six cells");
        assertTrue(staking.isSolvent(), "solvent");
    }

    // ── the 135M paid out over the eight years, quarter by quarter ──────────────────────────
    function test_EmissionPaidOverEightYearsNeverPutsAnAddressAboveTheTokenCap() public {
        vm.prank(admin); staking.fundEmission(EMISSION);
        vm.prank(alice); staking.deposit(CAP_LITERAL, 90);
        vm.prank(bob);   staking.deposit(CAP_LITERAL, 90);
        uint256 sinkBefore = token.balanceOf(sink);
        for (uint256 q; q < 33; ++q) {
            _skip();
            vm.prank(alice); staking.claimRewards();
            vm.prank(bob);   staking.claimRewards();
            assertLe(token.balanceOf(alice), W, "alice above the cap");
            assertLe(token.balanceOf(bob), W, "bob above the cap");
            _assertCustody(staking);
            _empty(alice); _empty(bob);
        }
        assertGt(_t, staking.emissionEnd(), "the programme ran to its close");
        uint256 paid = token.balanceOf(sink) - sinkBefore - 2 * 5_000_000e18;   // less the idle 5M each
        assertEq(paid + staking.rewardReserve(), EMISSION - (staking.backing() - 2 * CAP_LITERAL - staking.rewardReserve()),
            "every funded token is paid, still in reserve, or accrued in custody");
        assertGt(paid, 134_000_000e18, "the programme paid out");
        assertTrue(staking.isSolvent(), "solvent at the close");
    }

    // ── an exempt wallet that loses its exemption ───────────────────────────────────────────
    function test_AnExemptFunderLosingExemptionChangesNothing() public {
        vm.prank(admin); staking.fundEmission(EMISSION);
        token.setExempt(admin, false);                    // the funder is revoked after funding
        token.setExempt(alice, true);                     // alice was exempt and held 40M...
        token.mint(alice, 20_000_000e18);
        vm.prank(alice); staking.deposit(CAP_LITERAL, 90);
        token.setExempt(alice, false);                    // ...and is revoked while holding 25M
        _skip();
        vm.prank(alice); staking.withdraw(CAP_LITERAL);   // 25M + 15M would not fit: custody parks it (E2)
        assertEq(token.balanceOf(alice), W, "the full wallet took nothing");
        _empty(alice);                                    // sending is never capped
        vm.prank(alice); staking.claimRewards();          // the parked leaves once the wallet has room
        assertGe(token.balanceOf(alice), CAP_LITERAL, "the position left once the wallet had room");
        _assertCustody(staking);
        assertTrue(staking.isSolvent(), "solvent");
    }

    // ── the sweep pays what fits and parks the rest for the treasury (E2) ──────────────────
    // Specification changed in c6 (decision of 21/12): the sweep no longer clamps each call to one
    // quantum of MAX_STAKE_PER_WALLET. It takes the whole residue out of the reserve in one call;
    // custody delivers what the treasury wallet can hold and parks the rest in its name, and the
    // treasury collects it with claimRewards(). Conservation to the wei:
    //     delivered + parked[treasury] == residue,   sum of claims == parked,   cells == backing().
    // RED on 778d644 (one quantum a call: the treasury received 15M, the reserve kept 120M).
    uint256 constant BOOK = 0x33d60ae4ea70995b3598336e6d9a3bacf463b2a6d40580f8e2e464150874cffd;
    function _parked(address who) internal view returns (uint256) {
        return uint256(vm.load(address(staking), keccak256(abi.encode(who, BOOK + 6))));
    }
    function _parkedTotal() internal view returns (uint256) { return uint256(vm.load(address(staking), bytes32(BOOK + 5))); }

    function test_SweepPaysWhatFitsAndParksTheRestForTheTreasury() public {
        vm.prank(admin); staking.fundEmission(EMISSION);
        vm.warp(staking.emissionEnd() + 1);
        uint256 backing0 = staking.backing();
        vm.prank(admin); staking.sweepUndistributedEmission();
        assertEq(staking.rewardReserve(), 0, "the whole residue leaves the reserve in one call");
        assertEq(token.balanceOf(treasury), W, "the treasury wallet is filled to the token cap");
        assertEq(_parked(treasury), EMISSION - W, "the rest is parked in the treasury's name");
        assertEq(_parkedTotal(), EMISSION - W, "parkedTotal follows parked");
        assertEq(token.balanceOf(treasury) + _parked(treasury), EMISSION, "delivered + parked == residue, to the wei");
        assertEq(backing0 - staking.backing(), EMISSION, "the book moves by the residue, parked included");
        _assertCells(staking, staking.backing() + _parkedTotal());   // cells == backing + parked
        vm.prank(admin);
        vm.expectRevert(BlazePhoenixStaking.Staking__ZeroAmount.selector);
        staking.sweepUndistributedEmission();                 // nothing left to sweep

        uint256 collected = token.balanceOf(treasury);
        uint256 claims;
        while (_parked(treasury) != 0) {
            _empty(treasury);
            uint256 before = _parked(treasury);
            vm.prank(treasury); staking.claimRewards();       // no position: only the parked
            uint256 got = token.balanceOf(treasury);
            assertEq(got, before < W ? before : W, "each claim delivers what fits");
            assertEq(_parked(treasury), before - got, "and parks exactly the rest");
            collected += got;
            ++claims;
        }
        assertEq(collected, EMISSION, "conservation: the treasury collected the residue, to the wei");
        assertEq(claims, (EMISSION - W + W - 1) / W, "ceil(parked / W) claims");
        assertEq(_parkedTotal(), 0, "nothing parked");
        _assertCustody(staking);
        assertTrue(staking.isSolvent(), "solvent");
    }

    /// The cells hold less than what is parked in them: nothing is left for the book. `backing()` says
    /// zero and answers, so the breaker opens and an exit is not stopped by the arithmetic.
    function test_BackingReadsZeroWhenTheCellsHoldLessThanWhatIsParked() public {
        vm.prank(admin); staking.fundEmission(EMISSION);
        uint256 end = staking.emissionEnd();
        vm.warp(end - 90 days);                                    // a stake for the last quarter only
        vm.prank(alice); staking.deposit(1_000_000e18, 90);
        vm.warp(end + 1);
        vm.prank(admin); staking.sweepUndistributedEmission();
        uint256 parked = _parkedTotal();
        assertGt(parked, 0, "setup: nothing parked");
        Pot.lose(staking, Pot.held(staking) - (parked - 1));
        (bool ok, bytes memory r) = address(staking).staticcall(abi.encodeCall(staking.backing, ()));
        assertTrue(ok, "backing() reverted");
        assertEq(abi.decode(r, (uint256)), 0, "nothing is left for the book");
        assertFalse(staking.isSolvent(), "a breach");
        staking.tripBreaker();
        vm.prank(alice); (ok, ) = address(staking).call(abi.encodeCall(staking.emergencyWithdraw, ()));
        assertTrue(ok, "the exit answers");
    }

    // ── the token's reward tracker, live ────────────────────────────────────────────────────
    function _liveTracker() internal returns (LiveTrackerMock tr) {
        tr = new LiveTrackerMock(token);
        token.setExempt(address(tr), true);
        vm.prank(sink); token.transfer(address(tr), 1_000e18);
        token.setRewardTracker(address(tr));
    }

    /// A tracker switched on over a cell that is already open pays it inside the deposit. The door
    /// settles as without it, bob is credited with what he sent, and what the tracker paid is excess,
    /// to the wei. An earlier version of this test asked for a refusal; the specification changed
    /// because no door, an exit least of all, is refused for money that came in. Renouncing still
    /// stops the payments.
    function test_ATrackerPushIsExcessAndRefusesNoDoor() public {
        vm.prank(alice); staking.deposit(1_000_000e18, 90);        // opens the first cell, no tracker yet
        LiveTrackerMock tr = _liveTracker();
        vm.prank(bob); staking.deposit(1_000_000e18, 90);
        uint256 pushed = tr.pushed();
        assertGt(pushed, 0, "setup: the tracker paid the cell");
        assertEq(uint256(vm.load(address(staking), bytes32(BOOK + 4))), pushed, "excess is what it paid, to the wei");
        assertEq(staking.totalStaked(), 2_000_000e18, "nobody is credited with it");
        assertEq(staking.backing(), 2_000_000e18, "nor is the book");
        NewStaking.renounce(NewStaking.holders(staking, address(token))[0]);   // anyone may
        vm.prank(bob); staking.deposit(1_000_000e18, 90);
        assertEq(tr.pushed(), pushed, "a renounced cell is pushed nothing");
        assertEq(staking.backing(), 3_000_000e18, "backing");
        _assertCells(staking, 3_000_000e18 + pushed);
    }

    function test_CellsOpenedUnderALiveTrackerAreBornRenounced() public {
        LiveTrackerMock tr = _liveTracker();
        vm.prank(admin); staking.fundEmission(EMISSION);
        vm.prank(alice); staking.deposit(CAP_LITERAL, 90);
        assertEq(tr.pushed(), 0, "no cell was ever pushed to");
        assertEq(_assertCustody(staking), 6, "150M at 25M a cell is six cells");
    }

    // ── a token without a cap: one cell, the book of today ──────────────────────────────────
    function test_UncappedTokenUsesOneCell() public {
        token.setMaxWalletBps(10_000);
        BlazePhoenixStaking s = _deploy(type(uint256).max);
        vm.prank(admin); s.fundEmission(EMISSION);
        vm.prank(alice); s.deposit(CAP_LITERAL, 90);
        assertEq(_assertCustody(s), 1, "one cell holds everything");
        assertEq(s.backing(), EMISSION + CAP_LITERAL, "backing");
    }

    // ── META-META: E1 blind, over the cap, the order of moves and donations ─────────────────
    /// Pre-registered failure: any custody address above the token cap, the cells not holding
    /// stakes + donations, backing() != stakes + what was donated to a cell while it was in the
    /// count, or a refused in-cap move. (c2 asserted backing() == sum of every opened cell; a
    /// donation to a drained cell made that false by design: it is excess, CellDust.t.sol.)
    function testFuzz_CustodyConservesAndEveryCellStaysUnderTheCap(uint16 bps, uint256[12] memory seeds) public {
        // token cap 20M..60M. Not below 20M: alice and bob each own 20M in all, and a withdraw that
        // would leave a WALLET above the token cap is refused by the token (the receiver empties it
        // first; test_AnExemptFunderLosingExemptionChangesNothing). The cells are what is fuzzed here.
        bps = uint16(bound(bps, 200, 600));
        token.setMaxWalletBps(bps);
        BlazePhoenixStaking s = _deploy(token.walletCap());
        address[2] memory who = [alice, bob];
        uint256[2] memory staked;
        uint256 donated;
        uint256 donatedLive;
        for (uint256 k; k < 12; ++k) {
            uint256 u = seeds[k] & 1;
            uint256 op = (seeds[k] >> 1) % 3;
            _skip();
            if (op == 0 && staked[u] <= CAP_LITERAL - 1_000e18) {
                uint256 a = bound(seeds[k] >> 8, 1_000e18, CAP_LITERAL - staked[u]);
                vm.prank(who[u]); s.deposit(a, 90);
                staked[u] += a;
                if (staked[u] >= 2_000e18) {
                    // no deposit brings a cell less than 1,000 tokens: a repayment brings it a single wei
                    vm.startPrank(who[u]);
                    s.borrow(1_000e18); s.repay(1);
                    assertEq(s.backing() + 1_000e18 - 1, staked[0] + staked[1] + donatedLive, "a wei repaid is not in the book");
                    s.repay(1_000e18 - 1);
                    vm.stopPrank();
                }
            } else if (op == 1 && staked[u] != 0) {
                uint256 a = bound(seeds[k] >> 8, 1, staked[u]);
                vm.prank(who[u]); s.withdraw(a);
                staked[u] -= a;
            } else {
                address[] memory h = NewStaking.holders(s, address(token));
                if (h.length == 0) continue;
                address c = h[(seeds[k] >> 8) % h.length];
                uint256 room = token.walletCap() - token.balanceOf(c);
                uint256 a = bound(seeds[k] >> 16, 0, room < 3_000_000e18 ? room : 3_000_000e18);
                uint256 before = s.backing();
                vm.prank(sink); token.transfer(c, a);              // a donation straight into a cell
                donated += a;
                donatedLive += s.backing() - before;               // in the book only if the cell is counted
            }
            _assertCells(s, staked[0] + staked[1] + donated);
            assertEq(Pot.live(s), Pot.needed(s), "E1 shape: the live cells are the ones their sum needs");
            assertEq(s.backing(), staked[0] + staked[1] + donatedLive, "backing() != stakes + live donations");
            assertEq(token.balanceOf(alice) + staked[0], 20_000_000e18, "alice: wallet + stake moved");
            assertEq(token.balanceOf(bob) + staked[1], 20_000_000e18, "bob: wallet + stake moved");
            assertGe(s.backing() + 0, staked[0] + staked[1], "custody below the stakes");
            assertLe(s.backing(), staked[0] + staked[1] + donated, "custody above stakes + donations");
        }
    }
}
