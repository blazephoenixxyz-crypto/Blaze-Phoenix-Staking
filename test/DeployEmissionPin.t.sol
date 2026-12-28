// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// =============================================================================
//  script/Deploy.s.sol funds the emission in tranches, up to its own constant,
//  EMISSION. The contract caps funding at TOTAL_REWARDS. The two are separate
//  numbers that answer the same question today; they are pinned, not fused:
//    - the script's total equals the contract's cap, by value;
//    - pinEmission refuses any other value, one wei either side included;
//    - Deploy refuses the contract it created when it reports a different
//      cap, so the pin is wired into the steps, not only defined.
//  The steps themselves: test/DeploySteps.t.sol.
//  Mutants: .github/scripts/mutants.py, "Deploy: ..." entries.
// =============================================================================

import {Test} from "forge-std/Test.sol";
import {BlazePhoenixStaking} from "../src/BlazePhoenixStaking.sol";
import {StakingStep} from "../script/Deploy.s.sol";
import {DeployOpen, FundTrancheOpen} from "./DeploySteps.t.sol";
import {LiveTokenMock} from "./livetoken/LiveTokenMock.sol";

contract DeployEmissionPinTest is Test {
    bytes constant PIN_ERR = bytes("Deploy: EMISSION != TOTAL_REWARDS()");
    uint256 constant PK = 0xB2D0C5;

    DeployOpen d;
    LiveTokenMock token;                        // enforces the wallet limit of the live token
    address deployer = vm.addr(PK);
    address creator  = address(0xB0B);          // exempt, and where the whole supply starts
    address treasury = address(0x7EA5);

    function setUp() public {
        d = new DeployOpen();
        token = new LiveTokenMock();
        token.mint(creator, 1_000_000_000e18);
        token.setExempt(creator, true);
    }

    function _p(uint256 funded) internal view returns (StakingStep.Params memory) {
        return StakingStep.Params({
            bzpx: address(token), treasury: treasury, guardian: address(0x6A), admin: address(0xAD2), deployer: deployer, funded: funded
        });
    }
    /// Deploy and the first tranche, by a wallet that was paid it by a transfer the token accepted.
    function _launch(uint256 tranche) internal returns (BlazePhoenixStaking s) {
        vm.prank(creator); token.transfer(deployer, tranche);
        s = d.launch(_p(0), PK);
        new FundTrancheOpen().fund(_p(tranche), s, PK, 90);
    }

    function _cap() internal returns (uint256) {
        return new BlazePhoenixStaking(address(token), treasury, type(uint256).max).TOTAL_REWARDS();
    }

    function test_DeployEmissionEqualsTotalRewards() public {
        uint256 cap = _cap();
        assertEq(d.EMISSION(), cap, "script amount != contract cap");
        assertEq(d.pinEmission(cap), cap, "pin does not return the cap");
    }

    function test_PinEmissionRefusesOneWeiEitherSide() public {
        uint256 cap = _cap();
        vm.expectRevert(PIN_ERR);
        d.pinEmission(cap - 1);
        vm.expectRevert(PIN_ERR);
        d.pinEmission(cap + 1);
        vm.expectRevert(PIN_ERR);
        d.pinEmission(0);
    }

    function testFuzz_PinEmissionRefusesAnyOtherValue(uint256 x) public {
        vm.assume(x != d.EMISSION());
        vm.expectRevert(PIN_ERR);
        d.pinEmission(x);
    }

    function test_TheLaunchFundsItsTrancheToTheWei() public {
        uint256 tranche = token.walletCap();
        BlazePhoenixStaking s = _launch(tranche);
        assertEq(s.rewardReserve(), tranche, "reserve != tranche");
        assertEq(s.totalEmissionFunded(), tranche, "funded != tranche");
        assertEq(token.balanceOf(deployer), 0, "deployer kept a remainder");
    }

    /// Deploy itself, and not only the step that pays: a contract nobody could fund to the end is not left as good.
    function test_DeployRunRefusesWhenTheDeployedCapDiffers() public {
        uint256 cap = _cap();
        address predicted = vm.computeCreateAddress(deployer, vm.getNonce(deployer));
        vm.mockCall(predicted, abi.encodeWithSignature("TOTAL_REWARDS()"), abi.encode(cap + 1));
        vm.etch(predicted, ""); // mockCall gives a codeless target a placeholder; clear it so CREATE lands
        vm.expectRevert(PIN_ERR);
        d.launch(_p(0), PK);
    }

    // ── max-wallet preflight (live BZPX = AdvancedLaunchTokenV7, 250 bps of supply) ──────────
    // The run measures the token's wallet cap W and deploys with cellCap = W; it refuses a token
    // whose W is below MAX_STAKE_PER_WALLET (the hatch pays a whole position in one transfer).
    // No address is exempted anywhere in this file.

    bytes constant ROOM_HATCH    = bytes("Deploy: MAX_STAKE_PER_WALLET above the token wallet cap");

    /// A token whose wallet cap sits below the per-wallet stake cap: the hatch could not pay out.
    /// supply 1e27, 149 bps -> 14.9M < 15M (one bp under the exact boundary).
    function test_DeployRunRefusesATokenCapBelowTheStakeCap() public {
        token.setMaxWalletBps(149);
        vm.expectRevert(ROOM_HATCH);
        d.launch(_p(0), PK);
    }

    /// The exact boundary: 1e27 * 150 / 10 000 = 15 000 000e18 == MAX_STAKE_PER_WALLET, the run lands.
    function test_DeployRunAcceptsATokenCapAtOrAboveTheStakeCap() public {
        token.setMaxWalletBps(150);
        uint256 tranche = token.walletCap();
        assertEq(_launch(tranche).rewardReserve(), tranche, "reserve != tranche");
    }

    /// An uncapped token (maxWalletBps >= 10 000, AdvancedLaunchTokenV7.sol:135) needs no exemption
    /// and no tranches.
    function test_DeployRunAcceptsAnUncappedTokenWithoutExemptions() public {
        uint256 cap = _cap();
        token.setMaxWalletBps(10_000);
        assertEq(_launch(cap).rewardReserve(), cap, "reserve != cap");
    }
}
