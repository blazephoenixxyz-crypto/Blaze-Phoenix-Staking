// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// ───────────────────────────────────────────────────────────────────────────────
// BlazePhoenix Staking — launch, emission tranches, and a read-back from the network.
//
// Read this script top to bottom before running it; nothing in it is meant to be clever.
//
// BZPX lets an ordinary wallet hold 2.5 % of the supply (25,000,000 BZPX), so the 135,000,000 BZPX of the
// programme are paid in tranches, and the wallet that signs holds one at a time. Three steps, one contract each:
//
//   Deploy        creates BlazePhoenixStaking(bzpx, treasury, cellCap) and names the roles. It moves no
//                 BZPX and approves none
//   FundTranche   pays one tranche, the first one too, up to the total it is told, and only to the contract
//                 launched() names, once the network shows that no role is missing in it
//   ReadBack      signs nothing: reads the contract from the network and compares it with the same
//                 parameters. Run it after each of the other two
//
// NOT ATOMIC. forge runs a step on a local copy of the network first: a check that fails there stops the run with
// nothing sent, and what a step prints is that copy. Then it sends the transactions one by one, and a run can be
// cut between two of them. Only ReadBack reads what the network kept.
//
// THE WALLET THAT LAUNCHES is an ordinary one, made for this and used for nothing else, with gas, that never signed an
// authorization (EIP-7702: some wallet apps offer it as a "smart account"). It gets one tranche at a time, 25,000,000
// BZPX, the most the token lets it hold. With code in it, it could pay in a transaction that is not its own, and create
// contracts for whoever calls it: then Deploy stops, and so does a tranche it signs. ReadBack says it and goes on. All
// the others, the guardian, the second wallet and whoever stakes, may be contracts.
//
// A CUT DEPLOY COSTS GAS AND NOTHING ELSE. It signs five: the custody library, unless somebody already deployed it,
// the staking, and three grantRole. Wait until none of that wallet's transactions is pending, and run ReadBack with a
// total of 0. NOT CONFIRMED means the contract is complete. Any other stop is not yet a verdict on it: a node that does
// not answer, or a wrong address among the parameters, stops ReadBack too. Compare STAKING_ADDRESS with the one Deploy
// printed, and the others with the ones you chose, and run it again, on another node if need be. Only if it still says
// that a role is missing, or that the contract holds another value, leave that contract empty for good and run Deploy
// again: it creates another one. If it says that another contract was already paid, do what that message says.
//
// A CUT FUNDTRANCHE LOSES NOTHING. It signs approve and fundEmission. Between the two the BZPX is still in the
// wallet, and only that wallet can use the approval. If ReadBack passes, the tranche is in. If only
// totalEmissionFunded() differs, wait until none of that wallet's transactions is pending and run it again: the
// same contract, the same wallet, the same total.
//
// ON THE DAY OF THE LAUNCH
//   1. write the wallet in launcher() and commit the line: until then the three steps stop
//   2. Deploy, and ReadBack with FUNDED_TOTAL_BZPX=0. With everything in its place it still ends in NOT CONFIRMED:
//      until launched() names the contract, only the address you typed says which one it is
//   3. take the first wallet's power to name roles away, signed by ADMIN_ADDRESS, and wait until it is in. It keeps
//      ADMIN_ROLE, which is what pays:
//        cast send --interactive --rpc-url "$RPC_URL" "$STAKING_ADDRESS" "revokeRole(bytes32,address)" 0x0000000000000000000000000000000000000000000000000000000000000000 <launcher()>
//   4. count the RoleGranted events of the contract on an explorer. They are five: two of the constructor, three of
//      Deploy. ReadBack says that the wallets it knows hold their roles, not that nobody else holds one: with any
//      other number, somebody else signed with the first key. Leave that contract empty for good, and that wallet too
//   5. see each address prove it is yours. Step 3 proves ADMIN_ADDRESS; TREASURY_ADDRESS and GUARDIAN_ADDRESS sign
//      a message ("cast wallet verify" checks it). The checksum finds a typo, not an address of somebody else, and
//      the treasury never changes
//   6. only now write the address Deploy printed in launched(), commit the line, and run ReadBack again: now it passes.
//      Until here that contract could still be left behind; from here on it is the programme
//   7. only now send the first 25000000 BZPX to launcher(), and not before; then FundTranche with 25000000, and
//      ReadBack with the same total
// The emission clock starts in the block that creates the contract, and what it releases with the reserve empty is
// not paid later: pay the first tranche right after step 6, and say where the contract is only then.
// Nothing in the contract waits for the first tranche: whoever finds it before can already stake in it. A deposit
// earns no emission there until the reserve is funded, and in a contract left behind it never will: only its part of
// the interest, if somebody borrows. Without a debt it comes out whole when its lock ends. What the wallet has no
// room for is set aside in its name, and claimRewards() pays it once there is room.
//
// ONE PROGRAMME. While launched() is empty nothing was paid, and any contract may be left behind. Once it is written
// and committed, that contract is the programme: neither launched() nor launcher() changes again, whatever a node
// says. A node with no answer about a contract says the same as one asked about an empty address. The three steps
// look through every contract launcher() ever created and stop if another one holds a tranche, as far as the node says.
//
// IF THE FIRST KEY IS LOST with launched() empty, run ReadBack with a total of 0 and read it as after a cut Deploy,
// above. If it ends in NOT CONFIRMED, that contract is whole, and somebody may already have staked in it: keep
// launcher() as it is and go on from step 3. No step up to 6 needs the first key. Only if the contract is shown to be
// incomplete, or step 4 or 5 fails, leave it empty for good, write another wallet in launcher() and run Deploy with it.
// With launched() written, ADMIN_ADDRESS signs the tranches, the first one too. It does not see a payment launcher() signed
// before, which may still enter, so it first takes that wallet's role away, and then the payment reverts:
//   cast send --interactive --rpc-url "$RPC_URL" "$STAKING_ADDRESS" "revokeRole(bytes32,address)" "$(cast keccak ADMIN_ROLE)" <launcher()>
// Wait a minute, run ReadBack with the total from before the tranche, and only if it passes run FundTranche.
//
// PARAMETERS (environment). A missing one stops the run by its name; only RESERVE_DAYS has a default.
// An address goes in with its capitals, which are its checksum (EIP-55): one wrong character, or an
// address in small letters, stops the run. None of the others may be the address of the token.
//   BZPX_ADDRESS        the token
//   TREASURY_ADDRESS    where the protocol's revenue goes. Immutable: it cannot change later
//   GUARDIAN_ADDRESS    gets GUARDIAN_ROLE: pause() and declareEmergency()
//   ADMIN_ADDRESS       a second wallet, not launcher(): gets ADMIN_ROLE and DEFAULT_ADMIN_ROLE, so losing the
//                       first key does not leave the contract without anybody to fund it or to name roles
//   PRIVATE_KEY         the signing wallet. Deploy: launcher(), with gas. FundTranche: the wallet that holds the
//                       tranche, launcher(), or ADMIN_ADDRESS once launcher() has no ADMIN_ROLE
//   STAKING_ADDRESS     FundTranche and ReadBack: printed by Deploy
//   FUNDED_TOTAL_BZPX   FundTranche and ReadBack, in whole BZPX: what totalEmissionFunded() reads once the step is
//                       done, all tranches together. 0 after Deploy, 25000000 for the first tranche, 50000000 for
//                       the second. It is the total and not the amount: once the tranche is in, the same step
//                       again stops. While it is still on its way the same step again pays once too, but only if
//                       the node does not count what is pending as already sent, or the wallet holds less than two
//                       tranches: wait until none of its transactions is pending
//   RESERVE_DAYS        FundTranche: days of emission the reserve must cover after a tranche; 90 if not set. Asked of
//                       the local copy, before anything is signed: the transactions do not carry it. ReadBack
//                       prints how many days the reserve covers on the network ("Reserve dry at"). It counts from
//                       the last time somebody used the contract, as if the whole time since had been paid: with
//                       nobody staking it says less than the reserve really covers, never more
//
// RUN (any Foundry host). Without --broadcast a step shows what it would sign and sends nothing. Keep --slow: it
// sends each transaction only once the one before it is in.
//   read -rs PRIVATE_KEY && export PRIVATE_KEY      # keeps the key out of the shell history
//   forge script script/Deploy.s.sol:Deploy      --rpc-url "$RPC_URL" --broadcast --slow
//   FUNDED_TOTAL_BZPX=0 forge script script/Deploy.s.sol:ReadBack --rpc-url "$RPC_URL"
// and for each tranche, the first one too, with FUNDED_TOTAL_BZPX raised:
//   forge script script/Deploy.s.sol:FundTranche --rpc-url "$RPC_URL" --broadcast --slow
//   forge script script/Deploy.s.sol:ReadBack    --rpc-url "$RPC_URL"
//
//   (add --verify --etherscan-api-key $KEY to verify sources on a supported explorer)
//
// A funded tranche does not come back before the programme ends (8 years).
// ───────────────────────────────────────────────────────────────────────────────

import {Script, console2} from "forge-std/Script.sol";
import {BlazePhoenixStaking} from "../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCustody} from "../src/BlazePhoenixCustody.sol";

interface IERC20Min {
    function approve(address spender, uint256 amount) external returns (bool);
    function balanceOf(address who) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

/// What the three steps share: the parameters, the tranche, and the read-back.
abstract contract StakingStep is Script {
    /// The whole programme: the most the tranches may add up to. It is the script's own number,
    /// deliberately not read from the contract: `pinEmission` compares it with the deployed
    /// `TOTAL_REWARDS()`, so editing either side alone fails the run during simulation, before any
    /// transaction is broadcast.
    uint256 public constant EMISSION = 135_000_000e18;

    /// THE STAKING CONTRACT OF THE PROGRAMME: zero until it is launched. On the day of the launch a commit writes
    /// here, in the place of `address(0)`, the address Deploy printed, before the first tranche. A cut launch leaves more than one
    /// contract of the same wallet: this line, and not what a node answers about them, says which one is paid.
    function launched() public view virtual returns (address) { return address(0); }

    /// THE WALLET THAT LAUNCHES: zero until a commit writes it here, before the launch. It is the only one that signs
    /// Deploy, which proves it with the key. While it holds no code, only its own transactions can create a contract at
    /// the addresses that follow from it, so every step takes a staking contract only if it is one of those. It is not a
    /// parameter: an address out of the wrong list could be a stranger's, and his contract would then be one of "its own".
    function launcher() public view virtual returns (address) { return address(0); }

    /// The gas `fundEmission` goes out with. Not the estimate: one wei sent to the next cell after it was made, by
    /// anybody, and the tranche opens two cells and not one. At least twice the most a tranche was seen to use.
    uint256 public constant FUND_GAS = 6_000_000;

    bytes32 internal constant ADMIN_ROLE    = keccak256("ADMIN_ROLE");
    bytes32 internal constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");
    /// Where the custody keeps `cellCap` in the staking's storage: the contract has no view for it.
    bytes32 internal constant CELL_CAP_SLOT = keccak256("blazephoenix.staking.custody");

    struct Params {
        address bzpx;
        address treasury;
        address guardian;
        address admin;      // the second wallet
        address deployer;   // the wallet that signs Deploy: launcher()
        uint256 funded;     // totalEmissionFunded once the step is done, in wei
    }

    function _params() internal view returns (Params memory p) {
        p.deployer = launcher();
        require(p.deployer != address(0), "launcher() is empty: write there the wallet that launches, commit the line, and run this again");
        p.bzpx     = _address("BZPX_ADDRESS");
        p.treasury = _address("TREASURY_ADDRESS");
        p.guardian = _address("GUARDIAN_ADDRESS");
        p.admin    = _address("ADMIN_ADDRESS");
    }

    /// Asked of launcher() when it signs, and of nobody else. With code it can pay without spending a number of its own,
    /// so two payments no longer compete for the same one, and what it created is no longer its word alone. If the code
    /// comes later, with the key lost, the second wallet still pays the tranches: that is why it is not asked of every step.
    function _bare(Params memory p) internal view {
        require(p.deployer.code.length == 0, "launcher() holds code (EIP-7702): it can pay in a transaction that is not its own, and this step does not see it. Sign nothing more with it. With launched() empty, write another wallet there, a new one that signed no authorization. With launched() written, take the code away first (an authorization to address(0)), or take its role away and sign with ADMIN_ADDRESS (IF THE FIRST KEY IS LOST, at the top of this file)");
    }

    function _total() internal view returns (uint256) { return vm.envUint("FUNDED_TOTAL_BZPX") * 1e18; }

    /// The address in `name`, only if it is written with the capitals of its checksum. The refusal does
    /// not repeat what was typed, which may be a key, nor offer the corrected capitals of a wrong address.
    function _address(string memory name) internal view returns (address a) {
        a = vm.envAddress(name);
        require(
            keccak256(bytes(vm.envString(name))) == keccak256(bytes(vm.toString(a))),
            string.concat(name, " fails its checksum: copy it again, capitals included")
        );
    }

    function _staking(Params memory p) internal view returns (BlazePhoenixStaking) {
        address a = _address("STAKING_ADDRESS");
        require(a != p.bzpx, "STAKING_ADDRESS is the token");
        require(launched() == address(0) || a == launched(), "STAKING_ADDRESS is not the contract launched() names");
        return BlazePhoenixStaking(a);
    }

    function _reserveDays() internal view returns (uint256) {
        return vm.envOr("RESERVE_DAYS", uint256(90));
    }

    function _named(Params memory p) internal pure {
        require(p.bzpx     != address(0), "BZPX_ADDRESS is zero");
        require(p.treasury != address(0), "TREASURY_ADDRESS is zero");
        require(p.guardian != address(0), "GUARDIAN_ADDRESS is zero");
        require(p.admin    != address(0), "ADMIN_ADDRESS is zero");
        require(p.treasury != p.bzpx, "TREASURY_ADDRESS is the token");
        require(p.guardian != p.bzpx, "GUARDIAN_ADDRESS is the token");
        require(p.admin    != p.bzpx, "ADMIN_ADDRESS is the token");
        // the constructor gives launcher() both of its roles: named here too, a cut contract would read as complete
        require(p.admin    != p.deployer, "ADMIN_ADDRESS is launcher(): name a second wallet");
    }

    /// Returns `totalRewards` when it equals EMISSION; reverts otherwise.
    function pinEmission(uint256 totalRewards) public pure returns (uint256) {
        require(totalRewards == EMISSION, "Deploy: EMISSION != TOTAL_REWARDS()");
        return totalRewards;
    }

    /// The most one address may hold of `bzpx`, MEASURED on the token: totalSupply * maxWalletBps
    /// / 10 000 when the token publishes a `maxWalletBps()` below 10 000, no cap otherwise. This is
    /// the cell cap the staking is deployed with; nothing here assumes an exemption.
    function walletCap(address bzpx) public view returns (uint256) {
        (bool ok, bytes memory r) = bzpx.staticcall(abi.encodeWithSignature("maxWalletBps()"));
        if (!ok || r.length != 32) return type(uint256).max;
        uint256 bps = abi.decode(r, (uint256));
        return bps >= 10_000 ? type(uint256).max : IERC20Min(bzpx).totalSupply() * bps / 10_000;
    }

    /// The last second the reserve covers if somebody earns the whole time. Time with nobody
    /// staking costs the reserve nothing, so the real date is this one or later.
    function runsDryAt(BlazePhoenixStaking staking) public view returns (uint256) {
        (uint256 lo, uint256 hi) = (staking.lastRewardTime(), staking.emissionEnd());
        uint256 covered = staking.emittedAt(lo) + staking.rewardReserve();
        if (staking.emittedAt(hi) <= covered) return hi;
        while (hi - lo > 1) {                                  // emittedAt(lo) <= covered < emittedAt(hi)
            uint256 mid = (lo + hi) / 2;
            if (staking.emittedAt(mid) <= covered) lo = mid; else hi = mid;
        }
        return lo;
    }

    /// Inside a broadcast: `funder` pays what is missing up to `p.funded`.
    function _tranche(Params memory p, BlazePhoenixStaking staking, address funder, uint256 reserveDays) internal {
        uint256 before = staking.totalEmissionFunded();
        require(p.funded > before, "FUNDED_TOTAL_BZPX is already funded: nothing to pay");
        require(p.funded <= EMISSION, "FUNDED_TOTAL_BZPX is above the 135M of the programme");
        uint256 amount = p.funded - before;
        (uint256 cap, uint256 has) = (walletCap(p.bzpx), IERC20Min(p.bzpx).balanceOf(funder));
        console2.log("Tranche (BZPX)  :", amount / 1e18);
        // to the last decimal: with one wei from a stranger in it the token refuses the wallet a full tranche
        console2.log("Signer holds    : %18e", has);
        console2.log("It may receive  : %18e", has < cap ? cap - has : 0);
        require(amount <= cap, "the tranche is above the token wallet cap");
        require(has >= amount, "the signing wallet holds less than the tranche");
        require(!staking.emergencyMode(), "the staking is in an emergency: its reserve pays nobody");

        // exactly the tranche, never more. If a payment signed before is still on its way when this step is run again:
        // with its approve not in yet, both runs sign the same two numbers, and only one of each can enter; with it in,
        // the payment that enters first spends the approval, and the other one reverts. Neither holds on a node that
        // counts a pending transaction as sent: this approve would then come after that payment, and renew the approval
        uint256 backing = staking.backing();
        require(IERC20Min(p.bzpx).approve(address(staking), amount), "approve failed");
        staking.fundEmission{gas: FUND_GAS}(amount);
        require(staking.backing() >= backing + amount, "the custody did not grow by the tranche");

        // read after the funding, which first brings the emission clock up to now
        uint256 until = block.timestamp + reserveDays * 1 days;
        if (until > staking.emissionEnd()) until = staking.emissionEnd();
        require(runsDryAt(staking) >= until, "the reserve would run dry before RESERVE_DAYS: fund more");
    }

    /// The address of a created contract follows from the wallet and the number of its transaction, so a
    /// stranger cannot have one among these, whatever his contract answers.
    function _origin(Params memory p, address staking) internal view {
        uint256 sent = vm.getNonce(p.deployer);
        for (uint256 n; n < sent; ++n) if (vm.computeCreateAddress(p.deployer, n) == staking) return;
        revert("launcher() did not create this staking contract");
    }

    /// Of all the contracts launcher() created, none but `but` holds a tranche: as far as the node says, which is not a
    /// proof. It is there for a launched() written wrong, or changed after a tranche.
    function _alone(Params memory p, address but) internal view {
        uint256 sent = vm.getNonce(p.deployer);
        for (uint256 n; n < sent; ++n) {
            address at = vm.computeCreateAddress(p.deployer, n);
            if (at == but) continue;
            (bool ok, bytes memory r) = at.staticcall{gas: 100_000}(abi.encodeWithSignature("totalEmissionFunded()"));
            bool paid = ok && r.length == 32 && abi.decode(r, (uint256)) != 0;
            // not a require: it would write its message, and grow the memory, for every transaction
            if (paid) revert(string.concat("launcher() already paid another staking contract: ", vm.toString(at), ". Sign nothing more: with launched() empty, run ReadBack with that address. If it names another one, two are paid: fund neither until it is decided which one is the programme"));
        }
    }

    /// The contract is the one the parameters describe. Every line holds at launch and years later.
    function _same(Params memory p, BlazePhoenixStaking staking) internal view {
        require(address(staking).code.length != 0, "STAKING_ADDRESS has no code on this network");
        _origin(p, address(staking));
        pinEmission(staking.TOTAL_REWARDS());                   // before anything is paid to it, or left behind as good
        require(staking.bzpx()     == p.bzpx,     "bzpx() is not BZPX_ADDRESS");
        require(staking.treasury() == p.treasury, "treasury() is not TREASURY_ADDRESS");
        require(staking.hasRole(GUARDIAN_ROLE, p.guardian), "GUARDIAN_ADDRESS does not hold GUARDIAN_ROLE");
        require(staking.hasRole(ADMIN_ROLE, p.admin),       "ADMIN_ADDRESS does not hold ADMIN_ROLE");
        require(staking.hasRole(staking.DEFAULT_ADMIN_ROLE(), p.admin), "ADMIN_ADDRESS does not hold DEFAULT_ADMIN_ROLE");
        uint256 cap = walletCap(p.bzpx);
        uint256 cellCap = uint256(vm.load(address(staking), CELL_CAP_SLOT));
        require(cellCap != 0 && cellCap <= cap, "a custody cell may outgrow the token wallet cap");
        // E2: the hatch pays a whole position in one transfer, so the stake cap must fit a wallet.
        require(staking.MAX_STAKE_PER_WALLET() <= cap, "Deploy: MAX_STAKE_PER_WALLET above the token wallet cap");
    }

    /// `_same`, and the money: what was funded, and where the token says it sits.
    function _readBack(Params memory p, BlazePhoenixStaking staking) internal view {
        _same(p, staking);
        require(staking.totalEmissionFunded() == p.funded, "totalEmissionFunded() is not FUNDED_TOTAL_BZPX");
        // E1, read back from the token: the BZPX sit in cells, none above the wallet cap. A stranger
        // may have sent some to a cell, so they hold at least what the contract counts, not exactly.
        uint256 cap = walletCap(p.bzpx);
        uint256 held;
        for (uint256 i; ; ++i) {
            address cell = BlazePhoenixCustody.cellAt(address(staking), p.bzpx, i);
            if (cell.code.length == 0) break;
            uint256 b = IERC20Min(p.bzpx).balanceOf(cell);
            require(b <= cap, "Deploy: a custody cell above the token wallet cap");
            held += b;
        }
        require(held >= staking.backing(), "the cells hold less than backing()");
        // a tranche raises what is held and what is owed alike, so it hides nothing and cures nothing here
        require(staking.isSolvent(), "the staking holds less than it owes: a tranche does not cure it");

        uint256 dry = runsDryAt(staking);
        console2.log("Staking         :", address(staking));
        console2.log("VERSION         :", staking.VERSION());
        console2.log("Funded (BZPX)   :", staking.totalEmissionFunded() / 1e18);
        console2.log("Reserve (BZPX)  :", staking.rewardReserve() / 1e18);
        console2.log("Held (BZPX)     :", held / 1e18);
        console2.log("Emission from/to:", staking.emissionStart(), staking.emissionEnd());
        console2.log("Reserve dry at  :", dry, "days from now:", dry > block.timestamp ? (dry - block.timestamp) / 1 days : 0);
        console2.log("Paused/emergency:", staking.paused(), staking.emergencyMode());
    }

    function _print(Params memory p) internal view {
        console2.log("Chain and block :", block.chainid, block.number);
        console2.log("BZPX token      :", p.bzpx);
        console2.log("Treasury        :", p.treasury);
        console2.log("Guardian        :", p.guardian);
        console2.log("Second admin    :", p.admin);
        console2.log("Deployer        :", p.deployer);
        if (p.deployer.code.length != 0) console2.log("WARNING: launcher() holds code (EIP-7702). From then on that it created a contract proves nothing: trust only the address Deploy printed");
        console2.log("Funded after    :", p.funded / 1e18);
    }
}

contract Deploy is StakingStep {
    function run() external {
        Params memory p = _params();
        require(launched() == address(0), "launched() names a contract: run FundTranche, not Deploy");
        require(vm.addr(vm.envUint("PRIVATE_KEY")) == p.deployer, "the signing wallet is not launcher()");
        _bare(p);
        _alone(p, address(0));
        _launch(p, vm.envUint("PRIVATE_KEY"));
    }

    /// Like `_fund` and `_check`, not to be called from outside: what `run` asks first, these do not ask again.
    /// No BZPX moves here and none is approved: whatever a cut run leaves behind is empty, and may be left there.
    function _launch(Params memory p, uint256 pk) internal returns (BlazePhoenixStaking staking) {
        p.funded = 0;
        _named(p);
        _print(p);

        vm.startBroadcast(pk);
        uint256 cap = walletCap(p.bzpx);
        console2.log("Token wallet cap:", cap);
        staking = new BlazePhoenixStaking(p.bzpx, p.treasury, cap);
        staking.grantRole(GUARDIAN_ROLE, p.guardian);
        staking.grantRole(ADMIN_ROLE, p.admin);
        staking.grantRole(staking.DEFAULT_ADMIN_ROLE(), p.admin);
        vm.stopBroadcast();

        _readBack(p, staking);
        console2.log("=== EVERY CHECK PASSED ON THE LOCAL COPY. Once sent, run ReadBack with STAKING_ADDRESS above and a total of 0 ===");
    }
}

contract FundTranche is StakingStep {
    function run() external {
        Params memory p = _params();
        p.funded = _total();
        // the key says who signs; an address copied from the wrong list does not
        address signer = vm.addr(vm.envUint("PRIVATE_KEY"));
        require(signer == p.deployer || signer == p.admin, "the signing wallet is neither launcher() nor ADMIN_ADDRESS");
        if (signer == p.deployer) _bare(p);
        // whoever signs: this line, and not what a node answers, says which contract is paid
        require(launched() != address(0), "launched() is empty: run ReadBack first, with the total already paid, 0 before the first tranche. When NOT CONFIRMED is all it says, and steps 3 to 5 at the top of this file are done, write there the address Deploy printed, commit the line, and only then fund it");
        _alone(p, address(_staking(p)));
        _fund(p, _staking(p), vm.envUint("PRIVATE_KEY"), _reserveDays());
    }

    /// The signer needs ADMIN_ROLE: the first wallet, or the second one if the first key is lost. It never raises the
    /// number of contracts that are paid, and of the two wallets only one can pay at a time, as long as nobody gives
    /// launcher() its role back.
    function _fund(Params memory p, BlazePhoenixStaking staking, uint256 pk, uint256 reserveDays) internal {
        _named(p);
        _print(p);
        console2.log("Signing wallet  :", vm.addr(pk));
        _same(p, staking);
        // neither wallet sees what the other has on its way; without the role, a payment of launcher() reverts
        require(vm.addr(pk) == p.deployer || !staking.hasRole(ADMIN_ROLE, p.deployer), "launcher() still holds ADMIN_ROLE, and a payment it signed may still enter: sign with it. Only if its key is lost, take the role away with ADMIN_ADDRESS (IF THE FIRST KEY IS LOST, at the top of this file), wait a minute, and fund if ReadBack passes with the total from before this tranche");

        vm.startBroadcast(pk);
        _tranche(p, staking, vm.addr(pk), reserveDays);
        vm.stopBroadcast();

        _readBack(p, staking);
        console2.log("=== EVERY CHECK PASSED ON THE LOCAL COPY. Once sent, run ReadBack ===");
    }
}

contract ReadBack is StakingStep {
    function run() external view {
        Params memory p = _params();
        p.funded = _total();
        BlazePhoenixStaking staking = _staking(p);
        _check(p, staking);
        // with two contracts paid neither is confirmed, whatever launched() says: it may have been written wrong
        _alone(p, address(staking));
        // last, so that whatever else is wrong is said first. It does not say which address to write: that is
        // the one Deploy printed, and the one read here may be anybody's
        require(launched() != address(0), "NOT CONFIRMED: launched() is empty. Once steps 3 to 5 at the top of this file are done, write there the address Deploy printed, commit the line and run ReadBack again");
        console2.log("=== READ BACK FROM THE NETWORK: it is what the parameters say ===");
    }

    function _check(Params memory p, BlazePhoenixStaking staking) internal view {
        _named(p);
        _print(p);
        _readBack(p, staking);
    }
}
