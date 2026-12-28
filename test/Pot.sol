// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.20;

import {Vm} from "forge-std/Vm.sol";
import {BlazePhoenixStaking} from "../src/BlazePhoenixStaking.sol";
import {BlazePhoenixCell} from "../src/BlazePhoenixCell.sol";

interface IPotToken {
    function balanceOf(address a) external view returns (uint256);
    function transfer(address to, uint256 a) external returns (bool);
}

/// @title  Pot
/// @notice Where the staking's tokens are, for every test that reads, robs or tops up the pot.
///         Since bec3ad8 the staking address holds nothing: custody spreads the balance over cells.
///         A test that read `token.balanceOf(address(staking))` read a constant zero from then on,
///         which failed the exact assertions and silently satisfied the upper bounds (0 <= x).
///
///         Two readings, chosen by what the sentence of the test is about:
///           `held`  the TOKENS custody holds, read from the token: an oracle that owes nothing to
///                   the contract under test (the cell addresses are derived here, by CREATE2).
///           `book`  the BACKING the contract publishes, returned only if it equals what the live
///                   cells hold less `excess` and less `parkedTotal`, both sides read here.
///         A loss is tokens taken from the cells, top one first, as many cells as it takes.
///         A gift goes to a live cell: the only address where a raw transfer reaches the book
///         (test/livetoken/RawTransfers.t.sol pins what happens at the other two).
///
/// @dev    `held`, `book`, `cell` and `live` call out: resolve them BEFORE vm.prank / expectRevert.
library Pot {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    uint256 private constant BOOK = uint256(keccak256("blazephoenix.staking.custody")) - 1;
    address internal constant GONE = address(0xDEAD);

    function _word(BlazePhoenixStaking s, uint256 off) private view returns (uint256) {
        return uint256(vm.load(address(s), bytes32(BOOK + off)));
    }

    /// Cells counted by the book / cells that exist.
    function live(BlazePhoenixStaking s) internal view returns (uint256) { return _word(s, 2); }
    function opened(BlazePhoenixStaking s) internal view returns (uint256) { return _word(s, 3); }

    /// The i-th cell, derived from its creation code and not asked of the contract.
    function at(BlazePhoenixStaking s, uint256 i) internal view returns (address) {
        bytes32 h = keccak256(abi.encodePacked(type(BlazePhoenixCell).creationCode, abi.encode(s.bzpx())));
        return vm.computeCreate2Address(bytes32(i), h, address(s));
    }

    /// The top live cell.
    function cell(BlazePhoenixStaking s) internal view returns (address) {
        uint256 n = live(s);
        require(n != 0, "Pot: no live cell, a gift now would never reach the book");
        return at(s, n - 1);
    }

    /// Tokens in custody: every cell that exists, and the next one to open.
    function held(BlazePhoenixStaking s) internal view returns (uint256 sum) {
        IPotToken t = IPotToken(s.bzpx());
        uint256 n = opened(s);
        for (uint256 i; i <= n; ++i) sum += t.balanceOf(at(s, i));
    }

    /// The live cells their own balances need: ceil(sum / cellCap). E1's shape says live() is this
    /// number after any pull and any pay: every live cell below the top is full, the top one is
    /// not empty. Holds while nothing but the custody takes tokens out of a cell.
    function needed(BlazePhoenixStaking s) internal view returns (uint256) {
        IPotToken t = IPotToken(s.bzpx());
        uint256 sum;
        uint256 n = live(s);
        for (uint256 i; i < n; ++i) sum += t.balanceOf(at(s, i));
        uint256 cap = _word(s, 1);
        return sum / cap + (sum % cap == 0 ? 0 : 1);
    }

    /// `backing()`, checked against the token.
    function book(BlazePhoenixStaking s) internal view returns (uint256 b) {
        IPotToken t = IPotToken(s.bzpx());
        uint256 sum;
        uint256 n = live(s);
        for (uint256 i; i < n; ++i) sum += t.balanceOf(at(s, i));
        uint256 notBook = _word(s, 4) + _word(s, 5);
        b = s.backing();
        require(b == (sum > notBook ? sum - notBook : 0), "Pot: backing() is not what the live cells hold for the book");
    }

    function lose(BlazePhoenixStaking s, uint256 x) internal { loseTo(s, x, GONE); }

    /// Take `x` out of the cells and hand it to `to`; refuses to take more than they hold.
    function loseTo(BlazePhoenixStaking s, uint256 x, address to) internal {
        IPotToken t = IPotToken(s.bzpx());
        for (uint256 i = opened(s); x != 0; ) {
            require(i != 0, "Pot: the loss is larger than the pot");
            address c = at(s, --i);
            uint256 h = t.balanceOf(c);
            uint256 part = x < h ? x : h;
            if (part == 0) continue;
            vm.prank(c);
            require(t.transfer(to, part), "Pot: the token refused the loss");
            x -= part;
        }
    }
}
