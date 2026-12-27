// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

/// The transfer rules of the live BZPX (AdvancedLaunchTokenV7), reduced to what custody meets:
/// a cap of totalSupply * maxWalletBps / 10 000 checked on the RECEIVER only, an exemption map,
/// an allowance that is not spent at type(uint256).max, and an optional reward tracker that is
/// debited and pinged inside every transfer.
contract LiveTokenMock {
    error MaxWalletExceeded(address to, uint256 balance, uint256 cap);

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public exemptFromMaxWallet;
    uint256 public totalSupply;
    uint16 public maxWalletBps = 250;
    address public rewardTracker;

    function mint(address to, uint256 a) external { balanceOf[to] += a; totalSupply += a; }
    function setExempt(address who, bool on) external { exemptFromMaxWallet[who] = on; }
    function setMaxWalletBps(uint16 b) external { maxWalletBps = b; }
    function setRewardTracker(address t) external { rewardTracker = t; }
    function walletCap() public view returns (uint256) {
        return maxWalletBps >= 10_000 ? type(uint256).max : totalSupply * maxWalletBps / 10_000;
    }

    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) { _update(msg.sender, to, a); return true; }
    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        uint256 al = allowance[f][msg.sender];
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        _update(f, to, a);
        return true;
    }

    function _update(address from, address to, uint256 a) internal {
        balanceOf[from] -= a;
        balanceOf[to] += a;
        address t = rewardTracker;
        if (t != address(0)) {
            LiveTrackerMock(t).debit(from);
            (bool ok, ) = t.call(abi.encodeWithSignature("ping(address,address,uint256)", from, to, a));
            ok;
        }
        if (maxWalletBps >= 10_000 || exemptFromMaxWallet[to]) return;
        uint256 cap = totalSupply * maxWalletBps / 10_000;
        if (balanceOf[to] > cap) revert MaxWalletExceeded(to, balanceOf[to], cap);
    }
}

/// HolderRewardsV7 reduced to the two facts custody meets: a holder that has not renounced is
/// pushed BZPX inside the ping of any transfer that touches it, and `renounceShares()` is
/// self-service (HolderRewardsV7.sol:492).
contract LiveTrackerMock {
    LiveTokenMock public immutable token;
    mapping(address => bool) public exempt;
    uint256 public pushed;

    constructor(LiveTokenMock t) { token = t; exempt[address(this)] = true; }
    function renounceShares() external { exempt[msg.sender] = true; }
    function debit(address) external view { require(msg.sender == address(token), "only token"); }
    function ping(address, address to, uint256) external {
        require(msg.sender == address(token), "only token");
        if (exempt[to] || to.code.length == 0) return;   // the mock pays contracts only: the custody under test
        pushed += 1e18;
        token.transfer(to, 1e18);
    }
}
