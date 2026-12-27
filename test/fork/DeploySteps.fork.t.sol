// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {DeploySteps, IToken} from "../DeploySteps.t.sol";
import {LiveCreator} from "./LiveCreator.sol";

// The steps of script/Deploy.s.sol and every mistake of that suite, on a fork of Base with the live
// BZPX. The wallet the token exempts from its limit gets its balance from the fork. Everything else is the token's own code. Skipped without DRPC_KEY.
contract DeployStepsForkTest is DeploySteps, LiveCreator {
    IToken  internal constant BZPX    = IToken(0x2a05F61D75B0ef417B25D321Da86a420aE4A6222);
    uint256 internal constant BLOCK   = 73429632;

    function setUp() public override {
        string memory key = vm.envOr("DRPC_KEY", string(""));
        if (bytes(key).length == 0) { vm.skip(true); return; }
        vm.createSelectFork(string.concat("https://lb.drpc.live/base/", key), BLOCK);
        super.setUp();
    }

    function _token() internal override {
        T = BZPX;
        rich = _creator(address(T));
        assertTrue(T.exemptFromMaxWallet(rich), "setup: the wallet with the supply is exempt on chain");
        deal(address(T), rich, 400_000_000e18);
    }
}
