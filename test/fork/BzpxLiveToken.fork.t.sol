// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// The custody against the LIVE BZPX on Base, at a fixed block: maxWalletBps 250, launched, no
// reward tracker. Nobody here is exempted for the test: the only exempt address is the token's
// creator, exempt on chain, which stands for the funder. Balances are dealt to the creator alone,
// with the supply (and so the cap) unchanged; everything else moves through the token's own hook.
//
// Skipped without DRPC_KEY. Gas is read with --isolate (each call its own transaction).

import {LiveCreator} from "./LiveCreator.sol";
import {Test, console2} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCell} from "../../src/BlazePhoenixCell.sol";
import {Pot} from "../Pot.sol";

interface ILiveBzpx {
    function balanceOf(address) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
    function maxWalletBps() external view returns (uint16);
    function launched() external view returns (bool);
    function rewardTracker() external view returns (address);
    function exemptFromMaxWallet(address) external view returns (bool);
}

/// A dual-asset holder tracker reduced to what custody meets: it is debited and pinged inside
/// every transfer and pushes BZPX to the receiver unless that holder renounced.
contract PushingTracker {
    ILiveBzpx internal immutable token;
    mapping(address => bool) public renounced;
    address public target;
    uint256 public pushed;
    bool internal busy;
    constructor(ILiveBzpx t) { token = t; }
    function aim(address t) external { target = t; }
    function renounceShares() external { renounced[msg.sender] = true; }
    function debit(address) external {}
    function ping(address, address to, uint256) external {
        if (busy || to != target || renounced[to]) return;
        busy = true;
        pushed += 1e18;
        token.transfer(to, 1e18);
        busy = false;
    }
}

contract BzpxLiveTokenForkTest is LiveCreator {
    ILiveBzpx internal constant T = ILiveBzpx(0x2a05F61D75B0ef417B25D321Da86a420aE4A6222);
    address   internal creator;
    uint256   internal constant BLOCK = 73429632;
    uint256   internal constant EMISSION = 135_000_000e18;
    uint256   internal constant BOOK = uint256(keccak256("blazephoenix.staking.custody")) - 1;

    uint256 internal cap;       // the token's own wallet cap, read from it
    uint256 internal stakeCap;  // MAX_STAKE_PER_WALLET, read from the staking
    BlazePhoenixStaking internal s;
    address internal treasury = makeAddr("fork-treasury");
    address internal alice    = makeAddr("fork-alice");
    address internal bob      = makeAddr("fork-bob");
    address internal shop     = makeAddr("fork-shop");
    uint256 internal shops;

    function setUp() public {
        string memory key = vm.envOr("DRPC_KEY", string(""));
        if (bytes(key).length == 0) { vm.skip(true); return; }
        vm.createSelectFork(string.concat("https://lb.drpc.live/base/", key), BLOCK);
        creator = _creator(address(T));
        assertTrue(T.launched(), "launched");
        assertEq(T.rewardTracker(), address(0), "no tracker at this block");
        assertTrue(T.exemptFromMaxWallet(creator), "the funder is exempt on chain");
        cap = T.totalSupply() * T.maxWalletBps() / 10_000;
        deal(address(T), creator, 400_000_000e18);
        vm.startPrank(creator);
        s = new BlazePhoenixStaking(address(T), treasury, cap);
        s.grantRole(keccak256("GUARDIAN_ROLE"), creator);
        T.approve(address(s), type(uint256).max);
        vm.stopPrank();
        assertFalse(T.exemptFromMaxWallet(address(s)), "the staking has no exemption");
        stakeCap = s.MAX_STAKE_PER_WALLET();
        assertLe(stakeCap, cap, "a whole stake fits one wallet");
    }

    function _parked(address who) internal view returns (uint256) {
        return uint256(vm.load(address(s), keccak256(abi.encode(who, BOOK + 6))));
    }
    function _fund() internal { vm.prank(creator); s.fundEmission(EMISSION); _gas("fundEmission 135M"); }
    function _stake(address who, uint256 a, uint256 days_) internal {
        vm.prank(creator); T.transfer(who, a);
        vm.prank(who); T.approve(address(s), type(uint256).max);
        vm.prank(who); s.deposit(a, days_);
        _gas("deposit");
        vm.roll(vm.getBlockNumber() + 20);
    }
    /// Leaves `who` holding exactly `a`; what it sells goes to fresh wallets, each under the cap.
    function _setWallet(address who, uint256 a) internal {
        uint256 has = T.balanceOf(who);
        if (has < a) { vm.prank(creator); T.transfer(who, a - has); }
        if (has > a) { vm.prank(who); T.transfer(address(uint160(uint256(keccak256(abi.encode(shop, ++shops))))), has - a); }
    }
    function _gas(string memory what) internal { console2.log(string.concat("GAS ", what), vm.lastCallGas().gasTotalUsed); }

    /// E1 on the live token, and the books: every cell under the cap, their sum is the book's
    /// backing plus the excess and the parked, and the staking address itself holds nothing.
    function _assertCells() internal view {
        for (uint256 i; i < Pot.opened(s); ++i) assertLe(T.balanceOf(Pot.at(s, i)), cap, "a cell above the token cap");
        assertEq(Pot.book(s), s.backing(), "the cells are the backing");
        assertEq(T.balanceOf(address(s)), 0, "the staking address holds nothing");
        assertTrue(s.isSolvent(), "solvent");
    }

    /// The programme is funded whole and fifteen million go in and come out, with the live cap on.
    function test_FORK_fundStakeClaimWithdraw_toTheWei() public {
        _fund();
        assertGe(Pot.live(s), EMISSION / cap, "the emission spans the cells it needs");
        _assertCells();

        // one minimum deposit short of the stake cap: a wei past the cap is refused, the cap lands
        _stake(alice, stakeCap - 1_000e18, 90);
        vm.prank(creator); T.transfer(alice, 1_000e18 + 1);
        vm.prank(alice); vm.expectRevert(BlazePhoenixStaking.Staking__CapExceeded.selector); s.deposit(1_000e18 + 1, 90);
        vm.prank(alice); s.deposit(1_000e18, 90);
        vm.roll(vm.getBlockNumber() + 20);
        _assertCells();
        _setWallet(alice, 0);

        vm.warp(vm.getBlockTimestamp() + 91 days);
        uint256 due = s.pendingRewards(alice);
        assertGt(due, 0, "nothing to claim");
        assertLe(due, cap, "the claim fits an empty wallet");
        vm.prank(alice); s.claimRewards(); _gas("claimRewards");
        assertEq(T.balanceOf(alice), due, "the claim pays its quote");
        _setWallet(alice, 0);
        vm.prank(alice); s.withdraw(stakeCap); _gas("withdraw 15M");
        assertEq(T.balanceOf(alice), stakeCap, "the principal is back whole");
        assertEq(s.totalStaked(), 0, "nothing staked");
        assertEq(_parked(alice), 0, "nothing parked");
        _assertCells();
    }

    /// A receiver at `room` wei under the live cap: delivered + parked == due, the wallet stops at
    /// the cap exactly, and the parked leaves once there is room. room = 0, 1 wei, a part, all.
    function _claimWithRoom(uint256 room) internal {
        _fund();
        _stake(alice, stakeCap, 90);
        vm.warp(vm.getBlockTimestamp() + 91 days);
        uint256 due = s.pendingRewards(alice);
        if (room > due) room = due;
        _setWallet(alice, cap - room);
        vm.prank(alice); s.claimRewards(); _gas("claimRewards into a near-full wallet");
        assertEq(T.balanceOf(alice), cap, "the wallet stops at the cap");
        assertEq(_parked(alice), due - room, "delivered + parked == due");
        _assertCells();
        _setWallet(alice, 0);
        vm.prank(alice); s.claimRewards(); _gas("claimRewards of the parked");
        assertEq(T.balanceOf(alice), due - room, "the parked leaves whole");
        assertEq(_parked(alice), 0, "nothing stays parked");
        _assertCells();
    }
    function test_FORK_claimIntoAFullWallet()   public { _claimWithRoom(0); }
    function test_FORK_claimWithOneWeiOfRoom()  public { _claimWithRoom(1); }
    function test_FORK_claimWithPartOfTheRoom() public { _claimWithRoom(1_000e18); }
    function test_FORK_claimThatLandsOnTheCap() public { _claimWithRoom(type(uint256).max); }

    /// The hatch under the live cap: two full stakes leave, one to an empty wallet, one to a wallet
    /// at the cap, which collects through the same door once it has room.
    function test_FORK_emergencyExit_emptyAndFullWallets() public {
        _stake(alice, stakeCap, 90);
        _stake(bob, stakeCap, 90);
        _assertCells();
        vm.prank(creator); s.declareEmergency();
        vm.prank(alice); s.emergencyWithdraw(); _gas("emergencyWithdraw 15M");
        assertEq(T.balanceOf(alice), stakeCap, "paid whole into the empty wallet");
        _setWallet(bob, cap);
        vm.prank(bob); s.emergencyWithdraw(); _gas("emergencyWithdraw 15M into a full wallet");
        assertEq(T.balanceOf(bob), cap, "a full wallet takes nothing");
        assertEq(_parked(bob), stakeCap, "the whole exit is parked for it");
        assertEq(s.backing(), 0, "the parked is not backing");
        _setWallet(bob, 0);
        vm.prank(bob); s.emergencyWithdraw();
        assertEq(T.balanceOf(bob), stakeCap, "and leaves whole");
        assertEq(Pot.held(s), 0, "the cells are empty");
    }

    /// The residue of an empty programme, 135M for a treasury the token caps: what fits is paid,
    /// the rest is parked in its name and leaves by claims, a wallet at a time.
    function test_FORK_sweepOfTheWholeProgramme() public {
        _fund();
        vm.warp(s.emissionEnd());
        vm.prank(creator); s.sweepUndistributedEmission(); _gas("sweep 135M");
        assertEq(T.balanceOf(treasury), cap, "one wallet of it is delivered");
        uint256 got = cap;
        for (uint256 n; _parked(treasury) != 0; ++n) {
            assertLt(n, EMISSION / cap + 1, "more claims than wallets");
            _setWallet(treasury, 0);
            vm.prank(treasury); s.claimRewards();
            got += T.balanceOf(treasury);
        }
        assertEq(got, EMISSION, "the whole programme reached the treasury");
        assertEq(Pot.held(s), 0, "the cells are empty");
    }

    // ── a reward tracker switched on later, written into the live token's own slot ─────────────
    /// Found by asking the token's own getter, not by its layout: the address may share its word
    /// with other fields, so every byte offset whose 20 bytes are empty is tried and put back.
    function _setTracker(address t) internal {
        for (uint256 slot; slot < 64; ++slot) {
            uint256 was = uint256(vm.load(address(T), bytes32(slot)));
            for (uint256 at; at <= 96; at += 8) {
                if ((was >> at) & type(uint160).max != 0) continue;
                vm.store(address(T), bytes32(slot), bytes32(was | (uint256(uint160(t)) << at)));
                if (T.rewardTracker() == t) { console2.log("tracker slot, bit", slot, at); return; }
            }
            vm.store(address(T), bytes32(slot), bytes32(was));
        }
        revert("the tracker slot was not found");
    }

    /// Set before the first cell opens: every cell is born renounced and is pushed nothing.
    function test_FORK_trackerLiveBeforeTheCells_pushesNothing() public {
        PushingTracker tr = new PushingTracker(T);
        vm.prank(creator); T.transfer(address(tr), 1_000e18);
        _setTracker(address(tr));
        tr.aim(Pot.at(s, 0));
        _fund();
        assertTrue(tr.renounced(Pot.at(s, 0)), "the cell is born renounced");
        assertEq(tr.pushed(), 0, "nothing pushed into a cell");
        assertEq(s.backing(), EMISSION, "the book is what was funded");
        _assertCells();
    }

    /// Set over cells already open: the tracker's push lands in the cell inside the door. Every door
    /// settles, exits included, each staker has its own to the wei, and the pushes are excess.
    /// Anyone may renounce for the cell, and from there it is pushed nothing.
    function test_FORK_aTrackerSetOverOpenCellsRefusesNoDoorAndItsPushesAreExcess() public {
        _stake(alice, stakeCap, 90);
        PushingTracker tr = new PushingTracker(T);
        vm.prank(creator); T.transfer(address(tr), 1_000e18);
        _setTracker(address(tr));
        address cell = Pot.at(s, 0);
        tr.aim(cell);
        uint256 b = 1_000_000e18;
        vm.prank(creator); T.transfer(bob, b);
        vm.prank(bob); T.approve(address(s), type(uint256).max);
        vm.prank(bob); s.deposit(b / 2, 90);
        uint256 pushed = tr.pushed();
        assertGt(pushed, 0, "setup: the tracker paid the cell");
        assertEq(uint256(vm.load(address(s), bytes32(BOOK + 4))), pushed, "excess is what it paid, to the wei");
        assertEq(s.backing(), s.owed(), "the book holds what was staked");
        assertEq(s.totalStaked(), stakeCap + b / 2, "nobody is credited with the push");

        BlazePhoenixCell(cell).renounceHolderRewards();              // this test, a stranger to the staking
        assertTrue(tr.renounced(cell), "renounced");
        vm.prank(bob); s.deposit(b / 2, 90);
        _assertCells();
        assertEq(s.backing(), s.owed(), "the book holds what was staked");
        vm.warp(vm.getBlockTimestamp() + 91 days); vm.roll(vm.getBlockNumber() + 20);
        _setWallet(alice, 0);
        vm.prank(alice); s.withdraw(stakeCap);
        vm.prank(bob); s.withdraw(b);
        assertEq(T.balanceOf(alice), stakeCap, "alice is out whole");
        assertEq(T.balanceOf(bob), b, "bob is out whole");
        assertEq(tr.pushed(), pushed, "nothing after the renounce");
        assertEq(T.balanceOf(cell), pushed, "what is left is the push");
    }
}
