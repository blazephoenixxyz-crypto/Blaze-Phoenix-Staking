// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

// The property: an account that is a CONTRACT stakes, claims and withdraws exactly like a
// key-pair account.
//
// Twin worlds: the same position over the same clock, once per kind of account, from the
// same snapshot. The oracle is the key-pair twin, not a number typed here.

import {Base} from "./BlazePhoenixStaking.t.sol";

contract PlainAccount {
    address immutable owner = msg.sender;

    function act(address to, bytes calldata data) external {
        require(msg.sender == owner);
        (bool ok, bytes memory ret) = to.call(data);
        if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
    }
}

contract ContractAccountStakesTest is Base {
    uint256 constant STAKE = 1_000e18;
    uint256 constant T0 = 1_900_000_000;

    PlainAccount account;

    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        staking.fundEmission(10_000_000e18);
        account = new PlainAccount();
        token.mint(address(account), STAKE);
        token.mint(address(0xE0A), STAKE);
    }

    function _call(address who, address to, bytes memory data) private {
        if (who == address(account)) {
            account.act(to, data);
        } else {
            vm.prank(who);
            (bool ok, bytes memory ret) = to.call(data);
            if (!ok) assembly { revert(add(ret, 32), mload(ret)) }
        }
    }

    function _life(address who) private returns (uint256 claimed, uint256 held) {
        _call(who, address(token), abi.encodeCall(token.approve, (address(staking), STAKE)));
        _call(who, address(staking), abi.encodeCall(staking.deposit, (STAKE, 90)));
        assertEq(token.balanceOf(who), 0, "the whole order was staked");

        vm.warp(T0 + 30 days);
        vm.roll(1_000);
        _call(who, address(staking), abi.encodeCall(staking.claimRewards, ()));
        claimed = token.balanceOf(who);

        vm.warp(T0 + 91 days);
        vm.roll(2_000);
        _call(who, address(staking), abi.encodeCall(staking.withdraw, (STAKE)));
        held = token.balanceOf(who);
    }

    function test_AContractAccountStakesLikeAKeyPairAccount() public {
        uint256 world = vm.snapshotState();
        (uint256 claimedKey, uint256 heldKey) = _life(address(0xE0A));
        assertGt(claimedKey, 0, "regime: there was a reward to claim");
        assertGt(heldKey, STAKE + claimedKey, "regime: the exit paid stake and more reward");

        assertTrue(vm.revertToState(world), "regime: same world for the twin");
        assertGt(address(account).code.length, 0, "regime: the account is a contract");
        (uint256 claimed, uint256 held) = _life(address(account));
        assertEq(claimed, claimedKey, "same claim");
        assertEq(held, heldKey, "same final balance");
    }
}
