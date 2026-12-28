// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {BlazePhoenixStaking} from "../../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCustody} from "../../src/BlazePhoenixCustody.sol";
import {BlazePhoenixCell} from "../../src/BlazePhoenixCell.sol";

/// The one place the custody tests name the deployment shape: on 0d3e121 this file built the
/// two-argument staking and returned the staking itself as its only holder (the RED build).
library NewStaking {
    function make(address token, address treasury, uint256 cellCap) internal returns (BlazePhoenixStaking) {
        return new BlazePhoenixStaking(token, treasury, cellCap);
    }
    /// Every cell the staking has opened, by its CREATE2 address (a cell has code once opened).
    function holders(BlazePhoenixStaking s, address token) internal view returns (address[] memory h) {
        uint256 n;
        while (BlazePhoenixCustody.cellAt(address(s), token, n).code.length != 0) ++n;
        h = new address[](n);
        for (uint256 i; i < n; ++i) h[i] = BlazePhoenixCustody.cellAt(address(s), token, i);
    }
    function renounce(address cell) internal { BlazePhoenixCell(cell).renounceHolderRewards(); }
}
