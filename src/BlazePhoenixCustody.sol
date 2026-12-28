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

import {BlazePhoenixMathLib as ML} from "./BlazePhoenixMathLib.sol";
import {BlazePhoenixCell}          from "./BlazePhoenixCell.sol";

/// @title  BlazePhoenixCustody
/// @notice Where the staking keeps its BZPX when the token caps what one address may hold.
///         The balance is spread over cells, each at most `cellCap`; the staking's book does not
///         know or care how many. Linked library: it runs in the staking's context
///         (DELEGATECALL), so the staking is the spender of every allowance and the creator of
///         every cell, and none of this code counts against the staking's size.
///
///         E1 (custody). For every cell c, after every pull:  balanceOf(c) <= cellCap, and
///            balance() == sum of balanceOf(c) over the live cells - excess - parkedTotal. The balances are
///            READ from the token at the moment of use, never carried: a donation uses up room.
///         E3 (the move). For every pull and every pay, of any size, in any order, with S the
///            sum over the live cells:
///                S after + paid == S before + pulled + g,   g >= 0,   excess += g.
///            So the change of balance() == what that pull or pay moved, to the wei, with no
///            threshold. g is whatever else reached the live cells: what a cell held when it
///            joined the count (E1-entry: its address is public before it opens), and what
///            arrives while the token runs code that is not ours, on a transfer or when a cell
///            opens. It is credited to nobody and refuses nothing. A shortfall is not g: it stays in
///            balance(), and the staking's `conserves` refuses it.
///         W1 (the window). While that code runs, balance() is not below its value before the
///            move less `amount`: what is parked for the receiver goes back to the book before
///            it is offered. So a book that is solvent between doors reads solvent inside them.
///         Shape. Pulls fill the top cell and open the next; pays drain from the top down, and
///            a cell that paid all it held leaves the live count. So, while the token's cap is
///            cellCap, every live cell below the top is full, and
///                live == ceil((balance + excess + parkedTotal) / cellCap).
///
///         A token without a cap is `cellCap = type(uint256).max`: one cell, for good.
library BlazePhoenixCustody {
    /// @dev Same selector as the staking's own error: a refused transfer reads as before.
    error Staking__TransferFailed();

    event CellOpened(uint256 indexed index, address cell);
    /// @dev `parked` is what custody holds for `to` after the payment that changed it.
    event Parked(address indexed to, uint256 parked);

    struct Book {
        address token;
        uint256 cellCap;
        uint256 live;      // cells [0, live) are counted; the top one is the only one not full
        uint256 opened;    // cells [0, opened) exist
        uint256 excess;    // held by the live cells and nobody's: every g of E3
        uint256 parkedTotal;                  // held by the live cells for receivers: sum of `parked`
        mapping(address => uint256) parked;   // paid by the book, refused by the token, the receiver's
    }

    // keccak256("blazephoenix.staking.custody") - 1
    bytes32 private constant BOOK_SLOT = 0x33d60ae4ea70995b3598336e6d9a3bacf463b2a6d40580f8e2e464150874cffd;

    function _book() private pure returns (Book storage b) {
        bytes32 s = BOOK_SLOT;
        assembly ("memory-safe") { b.slot := s }
    }

    /// @notice Set once, in the staking's constructor.
    function init(address token_, uint256 cellCap_) external {
        Book storage b = _book();
        b.token = token_;
        b.cellCap = cellCap_;
    }

    /// @notice The i-th cell of `staking`: a CREATE2 address, the same before and after it opens.
    function cellAt(address staking, address token_, uint256 i) public pure returns (address) {
        return _at(staking, _initHash(token_), i);
    }

    /// @dev Of every cell of this token: hashed once per call, whatever the number of cells.
    function _initHash(address t) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(type(BlazePhoenixCell).creationCode, abi.encode(t)));
    }

    function _at(address staking, bytes32 h, uint256 i) private pure returns (address) {
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), staking, bytes32(i), h)))));
    }

    /// @dev What cells [0, n) hold, each read from the token.
    function _sum(address t, bytes32 h, uint256 n) private view returns (uint256 sum) {
        for (uint256 i; i < n; ++i) sum += ML.rawBalanceOf(t, _at(address(this), h, i));
    }

    /// @dev E3: `held` is S after + paid, `ours` is S before + pulled.
    function _setAside(Book storage b, uint256 held, uint256 ours) private {
        if (held > ours) b.excess += held - ours;
    }

    /// @notice Take `amount` from `from` into custody.  sum of the parts == amount, and each
    ///         part is min(what is left, cellCap - balanceOf(cell)) on the balance read here.
    function pull(address from, uint256 amount) external {
        Book storage b = _book();
        (address t, uint256 cap, uint256 live) = (b.token, b.cellCap, b.live);
        bytes32 h = _initHash(t);
        uint256 before = _sum(t, h, live);
        uint256 left = amount;
        uint256 i = live == 0 ? 0 : live - 1;
        for (; left != 0; ++i) {
            address c = i < b.opened ? _at(address(this), h, i) : _open(b, t, i);
            uint256 held = ML.rawBalanceOf(t, c);
            uint256 part = _min(left, cap > held ? cap - held : 0);
            if (part == 0) continue;
            if (!ML.rawTransferFrom(t, from, c, part)) revert Staking__TransferFailed();
            left -= part;
        }
        if (i > live) b.live = live = i;
        _setAside(b, _sum(t, h, live), before + amount);
    }

    /// @notice Pay `amount` to `to` out of custody, top cell first; a cell that paid all it held
    ///         leaves the live count.
    ///         E2 (payment). For every payment, every receiver and every rule of the token:
    ///             delivered + parked[to] after == amount + parked[to] before,
    ///         and balance() falls by exactly `amount`. The token is the instrument: each part is
    ///         offered whole, and where the token refuses it the receiver is read like a cell,
    ///         room = cellCap - balanceOf(to). What the receiver did not take stays in the cells
    ///         as the receiver's, outside the book, and is offered again, first, by every later
    ///         payment to the same receiver, `pay(to, 0)` included. A payment the token refuses
    ///         is therefore never a revert; only paying more than custody holds is.
    function pay(address to, uint256 amount) external {
        Book storage b = _book();
        (address t, uint256 live, uint256 was) = (b.token, b.live, b.parked[to]);
        uint256 left = amount + was;
        if (left == 0) return;
        if (was != 0) { b.parked[to] = 0; b.parkedTotal -= was; }   // W1: before any code but ours runs
        bytes32 h = _initHash(t);
        uint256 before = _sum(t, h, live);
        uint256 paid;
        for (uint256 i = live; left != 0; ) {
            if (i == 0) revert Staking__TransferFailed();
            address c = _at(address(this), h, --i);
            uint256 held = ML.rawBalanceOf(t, c);
            uint256 part = _min(left, held);
            uint256 sent = part == 0 ? 0 : _deliver(b, t, c, to, part);
            left -= sent;
            paid += sent;
            if (sent == held) live = i;
            if (sent != part) break;                       // the receiver is full
        }
        b.live = live;
        if (left != 0) { b.parked[to] = left; b.parkedTotal += left; }
        if (left != was) emit Parked(to, left);
        _setAside(b, _sum(t, h, live) + paid, before);
    }

    /// @dev What `to` took of `part` from cell `c`: all of it, else its room under the cap, else nothing.
    function _deliver(Book storage b, address t, address c, address to, uint256 part) private returns (uint256) {
        if (ML.rawTransferFrom(t, c, to, part)) return part;
        (uint256 cap, uint256 has) = (b.cellCap, ML.rawBalanceOf(t, to));
        part = _min(part, cap > has ? cap - has : 0);
        return part != 0 && ML.rawTransferFrom(t, c, to, part) ? part : 0;
    }

    /// @notice What custody holds for the book: the live cells, each read from the token, less
    ///         the excess and less what is parked for receivers. Zero where the token took more
    ///         than that away (never a revert).
    function balance() external view returns (uint256 sum) {
        Book storage b = _book();
        (address t, uint256 live, uint256 notBook) = (b.token, b.live, b.excess + b.parkedTotal);
        sum = _sum(t, _initHash(t), live);
        sum = sum > notBook ? sum - notBook : 0;
    }

    function _min(uint256 a, uint256 b_) private pure returns (uint256) { return a < b_ ? a : b_; }

    function _open(Book storage b, address t, uint256 i) private returns (address c) {
        c = address(new BlazePhoenixCell{salt: bytes32(i)}(t));
        b.opened = i + 1;
        emit CellOpened(i, c);
    }
}
