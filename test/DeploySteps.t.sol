// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================
//  script/Deploy.s.sol, step by step: Deploy, FundTranche, ReadBack.
//
//  BZPX limits what an ordinary wallet may hold, so the BZPX a wallet signs with
//  here came to it by a transfer the token itself judged. The suite runs twice:
//  below on the imitation that enforces the limit, and in
//  test/fork/DeploySteps.fork.t.sol on the live token.
//
//  Each refusal is met by its exact words, next to the case one unit away that
//  goes through. The emission the tests compare with is written here from the
//  published numbers, not read from the contract.
//  Mutants: .github/scripts/mutants.py, "launch: ..." entries.
// =============================================================================

import {Test, Vm} from "forge-std/Test.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {BlazePhoenixCustody} from "../src/BlazePhoenixCustody.sol";
import {BlazePhoenixStaking} from "../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCell} from "../src/BlazePhoenixCell.sol";
import {StakingStep, Deploy, FundTranche, ReadBack} from "../script/Deploy.s.sol";
import {LiveTokenMock} from "./livetoken/LiveTokenMock.sol";
import {Pot} from "./Pot.sol";

interface IToken {
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function maxWalletBps() external view returns (uint16);
    function allowance(address, address) external view returns (uint256);
    function exemptFromMaxWallet(address) external view returns (bool);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
}

/// A stranger's contract: it answers every question by asking the real staking, and keeps the tranche.
contract LookAlike {
    BlazePhoenixStaking internal immutable real;
    uint256 internal extra;
    constructor(BlazePhoenixStaking r, address token, uint256 cellCap) { real = r; BlazePhoenixCustody.init(token, cellCap); }
    function fundEmission(uint256 a) external { BlazePhoenixCustody.pull(msg.sender, a); extra += a; }
    function totalEmissionFunded() external view returns (uint256) { return real.totalEmissionFunded() + extra; }
    function rewardReserve() external view returns (uint256) { return real.rewardReserve() + extra; }
    function backing() public view returns (uint256) { return BlazePhoenixCustody.balance(); }
    fallback() external {
        (bool ok, bytes memory r) = address(real).staticcall(msg.data);
        require(ok, "the real one refused");
        assembly ("memory-safe") { return(add(r, 32), mload(r)) }
    }
}

/// A contract that is not a staking one, and refuses every question with one word that is not zero.
contract RefusesWithAWord {
    fallback() external { assembly ("memory-safe") { mstore(0, 1) revert(0, 32) } }
}

/// A contract that is not a staking one, and burns whatever gas a question brings.
contract BurnsItsGas { fallback() external { assembly ("memory-safe") { invalid() } } }

/// The inner functions of the three steps, which the script lets nobody call.
contract DeployOpen is Deploy {
    function launch(Params memory p, uint256 pk) external returns (BlazePhoenixStaking) { return _launch(p, pk); }
}
contract FundTrancheOpen is FundTranche {
    function fund(Params memory p, BlazePhoenixStaking s, uint256 pk, uint256 d) external { _fund(p, s, pk, d); }
}
contract ReadBackOpen is ReadBack {
    function check(Params memory p, BlazePhoenixStaking s) external view { _check(p, s); }
}
/// The question the three steps ask about the other contracts of the wallet, without the environment.
contract AsksForOne is StakingStep {
    function alone(Params memory p, address but) external view { _alone(p, but); }
}

abstract contract DeploySteps is Test {
    uint256 internal constant PROGRAMME = 135_000_000e18;
    uint256 internal constant EIGHT_YEARS = 8 * 365 days;
    uint256 internal constant DUST = 1e10;                      // docs/KNOWN_ISSUES.md: 0.00000001 BZPX
    bytes32 internal constant ADMIN    = keccak256("ADMIN_ROLE");
    bytes32 internal constant GUARDIAN = keccak256("GUARDIAN_ROLE");
    uint256 internal constant PK  = uint256(keccak256("staking launch rehearsal: a key nobody uses"));
    uint256 internal constant PK2 = uint256(keccak256("staking launch rehearsal: the second wallet"));

    IToken      internal T;
    address     internal rich;                                  // exempt from the limit: where the supply is
    uint256     internal cap;
    DeployOpen      internal launcher;
    FundTrancheOpen internal funder;
    ReadBackOpen    internal reader;
    address internal first    = vm.addr(PK);
    address internal second   = vm.addr(PK2);
    string internal constant TWO_PAID = ". Sign nothing more: with launched() empty, run ReadBack with that address. If it names another one, two are paid: fund neither until it is decided which one is the programme";
    address internal treasury = makeAddr("rehearsal treasury");
    address internal guardian = makeAddr("rehearsal guardian");
    address internal alice    = makeAddr("rehearsal alice");
    address internal bob      = makeAddr("rehearsal bob");

    /// Sets T and rich.
    function _token() internal virtual;

    function setUp() public virtual {
        _token();
        cap = T.totalSupply() * T.maxWalletBps() / 10_000;
        assertEq(cap, 25_000_000e18, "setup: the token holds a wallet to 25M");
        assertFalse(T.exemptFromMaxWallet(first), "setup: the first wallet is an ordinary one");
        assertFalse(T.exemptFromMaxWallet(second), "setup: so is the second");
        (launcher, funder, reader) = (new DeployOpen(), new FundTrancheOpen(), new ReadBackOpen());
    }

    // ── helpers ────────────────────────────────────────────────────────────────────────────────

    /// What the programme has released `dt` seconds after its start, from the published numbers: 90M
    /// spread over the eight years, and 24M, 12M, 6M and 3M more, one part for each two years.
    function _schedule(uint256 dt) internal pure returns (uint256 sum) {
        if (dt >= EIGHT_YEARS) return PROGRAMME;
        uint256 turn = EIGHT_YEARS / 4;
        sum = uint256(90_000_000e18) / EIGHT_YEARS * dt;
        uint256 extra = 24_000_000e18;
        for (; dt >= turn; dt -= turn) { sum += extra; extra /= 2; }
        sum += extra / turn * dt;
    }
    function _give(address to, uint256 a) internal { vm.prank(rich); assertTrue(T.transfer(to, a), "setup: the transfer"); }
    function _on(uint256 dt) internal { vm.warp(vm.getBlockTimestamp() + dt); vm.roll(vm.getBlockNumber() + dt / 2 + 1); }
    function _age(BlazePhoenixStaking s) internal view returns (uint256) { return vm.getBlockTimestamp() - s.emissionStart(); }
    function _p(uint256 funded) internal view returns (StakingStep.Params memory) {
        return StakingStep.Params({bzpx: address(T), treasury: treasury, guardian: guardian, admin: second, deployer: first, funded: funded});
    }
    /// A step that reverts leaves its broadcast open, and the next one would trip over it.
    function _quiet() internal { (bool ok, ) = address(vm).call(abi.encodeWithSignature("stopBroadcast()")); ok; }
    function _words(bytes memory why) internal pure returns (string memory) {
        if (why.length < 68 || bytes4(why) != bytes4(0x08c379a0)) return vm.toString(why);
        bytes memory tail = new bytes(why.length - 4);
        for (uint256 i; i < tail.length; ++i) tail[i] = why[i + 4];
        return abi.decode(tail, (string));
    }

    /// The launch is Deploy and the first FundTranche. A step that must go through: if it does not, the test says which one and in whose words.
    function _launches(StakingStep.Params memory p, uint256 reserveDays, string memory what) internal returns (BlazePhoenixStaking s) {
        try launcher.launch(p, PK) returns (BlazePhoenixStaking got) { s = got; }
        catch (bytes memory why) { _quiet(); assertTrue(false, string.concat(what, ", refused: ", _words(why))); }
        _funds(p, s, PK, reserveDays, what);
    }
    function _funds(StakingStep.Params memory p, BlazePhoenixStaking s, uint256 pk, uint256 reserveDays, string memory what) internal {
        try funder.fund(p, s, pk, reserveDays) {}
        catch (bytes memory why) { _quiet(); assertTrue(false, string.concat(what, ", refused: ", _words(why))); }
    }
    function _reads(StakingStep.Params memory p, BlazePhoenixStaking s, string memory what) internal view {
        try reader.check(p, s) {} catch (bytes memory why) { assertTrue(false, string.concat(what, ", refused: ", _words(why))); }
    }
    /// Deploy refuses, and in these words.
    function _noLaunch(StakingStep.Params memory p, bytes memory words) internal {
        vm.expectRevert(words); launcher.launch(p, PK); _quiet();
    }
    /// Deploy goes through, and the first tranche is refused in these words.
    function _noFirst(StakingStep.Params memory p, uint256 reserveDays, bytes memory words) internal {
        try launcher.launch(p, PK) returns (BlazePhoenixStaking s) { _noFunding(p, s, PK, reserveDays, words); }
        catch (bytes memory why) { _quiet(); assertTrue(false, string.concat("Deploy refused: ", _words(why))); }
    }
    function _noFunding(StakingStep.Params memory p, BlazePhoenixStaking s, uint256 pk, uint256 reserveDays, bytes memory words) internal {
        vm.expectRevert(words); funder.fund(p, s, pk, reserveDays); _quiet();
    }
    function _noReading(StakingStep.Params memory p, BlazePhoenixStaking s, bytes memory words) internal {
        vm.expectRevert(words); reader.check(p, s);
    }

    function _live(uint256 tranche) internal returns (BlazePhoenixStaking s) {
        _give(first, tranche);
        s = _launches(_p(tranche), 0, "setup: the launch");
    }
    function _stake(BlazePhoenixStaking s, address who, uint256 a, uint256 lockDays) internal {
        _give(who, a);
        vm.startPrank(who); T.approve(address(s), a); s.deposit(a, lockDays); vm.stopPrank();
    }
    /// Somebody earns from the first second, and `dt` later the reserve has nothing left.
    function _dry(uint256 dt) internal returns (BlazePhoenixStaking s) {
        s = _live(1_000e18);
        _stake(s, alice, 2_000_000e18, 90);
        _on(1 days);
        vm.prank(alice); s.claimRewards();
        assertEq(s.rewardReserve(), 0, "setup: the reserve is empty");
        assertEq(s.lastRewardTime(), vm.getBlockTimestamp(), "setup: the clock was read today");
        _on(dt - 1 days);
        assertEq(_age(s), dt, "setup: the age of the programme");
    }
    function _can(address who, BlazePhoenixStaking s, bytes memory data, string memory what) internal {
        vm.prank(who); (bool ok, ) = address(s).call(data); assertTrue(ok, what);
    }

    // ── the launch ─────────────────────────────────────────────────────────────────────────────

    function test_AnOrdinaryWalletLaunchesTheStakingWithAllTheTokenLetsItHold() public {
        _give(first, cap);
        vm.prank(rich); (bool more, ) = address(T).call(abi.encodeCall(IToken.transfer, (first, 1)));
        assertFalse(more, "setup: the token refuses the wallet one wei more");
        BlazePhoenixStaking s = _launches(_p(cap), 90, "an ordinary wallet launches with 25M");
        assertEq(s.totalEmissionFunded(), cap, "funded");
        assertEq(s.rewardReserve(), cap, "reserve");
        assertEq(Pot.held(s), cap, "the token says the custody holds it");
        assertEq(T.balanceOf(first), 0, "the wallet paid it all");
        assertEq(T.allowance(first, address(s)), 0, "and left no allowance behind");
        assertEq(s.bzpx(), address(T), "token");
        assertEq(s.treasury(), treasury, "treasury");
        assertEq(s.emissionEnd() - s.emissionStart(), EIGHT_YEARS, "the programme");
    }

    function test_WhenTheLaunchEndsTheGuardianCanHaltAndTheSecondWalletCanRunTheContractAlone() public {
        BlazePhoenixStaking s = _live(cap);
        address stranger = makeAddr("rehearsal stranger");
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, GUARDIAN));
        vm.prank(stranger); s.pause();
        _can(guardian, s, abi.encodeCall(s.pause, ()), "the guardian cannot pause");
        _can(second, s, abi.encodeCall(s.unpause, ()), "the second wallet cannot lift the pause");
        _can(guardian, s, abi.encodeCall(s.declareEmergency, ()), "the guardian cannot declare an emergency");
        _can(second, s, abi.encodeCall(s.cancelEmergency, ()), "the second wallet cannot cancel the emergency");
        _can(second, s, abi.encodeCall(s.grantRole, (GUARDIAN, stranger)), "the second wallet cannot name a guardian");
        _can(second, s, abi.encodeCall(s.revokeRole, (ADMIN, first)), "the second wallet cannot remove the first");
        _can(stranger, s, abi.encodeCall(s.declareEmergency, ()), "the new guardian cannot declare an emergency");
    }

    /// Only launcher() is asked to hold no code, and `run` asks it: the guardian, the second wallet and a staker may be contracts.
    function test_TheGuardianTheSecondWalletAndAStakerMayHoldCode() public {
        bytes memory code = abi.encodePacked(hex"ef0100", address(T));
        vm.etch(guardian, code); vm.etch(second, code); vm.etch(alice, code);
        BlazePhoenixStaking s = _live(cap);
        _stake(s, alice, 2_000_000e18, 90);
        _on(1 days);
        uint256 had = T.balanceOf(alice);
        vm.prank(alice); s.claimRewards();
        assertGt(T.balanceOf(alice), had, "a staker with code is paid");
        _can(guardian, s, abi.encodeCall(s.pause, ()), "a guardian with code cannot pause");
        _can(second, s, abi.encodeCall(s.unpause, ()), "a second wallet with code cannot lift the pause");
        _reads(_p(cap), s, "the reading with code in the three");
    }

    /// A run can be cut between two transactions: whatever is missing then, it is not a guardian over money.
    function test_TheRolesAreNamedBeforeTheMoneyMoves() public {
        _give(first, cap);
        vm.recordLogs();
        BlazePhoenixStaking s = _launches(_p(cap), 90, "the launch");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 named; uint256 moved;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IAccessControl.RoleGranted.selector && logs[i].topics[2] != bytes32(uint256(uint160(first)))) {
                assertEq(moved, 0, "a role was named after the money moved");
                ++named;
            }
            if (logs[i].topics[0] == BlazePhoenixStaking.EmissionFunded.selector) ++moved;
        }
        assertEq(named, 3, "GUARDIAN, ADMIN and DEFAULT_ADMIN");
        assertEq(moved, 1, "the money moved once");
        assertEq(s.totalEmissionFunded(), cap, "funded");
    }

    /// Whoever knows the wallet that will launch knows where the first cells will be.
    function test_WhatAStrangerSendsToTheFirstCellDoesNotStopTheLaunch() public {
        _give(first, cap);
        address next = vm.computeCreateAddress(first, vm.getNonce(first));
        uint256 clean = vm.snapshotState();
        uint256[3] memory gifts = [uint256(1), cap - 1, cap];
        for (uint256 i; i < 3; ++i) {
            address cell = _cellOf(next, 0);
            _give(cell, gifts[i]);
            assertEq(cell.code.length, 0, "setup: the cell is not open yet");
            BlazePhoenixStaking s = _launches(_p(cap), 90, "a launch after a gift to the first cell");
            assertEq(address(s), next, "setup: the address the stranger foresaw");
            assertEq(s.totalEmissionFunded(), cap, "funded");
            assertEq(s.backing(), cap, "the gift is not counted as emission");
            assertEq(Pot.held(s), cap + gifts[i], "and stays in the cells");
            vm.revertToState(clean);
        }
    }
    function _cellOf(address staking, uint256 i) internal view returns (address) {
        bytes32 h = keccak256(abi.encodePacked(type(BlazePhoenixCell).creationCode, abi.encode(address(T))));
        return vm.computeCreate2Address(bytes32(i), h, staking);
    }

    /// `wrong` in the place of each address from the `from`-th on: the three steps stop and say which one it is.
    function _inThePlaceOfEach(address wrong, uint256 from, string memory says) internal {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        string[4] memory names = ["BZPX_ADDRESS", "TREASURY_ADDRESS", "GUARDIAN_ADDRESS", "ADMIN_ADDRESS"];
        for (uint256 i = from; i < 4; ++i) {
            StakingStep.Params memory p = _p(cap);
            if (i == 0) p.bzpx = wrong;
            if (i == 1) p.treasury = wrong;
            if (i == 2) p.guardian = wrong;
            if (i == 3) p.admin = wrong;
            bytes memory words = bytes(string.concat(names[i], says));
            _noLaunch(p, words);
            _noReading(p, s, words);
            p.funded = 2 * cap;
            _noFunding(p, s, PK, 90, words);
        }
        _reads(_p(cap), s, "control: the reading with the four");
        _funds(_p(2 * cap), s, PK, 90, "control: the tranche with the four");
        _give(first, cap);
        _launches(_p(cap), 90, "control: the launch with the four");
    }
    function test_EveryStepStopsAtAnAddressThatIsZeroAndSaysWhichOne() public { _inThePlaceOfEach(address(0), 0, " is zero"); }
    /// Red at 8b91e33. The token is the address closest at hand to paste in the place of another.
    function test_EveryStepStopsAtAnAddressThatIsTheTokenAndSaysWhichOne() public { _inThePlaceOfEach(address(T), 1, " is the token"); }

    function test_TheSecondWalletCannotBeTheOneThatSignsTheLaunch() public {
        _give(first, cap);
        StakingStep.Params memory p = _p(cap);
        p.admin = first;
        _noLaunch(p, "ADMIN_ADDRESS is launcher(): name a second wallet");
        p.admin = second;
        _launches(p, 90, "control: with another wallet");
    }

    function test_ATokenAddressWithNoCodeOnTheNetworkStopsTheLaunch() public {
        _give(first, cap);
        StakingStep.Params memory p = _p(cap);
        p.bzpx = makeAddr("nothing here");
        _noLaunch(p, abi.encodeWithSelector(BlazePhoenixStaking.Staking__TokenHasNoCode.selector));
    }

    // ── what a tranche is checked against: balance, limit, reserve ─────────────────────────────

    function test_ATrancheAboveTheTokenLimitIsRefused_AndAtTheLimitItLands() public {
        deal(address(T), first, cap + 1);                      // no ordinary wallet gets here: it isolates the limit
        _noFirst(_p(cap + 1), 90, "the tranche is above the token wallet cap");
        BlazePhoenixStaking s = _launches(_p(cap), 90, "a launch at the limit");
        deal(address(T), first, cap + 1);
        _noFunding(_p(2 * cap + 1), s, PK, 90, "the tranche is above the token wallet cap");
        _funds(_p(2 * cap), s, PK, 90, "a tranche at the limit");
    }

    /// The limit is read from the token: 2.5 % is what it says today, not a number of the script.
    function test_TheLimitIsTheOneTheTokenPublishes() public {
        vm.mockCall(address(T), abi.encodeCall(IToken.maxWalletBps, ()), abi.encode(uint16(200)));
        uint256 lower = 20_000_000e18;
        _give(first, lower + 1);
        _noFirst(_p(lower + 1), 90, "the tranche is above the token wallet cap");
        BlazePhoenixStaking s = _launches(_p(lower), 90, "a launch at the lower limit");
        assertEq(uint256(vm.load(address(s), keccak256("blazephoenix.staking.custody"))), lower, "the cells are held to it");
    }

    function test_AWalletOneWeiShortOfTheTrancheIsRefused_AndWithTheWeiItLands() public {
        _give(first, cap - 1);
        _noFirst(_p(cap), 90, "the signing wallet holds less than the tranche");
        _give(first, 1);
        BlazePhoenixStaking s = _launches(_p(cap), 90, "a launch with the wei");
        _give(first, cap - 1);
        _noFunding(_p(2 * cap), s, PK, 90, "the signing wallet holds less than the tranche");
        _give(first, 1);
        _funds(_p(2 * cap), s, PK, 90, "a tranche with the wei");
    }

    /// Anybody can send the wallet one wei, and then the token refuses it a full tranche: one wei less goes in.
    function test_WithAStrangersWeiInTheWalletATrancheIsOneWeiLessToSend_AndTheLaunchStands() public {
        _give(bob, 1);
        vm.prank(bob); T.transfer(first, 1);
        vm.prank(rich); (bool full, ) = address(T).call(abi.encodeCall(IToken.transfer, (first, cap)));
        assertFalse(full, "setup: the token refuses the wallet a full tranche");
        _noFirst(_p(cap), 90, "the signing wallet holds less than the tranche");
        _give(first, cap - 1);
        BlazePhoenixStaking s = _launches(_p(cap), 90, "a launch with a stranger's wei in the tranche");
        assertEq(s.totalEmissionFunded(), cap, "the whole tranche is paid");
        assertEq(T.balanceOf(first), 0, "and nothing stays in the wallet");
    }

    function test_AFirstTrancheOneWeiUnderNinetyDaysOfEmissionIsRefused_AndAtNinetyDaysItLands() public {
        uint256 least = _schedule(90 days);
        assertEq((least + 1e18 - 1) / 1e18, 5_732_877, "setup: the 90 days of docs, in whole BZPX rounded up");
        _give(first, least);
        _noFirst(_p(least - 1), 90, "the reserve would run dry before RESERVE_DAYS: fund more");
        uint256 clean = vm.snapshotState();
        _launches(_p(least), 90, "ninety days to the wei");
        vm.revertToState(clean);
        _launches(_p(least - 1), 89, "one wei less, for whoever asks for 89 days");
    }

    function test_TheProgrammeTakes135MInTranchesOf25M_AndNotOneWeiMore() public {
        BlazePhoenixStaking s = _live(cap);
        for (uint256 total = 2 * cap; total <= 5 * cap; total += cap) {
            _give(first, cap);
            _funds(_p(total), s, PK, 90, "a tranche of 25M");
            assertEq(T.balanceOf(first), 0, "the wallet is empty for the next one");
        }
        _give(first, 10_000_000e18 + 1);
        _noFunding(_p(PROGRAMME + 1), s, PK, 90, "FUNDED_TOTAL_BZPX is above the 135M of the programme");
        _funds(_p(PROGRAMME), s, PK, 90, "the last 10M");
        assertEq(s.totalEmissionFunded(), PROGRAMME, "funded");
        assertEq(Pot.held(s), PROGRAMME, "the token says the custody holds it");
        assertEq(T.balanceOf(first), 1, "the wei over the programme stays in the wallet");
        assertEq(reader.runsDryAt(s), s.emissionEnd(), "the reserve covers the programme to its end");
    }

    /// The step is told the total, not the amount: repeated after a doubt, it pays nothing.
    function test_ATrancheRunTwiceIsPaidOnce() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        _funds(_p(2 * cap), s, PK, 90, "the second tranche");
        _give(first, cap);
        _noFunding(_p(2 * cap), s, PK, 90, "FUNDED_TOTAL_BZPX is already funded: nothing to pay");
        assertEq(T.balanceOf(first), cap, "the money for the third is still in the wallet");
        _funds(_p(2 * cap + 1), s, PK, 90, "control: one wei above what is funded");
        assertEq(T.balanceOf(first), cap - 1, "control: and it costs that wei");
    }

    // ── a tranche on a contract with a life ────────────────────────────────────────────────────

    /// The money comes late: stakers, a loan, claims, a reserve that ran out and days nobody was paid.
    function test_TheSecondTrancheLandsAfterTheReserveRanOut_AndTheEmptyDaysAreNotPaid() public {
        BlazePhoenixStaking s = _live(cap);
        _stake(s, alice, 15_000_000e18, 90);
        _stake(s, bob, 3_000_000e18, 90);
        vm.startPrank(bob); s.borrow(s.maxBorrowOf(bob)); vm.stopPrank();
        _on(200 days); vm.prank(alice); s.claimRewards();
        _on(250 days); vm.prank(alice); s.claimRewards();
        uint256 left = s.rewardReserve();                      // what the lapsed locks gave back that day
        assertLt(left, _schedule(_age(s) + 1 days) - _schedule(_age(s)), "setup: under a day of emission is left");
        _on(40 days);                                          // and the clock was last read 40 days ago
        uint256 least = _schedule(_age(s) + 90 days) - _schedule(_age(s));
        assertLt(least, _schedule(_age(s) + 90 days) - _schedule(_age(s) - 40 days), "setup: the empty days would have cost more");
        _give(first, least);
        _noFunding(_p(cap + least - 1), s, PK, 90, "the reserve would run dry before RESERVE_DAYS: fund more");
        _funds(_p(cap + least), s, PK, 90, "ninety days from today, to the wei");
        assertEq(s.rewardReserve(), least, "the whole tranche is still ahead");
        _reads(_p(cap + least), s, "the reading of a contract with stakers and a loan");
    }

    /// Any day of the eight years, across the turns where the emission halves and up to the end.
    function testFuzz_OnAnEmptyReserveTheLeastTrancheIsTheScheduleOfTheDaysAhead(uint256 dt, uint256 reserveDays) public {
        dt = bound(dt, 1 days, EIGHT_YEARS - 1);
        reserveDays = bound(reserveDays, 1, 365);
        BlazePhoenixStaking s = _dry(dt);
        uint256 least = _schedule(dt + reserveDays * 1 days) - _schedule(dt);
        uint256 funded = s.totalEmissionFunded();
        _give(first, least);
        if (least > 1) _noFunding(_p(funded + least - 1), s, PK, reserveDays, "the reserve would run dry before RESERVE_DAYS: fund more");
        _funds(_p(funded + least), s, PK, reserveDays, "the days ahead, to the wei");
    }

    function test_InTheLastDaysATrancheOnlyHasToReachTheEnd() public {
        BlazePhoenixStaking s = _dry(EIGHT_YEARS - 30 days);
        uint256 least = PROGRAMME - _schedule(EIGHT_YEARS - 30 days);
        uint256 funded = s.totalEmissionFunded();
        _give(first, least);
        _noFunding(_p(funded + least - 1), s, PK, 90, "the reserve would run dry before RESERVE_DAYS: fund more");
        _funds(_p(funded + least), s, PK, 90, "what is left of the programme");
        assertEq(reader.runsDryAt(s), s.emissionEnd(), "it reaches the end");
    }

    function test_IfTheFirstKeyIsLostTheSecondWalletFundsTheNextTranche_AndAStrangerCannot() public {
        BlazePhoenixStaking s = _live(cap);
        uint256 pk3 = uint256(keccak256("staking launch rehearsal: a stranger"));
        _give(vm.addr(pk3), cap);
        _give(second, cap);
        _give(first, cap);
        bytes memory may = "launcher() still holds ADMIN_ROLE, and a payment it signed may still enter: sign with it. Only if its key is lost, take the role away with ADMIN_ADDRESS (IF THE FIRST KEY IS LOST, at the top of this file), wait a minute, and fund if ReadBack passes with the total from before this tranche";
        _noFunding(_p(2 * cap), s, pk3, 90, may);
        _noFunding(_p(2 * cap), s, PK2, 90, may);
        vm.prank(second); s.revokeRole(ADMIN, first);
        _noFunding(_p(2 * cap), s, pk3, 90, abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, vm.addr(pk3), ADMIN));
        _noFunding(_p(2 * cap), s, PK, 90, abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, first, ADMIN));
        _funds(_p(2 * cap), s, PK2, 90, "a tranche signed by the second wallet, once the first one cannot pay");
        assertEq(T.balanceOf(second), 0, "paid by it");
    }

    function test_AContractThatHoldsLessThanItOwesIsNotFunded_AndAtTheDustItIs() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        Pot.lose(s, DUST);
        uint256 clean = vm.snapshotState();
        _funds(_p(2 * cap), s, PK, 90, "a contract short of the dust and no more");
        vm.revertToState(clean);
        Pot.lose(s, 1);
        _noFunding(_p(2 * cap), s, PK, 90, "the staking holds less than it owes: a tranche does not cure it");
        _noReading(_p(cap), s, "the staking holds less than it owes: a tranche does not cure it");
    }

    function test_AContractInAnEmergencyIsNotFunded_AndOnceCancelledItIs() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        vm.prank(guardian); s.declareEmergency();
        _noFunding(_p(2 * cap), s, PK, 90, "the staking is in an emergency: its reserve pays nobody");
        _reads(_p(cap), s, "a halted contract can still be read");
        vm.prank(second); s.cancelEmergency();
        _funds(_p(2 * cap), s, PK, 90, "once the emergency is cancelled");
    }

    /// A token may answer false instead of reverting: the step stops there, and says where.
    function test_AnApprovalTheTokenRefusesStopsTheTranche() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        vm.mockCall(address(T), abi.encodeCall(IToken.approve, (address(s), cap)), abi.encode(false));
        _noFunding(_p(2 * cap), s, PK, 90, "approve failed");
        vm.clearMockedCalls();
        _funds(_p(2 * cap), s, PK, 90, "control: with the approval");
    }

    /// The contract's own guard forgives a dust; the step asks that the custody grew by all of it.
    function test_ATrancheThatTheCustodyDoesNotShowIsRefused() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        vm.mockCall(address(s), abi.encodeCall(s.backing, ()), abi.encode(cap));
        _noFunding(_p(2 * cap), s, PK, 90, "the custody did not grow by the tranche");
        vm.clearMockedCalls();
        _funds(_p(2 * cap), s, PK, 90, "control: with the real reading");
    }

    // ── the read-back ──────────────────────────────────────────────────────────────────────────

    function _byHand(uint256 cellCap, bool g, bool a, bool d) internal returns (BlazePhoenixStaking s) {
        vm.startPrank(first);
        s = new BlazePhoenixStaking(address(T), treasury, cellCap);
        if (g) s.grantRole(GUARDIAN, guardian);
        if (a) s.grantRole(ADMIN, second);
        if (d) s.grantRole(bytes32(0), second);
        vm.stopPrank();
    }

    function test_TheReadBackRefusesAContractThatIsNotTheOneTheParametersDescribe() public {
        BlazePhoenixStaking s = _live(cap);
        StakingStep.Params memory p = _p(cap);
        _reads(p, s, "control: the contract the launch left");
        _noReading(p, BlazePhoenixStaking(makeAddr("nothing here")), "STAKING_ADDRESS has no code on this network");
        p.bzpx = address(launcher); _noReading(p, s, "bzpx() is not BZPX_ADDRESS"); p.bzpx = address(T);
        p.treasury = guardian; _noReading(p, s, "treasury() is not TREASURY_ADDRESS"); p.treasury = treasury;
        p.guardian = treasury; _noReading(p, s, "GUARDIAN_ADDRESS does not hold GUARDIAN_ROLE"); p.guardian = guardian;
        p.admin = guardian; _noReading(p, s, "ADMIN_ADDRESS does not hold ADMIN_ROLE"); p.admin = second;
        p.funded = cap + 1; _noReading(p, s, "totalEmissionFunded() is not FUNDED_TOTAL_BZPX");
        p.funded = cap - 1; _noReading(p, s, "totalEmissionFunded() is not FUNDED_TOTAL_BZPX");
    }

    /// The tranche step asks the same questions before it pays, one role at a time. What a cut Deploy leaves lacks at
    /// least one of the three; with none missing, the first tranche goes in.
    function test_ATrancheIsNotPaidToAContractThatIsNotTheOneTheParametersDescribe() public {
        _give(first, cap);
        _noFunding(_p(cap), BlazePhoenixStaking(makeAddr("nothing here")), PK, 90, "STAKING_ADDRESS has no code on this network");
        string[3] memory lacks = ["GUARDIAN_ADDRESS does not hold GUARDIAN_ROLE", "ADMIN_ADDRESS does not hold ADMIN_ROLE", "ADMIN_ADDRESS does not hold DEFAULT_ADMIN_ROLE"];
        for (uint256 i; i < 3; ++i) {
            BlazePhoenixStaking cut = _byHand(cap, i != 0, i != 1, i != 2);
            _noFunding(_p(cap), cut, PK, 90, bytes(lacks[i]));
            assertEq(cut.totalEmissionFunded() + T.allowance(first, address(cut)), 0, "nothing is paid and nothing approved");
        }
        _noFunding(_p(cap), _byHand(cap, false, false, false), PK, 90, bytes(lacks[0]));
        BlazePhoenixStaking whole = _byHand(cap, true, true, true);
        _funds(_p(cap), whole, PK, 90, "control: the same contract with no role missing");
        assertEq(whole.totalEmissionFunded(), cap, "control: and it is paid");
        assertEq(T.allowance(first, address(whole)), 0, "control: to the last wei of the approval");
    }

    /// Red at 01cb544: the tranche was paid.
    function test_AStrangersContractThatAnswersLikeTheRealOneIsNeitherPaidNorReadBack() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        vm.prank(alice);
        BlazePhoenixStaking fake = BlazePhoenixStaking(address(new LookAlike(s, address(T), cap)));
        assertEq(fake.totalEmissionFunded(), cap, "setup: it answers like the real one");
        _noFunding(_p(2 * cap), fake, PK, 90, "launcher() did not create this staking contract");
        _noReading(_p(cap), fake, "launcher() did not create this staking contract");
        assertEq(T.balanceOf(first), cap, "the tranche is still in the wallet");
        _funds(_p(2 * cap), s, PK, 90, "control: the contract the launch created");
        _reads(_p(2 * cap), s, "control: and its reading");
    }

    /// The wallet launcher() names is not the one that signs: the launch reads its own contract back, and the
    /// contract is not among those of the wallet it was told.
    function test_ALaunchSignedByAWalletThatIsNotTheDeployerIsRefused_AndByTheDeployerItLands() public {
        _give(first, cap);
        StakingStep.Params memory p = _p(cap);
        p.deployer = alice;
        _noLaunch(p, "launcher() did not create this staking contract");
        assertEq(T.balanceOf(first), cap, "the tranche is still in the wallet");
        _launches(_p(cap), 90, "control: the wallet that signs is the one it was told");
    }

    /// The paid contract is found where the count of the wallet begins and where it ends, and the contracts that
    /// hold no tranche, staking or not, stop nobody.
    function test_AWalletThatPaidOneContractIsStoppedWhereverThatContractStands() public {
        AsksForOne asks = new AsksForOne();
        assertEq(vm.getNonce(first), 0, "setup: a new wallet");
        BlazePhoenixStaking a = _byHand(cap, true, true, true);
        vm.prank(first); new RefusesWithAWord();
        uint64 n = vm.getNonce(first);
        BlazePhoenixStaking b = _byHand(cap, true, true, true);
        try asks.alone(_p(cap), address(0)) {} catch { assertTrue(false, "contracts with no money stopped the wallet"); }

        string memory words = "launcher() already paid another staking contract: ";
        _give(first, 2_000e18);
        vm.startPrank(first);
        T.approve(address(b), 1_000e18); b.fundEmission(1_000e18);
        vm.stopPrank();
        // paying it took more transactions: the count goes back, to ask at the very end of the loop
        vm.setNonceUnsafe(first, n + 1);
        assertEq(address(b), vm.computeCreateAddress(first, vm.getNonce(first) - 1), "setup: the last one it created");
        vm.expectRevert(bytes(string.concat(words, vm.toString(address(b)), TWO_PAID)));
        asks.alone(_p(cap), address(a));
        try asks.alone(_p(cap), address(b)) {} catch { assertTrue(false, "the paid contract stopped its own next tranche"); }

        vm.startPrank(first);
        T.approve(address(a), 1_000e18); a.fundEmission(1_000e18);
        vm.stopPrank();
        assertEq(address(a), vm.computeCreateAddress(first, 0), "setup: the first one it created");
        vm.expectRevert(bytes(string.concat(words, vm.toString(address(a)), TWO_PAID)));
        asks.alone(_p(cap), address(b));
    }

    /// `run` asks who signs, what launched() names and what the wallet already paid. The functions under it do not, so
    /// no call reaches them: `forge script --sig` answers to `run` and to the readings alone.
    function test_TheInnerFunctionsOfTheStepsAnswerNobody() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, 2 * cap / 3);
        StakingStep.Params memory next = _p(cap + cap / 3);
        string memory P = "((address,address,address,address,address,uint256),";
        _shut(address(funder), address(new FundTranche()), "fund", string.concat(P, "address,uint256,uint256)"), abi.encode(next, s, PK, 90));
        _shut(address(reader), address(new ReadBack()), "check", string.concat(P, "address)"), abi.encode(_p(cap), s));
        _shut(address(launcher), address(new Deploy()), "launch", string.concat(P, "uint256)"), abi.encode(_p(0), PK));
    }
    function _shut(address open, address step, string memory name, string memory args, bytes memory data) internal {
        uint256 here = vm.snapshotState();
        (bool ok, ) = open.call(bytes.concat(bytes4(keccak256(bytes(string.concat(name, args)))), data)); _quiet();
        assertTrue(ok, string.concat("setup: the same call where it is open, ", name));
        vm.revertToState(here);
        for (uint256 i; i < 2; ++i) {
            (ok, ) = step.call(bytes.concat(bytes4(keccak256(bytes(string.concat(i == 0 ? "" : "_", name, args)))), data)); _quiet();
            assertFalse(ok, string.concat("the step answers a call past its questions: ", name));
        }
    }

    /// Contracts of the wallet that burn the gas of the question cost a ceiling each, not the gas of the run.
    function test_ContractsThatBurnTheirGasDoNotTakeTheRunWithThem() public {
        AsksForOne asks = new AsksForOne();
        for (uint256 i; i < 3; ++i) { vm.prank(first); new BurnsItsGas(); }
        uint256 gas = gasleft();
        try asks.alone{gas: 50_000_000}(_p(cap), address(0)) {} catch { assertTrue(false, "three contracts that burn their gas stopped the wallet"); }
        gas -= gasleft();
        assertLt(gas, 1_000_000, "and they took the gas of the run");
    }

    /// Between the local copy and the network anybody can send one wei to the next cell, and the tranche then opens
    /// two cells and not one. It goes out with the script's own gas, not with the estimate, and that covers both.
    function test_ATrancheGoesOutWithGasForTheWeiOfAStrangerInTheNextCell() public {
        BlazePhoenixStaking s = _live(cap);
        _give(first, cap);
        _give(alice, 1);
        uint256 clean = vm.snapshotState();
        vm.expectCall(address(s), 0, 6_000_000, abi.encodeCall(s.fundEmission, (cap)));
        _funds(_p(2 * cap), s, PK, 90, "the second tranche");
        vm.revertToState(clean);
        address cell = _cellOf(address(s), 1);
        vm.prank(alice); T.transfer(cell, 1);
        vm.prank(first); T.approve(address(s), cap);
        uint256 gas = gasleft();
        vm.prank(first); s.fundEmission(cap);
        gas -= gasleft();
        assertEq(T.balanceOf(cell), cap, "setup: the next cell is full");
        assertEq(T.balanceOf(_cellOf(address(s), 2)), 1, "setup: and a second one took the last wei");
        assertLt(gas, 3_000_000, "half of that gas is enough for the two cells");
    }

    function test_TheReadBackMissesNoRole() public {
        _reads(_p(0), _byHand(cap, true, true, true), "control: the three roles");
        _noReading(_p(0), _byHand(cap, false, true, true), "GUARDIAN_ADDRESS does not hold GUARDIAN_ROLE");
        _noReading(_p(0), _byHand(cap, true, false, true), "ADMIN_ADDRESS does not hold ADMIN_ROLE");
        _noReading(_p(0), _byHand(cap, true, true, false), "ADMIN_ADDRESS does not hold DEFAULT_ADMIN_ROLE");
        // a launch cut right after the contract was created: it is the last transaction of its wallet
        BlazePhoenixStaking bare = _byHand(cap, false, false, false);
        assertEq(address(bare), vm.computeCreateAddress(first, vm.getNonce(first) - 1), "setup: the last transaction of its wallet");
        _noReading(_p(0), bare, "GUARDIAN_ADDRESS does not hold GUARDIAN_ROLE");
    }

    function test_TheReadBackRefusesCellsThatCouldOutgrowTheTokenLimit_AndAcceptsTheLimit() public {
        _reads(_p(0), _byHand(cap, true, true, true), "cells held to the limit");
        _noReading(_p(0), _byHand(cap + 1, true, true, true), "a custody cell may outgrow the token wallet cap");
        _noReading(_p(0), _byHand(type(uint256).max, true, true, true), "a custody cell may outgrow the token wallet cap");
        _noReading(_p(0), _byHand(0, true, true, true), "a custody cell may outgrow the token wallet cap");
    }

    function test_TheReadBackRefusesACellAboveTheTokenLimit_AndAcceptsAFullOne() public {
        BlazePhoenixStaking s = _live(cap);
        address cell = Pot.at(s, 0);
        assertEq(T.balanceOf(cell), cap, "setup: the first cell is full");
        _reads(_p(cap), s, "a full cell");
        deal(address(T), cell, cap + 1);
        _noReading(_p(cap), s, "Deploy: a custody cell above the token wallet cap");
        _give(first, cap);
        _noFunding(_p(2 * cap), s, PK, 90, "Deploy: a custody cell above the token wallet cap");
    }

    function test_TheReadBackRefusesABackingTheCellsDoNotHold() public {
        BlazePhoenixStaking s = _live(cap);
        vm.mockCall(address(s), abi.encodeCall(s.backing, ()), abi.encode(cap));
        _reads(_p(cap), s, "a backing the cells hold");
        vm.mockCall(address(s), abi.encodeCall(s.backing, ()), abi.encode(cap + 1));
        _noReading(_p(cap), s, "the cells hold less than backing()");
    }

    /// The date the read-back prints, against the schedule and against the contract itself.
    function test_TheReserveRunsDryAtTheSecondTheReadBackSays() public {
        BlazePhoenixStaking s = _live(cap);
        _stake(s, alice, 2_000_000e18, 400);                    // a lapsed lock gives yield back to the reserve: none here
        uint256 dry = reader.runsDryAt(s);
        uint256 dt = dry - s.emissionStart();
        assertEq(dt / 1 days, 392, "25M last 392 whole days");
        assertLe(_schedule(dt), cap, "covered at that second");
        assertGt(_schedule(dt + 1), cap, "and not one later");
        vm.warp(dry); vm.roll(vm.getBlockNumber() + 1000);
        assertEq(reader.runsDryAt(s), dry, "waiting does not move the date");
        vm.prank(alice); s.claimRewards();
        assertEq(s.rewardReserve(), cap - _schedule(dt), "what is left is under a second of emission");
        vm.warp(dry + 1); vm.prank(alice); s.claimRewards();
        assertEq(s.rewardReserve(), 0, "and the next second takes it");
    }
}

contract DeployStepsTest is DeploySteps {
    function _token() internal override {
        LiveTokenMock t = new LiveTokenMock();
        rich = makeAddr("rehearsal creator");
        t.mint(rich, 1_000_000_000e18);
        t.setExempt(rich, true);
        T = IToken(address(t));
    }

    /// Of all the transactions of a wallet none is skipped, however many they are, and asking about them stays far
    /// from the gas forge gives one run (2^30).
    function test_AContractPaidAfterAThousandTransactionsIsFound_AndAskingFitsInOneRun() public {
        AsksForOne asks = new AsksForOne();
        vm.setNonce(first, 1_000);
        BlazePhoenixStaking s = _byHand(cap, true, true, true);
        assertEq(address(s), vm.computeCreateAddress(first, 1_000), "setup: after a thousand transactions");
        _give(first, 1_000e18);
        vm.startPrank(first);
        T.approve(address(s), 1_000e18); s.fundEmission(1_000e18);
        vm.stopPrank();
        uint256 gas = gasleft();
        try asks.alone(_p(cap), address(s)) {} catch { assertTrue(false, "the paid contract stopped its own next tranche"); }
        gas -= gasleft();
        assertLt(gas, uint256(2 ** 30) / 100, "a thousand transactions take a hundredth of a run");
        _reads(_p(1_000e18), s, "a contract created after a thousand transactions");
        vm.expectRevert(bytes(string.concat("launcher() already paid another staking contract: ", vm.toString(address(s)), TWO_PAID)));
        asks.alone(_p(cap), address(0));
    }

    /// The hatch pays a whole position in one transfer: a token limit under the stake cap is refused.
    function test_TheReadBackRefusesATokenLimitUnderTheStakeCap_AndAcceptsIt() public {
        LiveTokenMock(address(T)).setMaxWalletBps(150);
        BlazePhoenixStaking s = _byHand(14_900_000e18, true, true, true);
        _reads(_p(0), s, "a limit equal to the stake cap");
        LiveTokenMock(address(T)).setMaxWalletBps(149);
        _noReading(_p(0), s, "Deploy: MAX_STAKE_PER_WALLET above the token wallet cap");
    }
}
