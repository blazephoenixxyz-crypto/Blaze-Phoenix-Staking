// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {TwinHandler, TwinCampaign} from "./TwinCustody.invariant.t.sol";

// The twin walk with emergencies in it: a guardian declares one at any point, wallets leave, others are
// synced, tranches still arrive, days go by, and the admin ends it. Nobody robs the book here, so an
// emergency must cost nobody a wei of principal, and nothing may run while it lasts.
//
// Mutants that turn it red: the clocks are not slid at the end of an emergency; the exit keeps the debt
// in the total.
contract TwinEmergencyHandler is TwinHandler {
    uint256 public emergencies;
    uint256 public exits;
    uint256 public exitsOwing;
    uint256 public haltMax;
    uint256 public quiet;           // halts nobody touched with somebody staked: only the end of it moves the clocks
    uint256 public halted;          // what the curve released while an emergency lasted: nobody may be paid it

    constructor() TwinHandler(EIGHT_YEARS, 400 days) {}

    function emergency(uint256 seed, uint256 d) external {
        if (!_both(GUARDIAN, abi.encodeCall(BlazePhoenixStaking.declareEmergency, ()))) { _break("a guardian could not declare an emergency"); return; }
        ++emergencies;
        uint256 from = vm.getBlockTimestamp();
        uint256 owed = s[0].accInterestPerDebt(); uint256 earned = s[0].accRewardPerShare();
        uint256 left = exits; uint256 funded = s[0].totalEmissionFunded();
        uint256[] memory credit = _credits();
        uint256 steps = 1 + seed % 6;
        for (uint256 i; i < steps; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, d, i)));
            if (r % 3 != 0) _pass((r >> 8) % 60 days);
            address u = _user(r >> 40);
            uint256 what = (r >> 72) % 8;
            if (what < 4) _leave(u);
            else if (what < 6) _both(u, abi.encodeCall(BlazePhoenixStaking.syncEquity, (_user(r >> 80))));
            else if (what == 6) fund(r >> 88);
            else _both(u, abi.encodeCall(BlazePhoenixStaking.claimRewards, ()));       // closed, for both alike
        }
        if (s[0].accInterestPerDebt() != owed) _break("interest ran during an emergency");
        if (s[0].accRewardPerShare() != earned) _break("emission ran during an emergency");
        if (!_both(ADMIN, abi.encodeCall(BlazePhoenixStaking.cancelEmergency, ()))) _break("an emergency over a whole book cannot be ended");
        _both(ADMIN, abi.encodeCall(BlazePhoenixStaking.unpause, ()));
        uint256[] memory after_ = _credits();
        for (uint256 i; i < users.length; ++i) if (after_[i] > credit[i] + 2) _break("somebody earned while an emergency lasted");
        if (exits == left && s[0].totalEmissionFunded() == funded && s[0].totalStaked() != 0) ++quiet;
        uint256 to = vm.getBlockTimestamp();
        if (to - from > haltMax) haltMax = to - from;
        halted += curve(to - start) - curve(from - start);
    }
    /// What each wallet would be paid now, emission and yield: a halt may not add to it (two floors, two wei).
    function _credits() internal view returns (uint256[] memory c) {
        c = new uint256[](users.length);
        for (uint256 i; i < c.length; ++i) c[i] = s[0].pendingRewards(users[i]) + s[0].pendingPureYield(users[i]);
    }
    function _leave(address u) internal {
        (uint256 st, uint256 debt,,,,,,,,,,,,) = s[0].getUserInfo(u);
        uint256 had = t[0].balanceOf(u) + parked(0, u);
        if (!_both(u, abi.encodeCall(BlazePhoenixStaking.emergencyWithdraw, ()))) { _break("an exit from an emergency was refused"); return; }
        uint256 got = t[0].balanceOf(u) + parked(0, u) - had;
        if (!everBorrowed[u] && got != principal[u]) _break("a wallet that never borrowed left an emergency without its principal");
        if (got > (st > debt ? st - debt : 0)) _break("an exit paid more than the stake less the loan");
        (st, debt,,,,,,,,,,,,) = s[0].getUserInfo(u);
        if (st + debt != 0) _break("an exit left a position behind");
        ++exits; if (everBorrowed[u]) ++exitsOwing;
        principal[u] = 0; everBorrowed[u] = false;
    }
    function checkHalts() external view returns (string memory) {
        uint256 out = s[0].totalEmissionFunded() - s[0].rewardReserve() - swept;
        // four wei a halt: the literal curve is floored at both ends of each
        return out > curve(vm.getBlockTimestamp() - start) + 4 * emergencies - halted ? "what the curve released during an emergency was paid to somebody" : "";
    }
    function reportHalts() external {
        string memory f = vm.envOr("DEEP_LOG", string(""));
        if (bytes(f).length == 0) return;
        vm.writeLine(f, string.concat("EH\t", vm.envOr("DEEP_SEED", string("-")), "\t", vm.toString(emergencies), "\t", vm.toString(exits), "\t",
            vm.toString(exitsOwing), "\t", vm.toString(haltMax / 1 days), "\t", vm.toString(halted / 1e18), "\t", vm.toString(quiet)));
    }
}

contract TwinEmergenciesTest is TwinCampaign {
    TwinEmergencyHandler internal e;
    function _tag() internal pure override returns (string memory) { return "EM"; }
    function setUp() public {
        vm.warp(1_900_000_000); vm.roll(50_000_000);
        e = new TwinEmergencyHandler(); h = e;
        _target(); _opensInDust();
        bytes4[] memory f = new bytes4[](1); f[0] = e.emergency.selector;
        targetSelector(FuzzSelector({addr: address(e), selectors: f}));
    }
    /// forge-config: default.invariant.runs = 16
    /// forge-config: default.invariant.depth = 120
    function invariant_AnEmergencyOverAWholeBookCostsNobodyPrincipalAndPaysNobodyTheHalt() public {
        assertEq(e.check(), "", "a property of the walk");
        assertEq(e.checkHalts(), "", "the halt");
    }
    function afterInvariant() public override { _wentThroughDust(); super.afterInvariant(); e.reportHalts(); }
}
