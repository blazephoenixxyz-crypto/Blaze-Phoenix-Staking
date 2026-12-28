// SPDX-License-Identifier: BUSL-1.1
// BlazePhoenix Protocol (c) April 2026 - April 2030
//
//  Fingerprint: 0x74d22ada35c060e71f6759654169f11a856ceedf49ad6ef283d4d82f746ccdc6
//
//  Rights. Original work, copyright automatic under the Berne Convention (1886),
//  licensed under the Business Source License 1.1 stated above. Use outside that
//  grant, before the Change Date, is infringement. Authorship is provable from
//  the Fingerprint's keccak256 preimage without disclosing the authors' identity.
pragma solidity 0.8.28;

/// @title  BlazePhoenixCell
/// @notice One address of the staking's custody. It holds BZPX and nothing else happens here:
///         the constructor approves its creator, the staking, once and for all, and no function
///         of this contract moves a token. Every transfer out is a `transferFrom` the staking
///         makes under that allowance, so the staking's guards (`nonReentrant`, `conserves`,
///         the solvency reads) are the only door.
/// @dev    Invariant: allowance(cell, staking) is the only authority over what a cell holds, and
///         it is set before the cell can hold anything.
contract BlazePhoenixCell {
    address private immutable token;

    error Cell__ApproveFailed();

    constructor(address token_) {
        token = token_;
        (bool ok, bytes memory r) =
            token_.call(abi.encodeWithSelector(0x095ea7b3, msg.sender, type(uint256).max));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert Cell__ApproveFailed();
        renounceHolderRewards();
    }

    /// @notice Take this cell out of the token's holder-reward tracker, when the token has one.
    ///         Permissionless: the target is read from the token, never from the caller, and
    ///         the only effect is that the tracker stops paying this address. What a tracker
    ///         pays to a cell is credited to nobody: inside a staking transaction custody sets it
    ///         aside in `excess`, so it refuses no door (BlazePhoenixCustody, E3); a renounced
    ///         cell is paid nothing and nothing is stranded in it. A token without a tracker (or
    ///         without the getter) makes this a no-op.
    function renounceHolderRewards() public {
        (bool ok, bytes memory r) = token.staticcall(abi.encodeWithSignature("rewardTracker()"));
        if (!ok || r.length != 32) return;
        address tracker = abi.decode(r, (address));
        if (tracker.code.length == 0) return;
        (ok, ) = tracker.call(abi.encodeWithSignature("renounceShares()"));
        ok;
    }
}
