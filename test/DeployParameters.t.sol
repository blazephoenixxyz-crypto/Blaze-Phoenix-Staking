// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../src/BlazePhoenixStaking.sol";
import {StakingStep, Deploy, FundTranche, ReadBack} from "../script/Deploy.s.sol";
import {LiveTokenMock} from "./livetoken/LiveTokenMock.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {LookAlike, DeployOpen, FundTrancheOpen} from "./DeploySteps.t.sol";

/// The line the script holds before the launch, launcher(), where a test can write it.
contract Lines {
    address public launcher;
    function write(address wallet) external { launcher = wallet; }
}
Lines constant LINES = Lines(address(uint160(uint256(keccak256("the lines of the launch script")))));

/// The steps as they are before the launch, with `at` zero, and once a commit has written the address in the script.
/// No test here runs the lines the script fills on the day, so those commits break none of them.
contract DeployNaming is Deploy {
    address internal immutable at;
    constructor(address a) { at = a; }
    function launched() public view override returns (address) { return at; }
    function launcher() public view override returns (address) { return LINES.launcher(); }
}
contract FundTrancheNaming is FundTranche {
    address internal immutable at;
    constructor(address a) { at = a; }
    function launched() public view override returns (address) { return at; }
    function launcher() public view override returns (address) { return LINES.launcher(); }
}
contract ReadBackNaming is ReadBack {
    address internal immutable at;
    constructor(address a) { at = a; }
    function launched() public view override returns (address) { return at; }
    function launcher() public view override returns (address) { return LINES.launcher(); }
}

// What the three steps of script/Deploy.s.sol read from the environment, and where it ends up.
// Red at 8b91e33: Deploy run again over a paid contract; an address with a broken checksum; the token
// in the place of STAKING_ADDRESS, which stopped without a name.
// Red at 21b90a64: the second wallet signing with both addresses out of the wrong list.
// Red at c9b4133: a second launch, and a tranche to the empty contract of a cut run, when the node answers nothing
// about the paid one.
// Red at 1fcb0fd: the first tranche of the empty contract of a cut run, named by mistake in launched(), signed by either
// wallet; and a tranche of the second wallet while one that launcher() signed could still enter.
// Red at the commit after it: a contract confirmed while the wallet had paid two.
// vm.setEnv writes one table for the whole process and tests run in parallel, so everything that
// touches it lives in ONE test function, and no other test of this repo may set these names.
contract DeployParametersTest is Test {
    uint256 internal constant PK  = uint256(keccak256("staking launch rehearsal: a key nobody uses"));
    uint256 internal constant PK2 = uint256(keccak256("staking launch rehearsal: the second wallet"));
    uint256 internal constant PK3 = uint256(keccak256("staking launch rehearsal: a wallet that launched nothing yet"));

    uint256 internal constant RAN = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;    // public: anvil's second key

    string internal constant UNNAMED = "launched() is empty: run ReadBack first";

    LiveTokenMock internal t;
    address internal signer;                                    // who signs the steps now, set by _as
    address internal first    = vm.addr(PK);
    address internal creator  = makeAddr("creator");
    address internal treasury = makeAddr("treasury");
    address internal guardian = makeAddr("guardian");
    address internal second   = vm.addr(PK2);

    function setUp() public {
        vm.etch(address(LINES), type(Lines).runtimeCode);
        t = new LiveTokenMock();
        t.mint(creator, 1_000_000_000e18);
        t.setExempt(creator, true);
    }

    /// The wallet of `pk` signs from here on, and it is the one the script names: from here on.
    function _as(uint256 pk) internal {
        signer = vm.addr(pk);
        vm.setEnv("PRIVATE_KEY", vm.toString(pk));
        LINES.write(signer);
    }
    function _run(address step) internal returns (bool ok, string memory why) {
        bytes memory said;
        (ok, said) = step.call(abi.encodeWithSignature("run()"));
        (bool open, ) = address(vm).call(abi.encodeWithSignature("stopBroadcast()")); open;     // a refused step leaves it open
        why = string(said);
    }
    /// Without `name` the step stops and names it; with it back, the environment is as it was.
    function _needs(address step, string memory name) internal {
        string memory was = vm.envString(name);
        uint64 nonce = vm.getNonce(signer);
        vm.setEnv(name, "");
        (bool ok, string memory why) = _run(step);
        assertFalse(ok, string.concat("the step went on without ", name));
        assertTrue(vm.contains(why, name), string.concat("the refusal does not name ", name));
        assertEq(vm.getNonce(signer), nonce, "nothing was signed");
        vm.setEnv(name, was);
    }
    function _goes(address step, string memory what) internal {
        (bool ok, string memory why) = _run(step);
        assertTrue(ok, string.concat(what, ": ", why));
    }
    /// The step stops before it signs anything, in these words.
    function _stops(address step, string memory words, string memory what) internal {
        uint64 nonce = vm.getNonce(signer);
        (bool ok, string memory why) = _run(step);
        assertFalse(ok, what);
        assertTrue(vm.contains(why, words), string.concat("the refusal says something else: ", why));
        assertEq(vm.getNonce(signer), nonce, "nothing was signed");
    }
    /// Everything `read` finds is right, and that is not a confirmation while the script names no contract: it ends in
    /// an error. The same reading passes in the script that names it.
    function _confirms(address read, BlazePhoenixStaking s, string memory what) internal {
        _stops(read, "NOT CONFIRMED: launched() is empty", string.concat("confirmed before the script names the contract: ", what));
        _goes(address(new ReadBackNaming(address(s))), what);
    }
    function _staking(address at) internal { vm.setEnv("STAKING_ADDRESS", vm.toString(at)); }
    /// With `typed` in the place of `name` the step stops in `words`, and they repeat nothing of what was typed.
    function _refuses(address step, string memory name, string memory typed, string memory words) internal {
        string memory was = vm.envString(name);
        vm.setEnv(name, typed);
        _stops(step, string.concat(name, words), string.concat("the step went on with a wrong ", name));
        (, string memory why) = _run(step);
        bytes memory part = new bytes(16);
        for (uint256 i; i < 16; ++i) part[i] = bytes(typed)[i + 16];
        assertFalse(vm.contains(why, string(part)), string.concat("the refusal repeats what was typed in ", name));
        vm.setEnv(name, was);
    }

    /// One character typed wrong, the capitals lost, a key or the token in the place of an address: each step says
    /// which one it is. Deploy is given a wallet that launched nothing and the empty contract of a cut run,
    /// so that no earlier contract stops it first.
    function _wrongAddresses(address deploy, address fund, address read, BlazePhoenixStaking s) internal {
        address[3] memory steps = [deploy, fund, read];
        string[5] memory names = ["BZPX_ADDRESS", "TREASURY_ADDRESS", "GUARDIAN_ADDRESS", "ADMIN_ADDRESS", "STAKING_ADDRESS"];
        for (uint256 i; i < 3; ++i) {
            _as(i == 0 ? PK3 : PK);
            _staking(i == 0 ? address(new BlazePhoenixStaking(address(t), treasury, 25_000_000e18)) : address(s));
            for (uint256 j; j < (i == 0 ? 4 : 5); ++j) {            // Deploy asks for no contract
                bytes memory typo = bytes(vm.envString(names[j]));
                typo[41] = typo[41] == "1" ? bytes1("2") : bytes1("1");
                assertFalse(vm.contains(vm.toString(vm.parseAddress(string(typo))), string(typo)), "setup: its checksum is broken");
                _refuses(steps[i], names[j], string(typo), " fails its checksum");
                _refuses(steps[i], names[j], vm.toLowercase(vm.envString(names[j])), " fails its checksum");
                _refuses(steps[i], names[j], vm.toString(bytes32(PK)), "");
                if (j != 0) _refuses(steps[i], names[j], vm.toString(address(t)), " is the token");
            }
            if (i < 2) _wrongKeys(steps[i]);   // ReadBack takes no key
        }
    }

    /// A key written wrong stops the step, and the words that reach the screen and the log are not the key.
    function _wrongKeys(address step) internal {
        string memory k = vm.toString(bytes32(PK));
        string[4] memory typed = [string.concat(k, "g"), string.concat(k, "ff"), string.concat("'", k, "'"), string.concat("PRIVATE_KEY=", k)];
        for (uint256 i; i < 4; ++i) _refuses(step, "PRIVATE_KEY", typed[i], "");
    }

    /// FundTranche asks for ninety days too: one BZPX under them it pays nothing, and with it the tranche lands.
    function _shortTranche() internal {
        uint256 here = vm.snapshotState();
        (string memory total, string memory at) = (vm.envString("FUNDED_TOTAL_BZPX"), vm.envString("STAKING_ADDRESS"));
        _as(PK3);                                               // it holds a tranche since _deployAgain
        StakingStep.Params memory p = StakingStep.Params({bzpx: address(t), treasury: treasury, guardian: guardian, admin: second, deployer: signer, funded: 1_000_000e18});
        BlazePhoenixStaking small = new DeployOpen().launch(p, PK3);
        new FundTrancheOpen().fund(p, small, PK3, 0);
        _staking(address(small));
        address fund = address(new FundTrancheNaming(address(small)));
        vm.setEnv("FUNDED_TOTAL_BZPX", "5732876");
        (bool ok, string memory why) = _run(fund);
        assertFalse(ok, "a tranche one BZPX short of ninety days of emission went on");
        assertTrue(vm.contains(why, "RESERVE_DAYS"), "and the refusal does not say why");
        assertEq(small.totalEmissionFunded(), 1_000_000e18, "nothing was paid");
        vm.setEnv("FUNDED_TOTAL_BZPX", "5732877");
        _goes(fund, "a tranche up to ninety days of emission");
        assertEq(small.totalEmissionFunded(), 5_732_877e18, "and it is paid");
        vm.revertToState(here);
        vm.setEnv("FUNDED_TOTAL_BZPX", total);
        vm.setEnv("STAKING_ADDRESS", at);
        _as(PK);
    }
    /// The second tranche is in the wallet and Deploy runs in the place of FundTranche: the wallet that paid one opens no other.
    function _deployAgain(address deploy, address fund, address read, BlazePhoenixStaking s) internal {
        vm.prank(creator); t.transfer(first, 25_000_000e18);
        vm.prank(creator); t.transfer(vm.addr(PK3), 25_000_000e18);
        _as(PK);
        _stops(deploy, string.concat("launcher() already paid another staking contract: ", vm.toString(address(s))), "a second contract, by the wallet that paid one");
        assertEq(t.balanceOf(first), 25_000_000e18, "the second tranche is still in the wallet");
        _afterACut(deploy, fund, read);
        _staking(address(s));
        _as(PK);
    }

    function _byHand(bool g, bool a, bool d) internal returns (BlazePhoenixStaking s) {
        vm.startPrank(signer);
        s = new BlazePhoenixStaking(address(t), treasury, 25_000_000e18);
        if (g) s.grantRole(keccak256("GUARDIAN_ROLE"), guardian);
        if (a) s.grantRole(keccak256("ADMIN_ROLE"), second);
        if (d) s.grantRole(bytes32(0), second);
        vm.stopPrank();
    }

    /// What a cut Deploy leaves is empty. Named in the script with one role missing it is not paid, nor approved; with
    /// none missing it could be. Deploy again creates another, and only that one is paid.
    function _afterACut(address deploy, address fund, address read) internal {
        uint256 here = vm.snapshotState();
        _as(PK3);
        string[3] memory lacks = ["GUARDIAN_ADDRESS does not hold GUARDIAN_ROLE", "ADMIN_ADDRESS does not hold ADMIN_ROLE", "ADMIN_ADDRESS does not hold DEFAULT_ADMIN_ROLE"];
        BlazePhoenixStaking cut;
        for (uint256 i; i < 3; ++i) {
            cut = _byHand(i != 0, i != 1, i != 2);
            _staking(address(cut));
            _stops(address(new FundTrancheNaming(address(cut))), lacks[i], "a contract with a role missing was paid");
            vm.setEnv("FUNDED_TOTAL_BZPX", "0");
            _stops(read, lacks[i], "a contract with a role missing was read back");
            vm.setEnv("FUNDED_TOTAL_BZPX", "25000000");
            assertEq(t.allowance(signer, address(cut)), 0, "nor was it approved");
        }
        // the constructor gives launcher() both roles of ADMIN_ADDRESS: with one name for the two it would read as complete
        cut = _byHand(true, false, false);
        _staking(address(cut));
        vm.setEnv("ADMIN_ADDRESS", vm.toString(signer));
        _stops(address(new FundTrancheNaming(address(cut))), "ADMIN_ADDRESS is launcher(): name a second wallet", "a contract with no second wallet was paid");
        vm.setEnv("ADMIN_ADDRESS", vm.toString(second));

        cut = _byHand(true, true, true);                            // the control: one role away from each of the three
        address next = vm.computeCreateAddress(signer, vm.getNonce(signer));
        _goes(deploy, "the launch again, after a cut one");
        assertEq(BlazePhoenixStaking(next).totalEmissionFunded() + t.allowance(signer, next), 0, "Deploy paid or approved");
        _staking(next);
        _stops(fund, UNNAMED, "a first tranche went to a contract the script does not name");
        uint256 clean = vm.snapshotState();
        _staking(address(cut));
        _stops(address(new FundTrancheNaming(next)), "STAKING_ADDRESS is not the contract launched() names", "of two empty contracts the one the script does not name was paid");
        _goes(address(new FundTrancheNaming(address(cut))), "the control: with no role missing it is paid");
        vm.revertToState(clean);
        _staking(next);
        _goes(address(new FundTrancheNaming(next)), "the first tranche, to the contract the script names");
        assertEq(BlazePhoenixStaking(next).totalEmissionFunded(), 25_000_000e18, "and it is paid");
        assertEq(t.allowance(signer, next), 0, "the approval is the tranche, to the wei");

        // the wallet has the next tranche, and the repetition of the first payment enters now: nothing is approved any more
        vm.prank(creator); t.transfer(signer, 25_000_000e18);
        vm.prank(signer); (bool twice, ) = next.call(abi.encodeWithSignature("fundEmission(uint256)", 25_000_000e18));
        assertFalse(twice, "one tranche was paid twice");
        string memory paid = string.concat("launcher() already paid another staking contract: ", vm.toString(next));
        _twoPaid(read, cut, next);
        _stops(deploy, paid, "a third contract, beside the paid one");
        _stops(address(new FundTrancheNaming(address(cut))), paid, "the empty contract took the second tranche, named by mistake");
        vm.setEnv("FUNDED_TOTAL_BZPX", "25000000");
        vm.revertToState(here);
    }

    /// The wallet paid the empty contract too, by hand. Whichever of the two is read, and whichever the script names, the
    /// reading confirms neither and says where the other one is.
    function _twoPaid(address read, BlazePhoenixStaking cut, address next) internal {
        uint256 here = vm.snapshotState();
        vm.startPrank(signer);
        t.approve(address(cut), 25_000_000e18);
        cut.fundEmission(25_000_000e18);
        vm.stopPrank();
        for (uint256 i; i < 2; ++i) {
            (address one, address other) = i == 0 ? (address(cut), next) : (next, address(cut));
            string memory paid = string.concat("launcher() already paid another staking contract: ", vm.toString(other));
            _staking(one);
            _stops(address(new ReadBackNaming(one)), paid, "one of two paid contracts was confirmed, because the script names it");
            _stops(read, paid, "one of two paid contracts was to be written in launched()");
        }
        vm.revertToState(here);
        _staking(address(cut));
    }

    /// STAKING_ADDRESS may come out of a wrong list, and a contract may answer anything. The script names the wallet that
    /// launches and the contract it launched: whoever signs, with a stranger's contract in one of the two, or in both,
    /// nothing is paid and nothing is confirmed.
    function _whoSigns(address fund, BlazePhoenixStaking s) internal {
        address stranger = makeAddr("stranger");
        uint256 cap = t.walletCap();
        vm.prank(stranger);
        address fake = address(new LookAlike(s, address(t), cap));
        vm.prank(creator); t.transfer(second, cap);
        address named = address(new FundTrancheNaming(address(s)));
        address fooled = address(new FundTrancheNaming(fake));
        _staking(fake);
        for (uint256 i; i < 2; ++i) {
            signer = i == 0 ? first : second;
            vm.setEnv("PRIVATE_KEY", vm.toString(i == 0 ? PK : PK2));
            vm.setEnv("FUNDED_TOTAL_BZPX", "50000000");
            _stops(fund, UNNAMED, "a wallet paid a stranger's contract");
            _stops(named, "STAKING_ADDRESS is not the contract launched() names", "a wallet paid a contract the script does not name");
            _stops(fooled, string.concat("launcher() already paid another staking contract: ", vm.toString(address(s))), "a wallet paid a stranger's contract beside the paid one");
            vm.mockCall(address(s), abi.encodeWithSignature("totalEmissionFunded()"), abi.encode(0));   // a node that says nothing of it
            _stops(fooled, "launcher() did not create this staking contract", "a wallet paid a stranger's contract, named by mistake");
            vm.clearMockedCalls();
            vm.setEnv("FUNDED_TOTAL_BZPX", "25000000");
            _stops(address(new ReadBackNaming(fake)), "launcher() did not create this staking contract", "a stranger's contract, named by mistake, was confirmed");
        }
        vm.setEnv("FUNDED_TOTAL_BZPX", "50000000");
        _staking(address(s));
        _stops(fund, UNNAMED, "the second wallet signed with no name in the script");
        signer = vm.addr(PK3);
        vm.setEnv("PRIVATE_KEY", vm.toString(PK3));
        _stops(named, "the signing wallet is neither launcher() nor ADMIN_ADDRESS", "a third wallet signed a tranche");
        signer = second;
        vm.setEnv("PRIVATE_KEY", vm.toString(PK2));
        assertEq(t.balanceOf(first), cap, "the second tranche is still in the first wallet");
        assertEq(t.balanceOf(second), cap, "and in the second");
        uint256 here = vm.snapshotState();
        // launcher() may have a tranche on its way that the second wallet does not see: one of the two pays, never both
        _stops(named, "launcher() still holds ADMIN_ROLE", "the second wallet paid while launcher() still could");
        vm.prank(second); s.revokeRole(keccak256("ADMIN_ROLE"), first);
        vm.startPrank(first);
        t.approve(address(s), cap);
        vm.expectRevert(abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, first, keccak256("ADMIN_ROLE")));
        s.fundEmission(cap);                                       // what launcher() had on its way enters now, and pays nothing
        vm.stopPrank();
        _goes(named, "the second wallet, for the contract the script names");
        assertEq(s.totalEmissionFunded(), 2 * cap, "and it is paid");
        vm.revertToState(here);
        vm.prank(second); t.transfer(creator, cap);

        vm.setEnv("FUNDED_TOTAL_BZPX", "25000000");
        _as(PK);
        vm.setEnv("PRIVATE_KEY", vm.toString(PK3));
        vm.setEnv("ADMIN_ADDRESS", vm.toString(vm.addr(PK3)));
        _stops(address(new FundTrancheNaming(address(s))), "ADMIN_ADDRESS does not hold ADMIN_ROLE", "a second wallet the contract does not know");
        vm.setEnv("ADMIN_ADDRESS", vm.toString(second));
        _as(PK);
        _onceNamed(s, stranger, fake);
    }

    /// Once the script names the contract, ReadBack reads no other and Deploy launches nothing, from any wallet.
    function _onceNamed(BlazePhoenixStaking s, address stranger, address fake) internal {
        address read = address(new ReadBackNaming(address(s)));
        _goes(read, "the reading of the contract the script names");
        LINES.write(stranger);
        _staking(fake);
        _stops(read, "STAKING_ADDRESS is not the contract launched() names", "a stranger's contract was read back as the programme");
        _as(PK3);                                               // it holds a tranche since _deployAgain, and launched nothing
        vm.setEnv("STAKING_ADDRESS", "");
        _stops(address(new DeployNaming(address(s))), "launched() names a contract: run FundTranche, not Deploy", "another wallet opened a second programme");
        // the wallet that signs is another one: said of the wallet, before anything is asked of a contract
        address deploy = address(new DeployNaming(address(0)));
        LINES.write(guardian);
        _stops(deploy, "the signing wallet is not launcher()", "a launch signed by a wallet that is not launcher()");
        _as(PK3);
        uint256 here = vm.snapshotState();
        _goes(deploy, "control: the same launch, with nothing named and the wallet that signs");
        vm.revertToState(here);
        _staking(address(s));
        _as(PK);
    }

    /// The four tranches left, each one paid and read back as it will be. After the first of them the first key is lost:
    /// the second wallet takes its role away and signs the rest, and launcher() stays the wallet that launched.
    function _theRest(BlazePhoenixStaking s) internal {
        (address fund, address read) = (address(new FundTrancheNaming(address(s))), address(new ReadBackNaming(address(s))));
        string[4] memory totals = ["75000000", "100000000", "125000000", "135000000"];
        for (uint256 i; i < 4; ++i) {
            bool lost = i >= 1;
            if (i == 1) { vm.prank(second); s.revokeRole(keccak256("ADMIN_ROLE"), first); }
            uint256 missing = vm.parseUint(totals[i]) * 1e18 - s.totalEmissionFunded();
            vm.prank(creator); t.transfer(lost ? second : first, missing);
            vm.setEnv("PRIVATE_KEY", vm.toString(lost ? PK2 : PK));
            vm.setEnv("FUNDED_TOTAL_BZPX", totals[i]);
            _goes(fund, string.concat("the tranche up to ", totals[i]));
            assertEq(s.totalEmissionFunded(), vm.parseUint(totals[i]) * 1e18, "the tranche is in the contract");
            assertEq(t.balanceOf(lost ? second : first), 0, "and the wallet that signs paid it");
            _goes(read, string.concat("the reading at ", totals[i]));
        }
        _as(PK);
    }

    /// The script names no wallet until a commit writes it there. Each step stops at that, before it reads any parameter,
    /// so this asks nothing of the environment.
    function test_WithNoWalletInLauncherEveryStepStopsBeforeItReadsAParameter() public {
        LINES.write(address(0));
        address[3] memory steps = [address(new DeployNaming(address(0))), address(new FundTrancheNaming(address(0))), address(new ReadBackNaming(address(0)))];
        for (uint256 i; i < 3; ++i) {
            vm.expectRevert("launcher() is empty: write there the wallet that launches, commit the line, and run this again");
            Deploy(steps[i]).run();
        }
    }

    /// launcher() has code (EIP-7702): it signs neither a launch nor a tranche. Nobody else is asked. With its key lost and
    /// the code put there later, the second wallet still pays, with code of its own, and the reading goes on and says it.
    function _withCode(BlazePhoenixStaking s) internal {
        uint256 here = vm.snapshotState();
        (address deploy, address fund, address read) =
            (address(new DeployNaming(address(0))), address(new FundTrancheNaming(address(s))), address(new ReadBackNaming(address(s))));
        bytes memory code = abi.encodePacked(hex"ef0100", address(t));
        string memory words = "launcher() holds code (EIP-7702): it can pay in a transaction that is not its own";
        _as(PK3);                                               // launched nothing yet
        vm.etch(signer, code);
        assertEq(signer.code.length, 23, "setup: it delegated to a contract");
        _stops(deploy, words, "a wallet with code launched");
        vm.etch(signer, "");
        _goes(deploy, "control: the same wallet with no code");

        _as(PK);
        vm.setEnv("FUNDED_TOTAL_BZPX", "50000000");
        uint256 clean = vm.snapshotState();
        vm.etch(first, code);
        _stops(fund, words, "a wallet with code signed a tranche");
        vm.etch(first, "");
        _goes(fund, "control: the same tranche with no code");
        vm.revertToState(clean);

        vm.etch(first, code); vm.etch(second, code); vm.etch(guardian, code);
        vm.setEnv("FUNDED_TOTAL_BZPX", "25000000");
        _goes(read, "the reading, with code in launcher()");
        vm.prank(second); s.revokeRole(keccak256("ADMIN_ROLE"), first);
        vm.prank(creator); t.transfer(second, 25_000_000e18);
        signer = second;
        vm.setEnv("PRIVATE_KEY", vm.toString(PK2));
        vm.setEnv("FUNDED_TOTAL_BZPX", "50000000");
        _goes(fund, "the second wallet, with code in it, in the guardian and in launcher()");
        assertEq(s.totalEmissionFunded(), 50_000_000e18, "and it is paid");
        _goes(read, "the reading of what the second wallet paid");
        vm.revertToState(here);
        vm.setEnv("FUNDED_TOTAL_BZPX", "25000000");
        _as(PK);
    }

    function test_EachStepStopsWithoutOneOfItsParametersAndNamesIt_AndWithAllOfThemItRuns() public {
        (address deploy, address fund, address read) = 
            (address(new DeployNaming(address(0))), address(new FundTrancheNaming(address(0))), address(new ReadBackNaming(address(0))));
        string[7] memory names = ["BZPX_ADDRESS", "TREASURY_ADDRESS", "GUARDIAN_ADDRESS", "ADMIN_ADDRESS", "FUNDED_TOTAL_BZPX", "PRIVATE_KEY", "STAKING_ADDRESS"];
        vm.setEnv("BZPX_ADDRESS", vm.toString(address(t)));
        vm.setEnv("TREASURY_ADDRESS", vm.toString(treasury));
        vm.setEnv("GUARDIAN_ADDRESS", vm.toString(guardian));
        vm.setEnv("ADMIN_ADDRESS", vm.toString(second));
        _as(PK);

        // Deploy pays nothing and approves nothing. It asks for no total, and for no contract.
        vm.prank(creator); t.transfer(first, 25_000_000e18);
        vm.setEnv("FUNDED_TOTAL_BZPX", "");
        vm.setEnv("STAKING_ADDRESS", "");
        BlazePhoenixStaking s = BlazePhoenixStaking(vm.computeCreateAddress(first, vm.getNonce(first)));
        for (uint256 i; i < 6; ++i) if (i != 4) _needs(deploy, names[i]);
        assertEq(address(s).code.length, 0, "setup: nothing was deployed by the refused runs");
        _goes(deploy, "the launch with every parameter");

        assertEq(s.bzpx(), address(t), "BZPX_ADDRESS");
        assertEq(s.treasury(), treasury, "TREASURY_ADDRESS");
        assertTrue(s.hasRole(keccak256("GUARDIAN_ROLE"), guardian), "GUARDIAN_ADDRESS");
        assertTrue(s.hasRole(keccak256("ADMIN_ROLE"), second), "ADMIN_ADDRESS, ADMIN_ROLE");
        assertTrue(s.hasRole(bytes32(0), second), "ADMIN_ADDRESS, DEFAULT_ADMIN_ROLE");
        assertEq(s.totalEmissionFunded(), 0, "Deploy paid the contract");
        assertEq(t.balanceOf(first), 25_000_000e18, "Deploy moved BZPX");
        assertEq(t.allowance(first, address(s)), 0, "Deploy approved BZPX");
        _staking(address(s));
        vm.setEnv("FUNDED_TOTAL_BZPX", "0");
        _confirms(read, s, "the reading before the first tranche");

        // The first tranche. In whole BZPX, 90 days of emission are 5 732 877: RESERVE_DAYS is 90 when nobody sets it.
        address pays = address(new FundTrancheNaming(address(s)));
        vm.setEnv("FUNDED_TOTAL_BZPX", "5732876");
        (bool ok, string memory why) = _run(pays);
        assertFalse(ok, "a first tranche under 90 days of emission went on");
        assertTrue(vm.contains(why, "RESERVE_DAYS"), "and the refusal does not say why");
        vm.setEnv("FUNDED_TOTAL_BZPX", "25000000");
        _goes(pays, "the first tranche");
        assertEq(s.totalEmissionFunded(), 25_000_000e18, "FUNDED_TOTAL_BZPX");

        // ReadBack: the same parameters, the address, and no key.
        vm.setEnv("STAKING_ADDRESS", vm.toString(address(s)));
        for (uint256 i; i < 7; ++i) if (i != 5) _needs(read, names[i]);
        vm.setEnv("PRIVATE_KEY", "");
        _confirms(read, s, "the reading with no key");
        vm.setEnv("PRIVATE_KEY", vm.toString(PK));

        _deployAgain(deploy, fund, read, s);
        _whoSigns(fund, s);
        _withCode(s);
        _wrongAddresses(deploy, address(new FundTrancheNaming(address(s))), read, s);
        _shortTranche();

        // FundTranche: all of them.
        vm.setEnv("FUNDED_TOTAL_BZPX", "50000000");
        fund = address(new FundTrancheNaming(address(s)));
        for (uint256 i; i < 7; ++i) _needs(fund, names[i]);
        assertEq(s.totalEmissionFunded(), 25_000_000e18, "setup: nothing was funded by the refused runs");
        _goes(fund, "the tranche with every parameter");
        assertEq(s.totalEmissionFunded(), 50_000_000e18, "the second tranche");
        _confirms(read, s, "the reading after it");
        _theRest(s);

        // RESERVE_DAYS, when somebody sets it, in a wallet that launched nothing.
        _as(PK3);
        vm.setEnv("STAKING_ADDRESS", "");
        vm.setEnv("FUNDED_TOTAL_BZPX", "5732876");
        vm.setEnv("RESERVE_DAYS", "89");
        address last = vm.computeCreateAddress(signer, vm.getNonce(signer));
        _goes(deploy, "the launch of that wallet");
        _staking(last);
        _goes(address(new FundTrancheNaming(last)), "a tranche that asks for 89 days");
        vm.setEnv("RESERVE_DAYS", "90");
    }
}
