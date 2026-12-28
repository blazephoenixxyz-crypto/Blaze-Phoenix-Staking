// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";

/// The wallet the live token exempts from its limit, where the forks put the supply. The token is asked for it; if it
/// has no such question, the environment is (BZPX_CREATOR), and with no answer the suite is skipped and says why.
abstract contract LiveCreator is Test {
    function _creator(address token) internal returns (address who) {
        (bool ok, bytes memory r) = token.staticcall(abi.encodeWithSignature("creator()"));
        who = ok && r.length == 32 ? abi.decode(r, (address)) : vm.envOr("BZPX_CREATOR", address(0));
        if (who == address(0)) vm.skip(true, "the token answers no creator(): set BZPX_CREATOR");
    }
}
