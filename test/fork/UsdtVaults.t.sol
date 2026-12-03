// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {console2} from "forge-std/console2.sol";
import {QuicknodeEarnProxy, UsdtForkBase, IUSDT, IVault} from "./UsdtForkBase.sol";

/// @notice One end-to-end flow for each of the 22 candidate USDT vaults, at the canary size
///         (500 USDT) and at the launch minimum (5,000 USDT). A vault passes only if both
///         tests pass. A vault that reverts at any step leaves the deploy list.
/// @dev    Flow per vault V (reference vault R = #2, or #3 when V is #2):
///         1. deposit into V alone; 2. withdraw 10% from V alone; 3. rebalance half of V to R
///         with a 1% fee in V shares; 4. rebalance all of R back to V; 5. exit all of V with a
///         1% exit fee; 6. the owner sweeps the V fee shares and redeems them.
///         After each step the proxy holds no USDT and no USDT allowance to V or R.
///         Each test runs with `isolate`: every top-level call is its own transaction, as on chain.
///         Morpho V2 keeps per-transaction state in transient storage, so without it the time skips
///         between the steps would not reach V2 vaults.
/// forge-config: default.isolate = true
contract UsdtVaultsForkTest is UsdtForkBase {
    uint256 internal constant CANARY = 500e6;
    uint256 internal constant LAUNCH_MIN = 5_000e6;
    uint256 internal constant FEE_BPS = 100; // 1%

    function refFor(address v) internal pure returns (address) {
        return v == REF_A ? REF_B : REF_A;
    }

    function assertClean(string memory step, address v, address r) internal view {
        assertEq(usdtOf(address(proxy)), 0, string.concat(step, ": proxy holds USDT"));
        assertEq(IUSDT(USDT).allowance(address(proxy), v), 0, string.concat(step, ": proxy USDT allowance to vault"));
        assertEq(IUSDT(USDT).allowance(address(proxy), r), 0, string.concat(step, ": proxy USDT allowance to ref"));
    }

    function wait() internal {
        skip(1 hours);
        vm.roll(block.number + 300);
    }

    function _flow(uint256 n, uint256 amt) internal {
        address v = vaults()[n - 1];
        address r = refFor(v);
        assertEq(IVault(v).asset(), USDT, "vault asset is not USDT");
        assertTrue(proxy.isVaultApproved(v), "vault not whitelisted");

        // 1. Deposit into V alone.
        fundAndApprove(user, amt);
        mustCall("deposit", user, abi.encodeCall(QuicknodeEarnProxy.selfBatchDeposit, (a1(v), u1(amt), noBurns())));
        uint256 s0 = sharesOf(v, user);
        assertGt(s0, 0, "deposit: no shares");
        assertEq(usdtOf(user), 0, "deposit: USDT left with the user");
        assertEq(sharesOf(v, address(proxy)), 0, "deposit: proxy holds shares");
        assertClean("deposit", v, r);

        vm.startPrank(user);
        IVault(v).approve(address(proxy), type(uint256).max);
        IVault(r).approve(address(proxy), type(uint256).max);
        vm.stopPrank();
        wait();

        // 2. Withdraw 10% from V alone.
        uint256 w = s0 / 10;
        mustCall(
            "withdraw (partial)",
            user,
            abi.encodeCall(QuicknodeEarnProxy.selfBatchWithdraw, (a1(v), u1(w), u1(0), noBurns()))
        );
        assertEq(sharesOf(v, user), s0 - w, "withdraw (partial): shares");
        assertGt(usdtOf(user), 0, "withdraw (partial): no USDT back");
        assertClean("withdraw (partial)", v, r);
        wait();

        // 3. Rebalance half of V to R, fee 1% in V shares.
        uint256 s1 = sharesOf(v, user);
        uint256 fee1 = s1 * FEE_BPS / 10_000;
        uint256 move = s1 / 2;
        mustCall(
            "rebalance out",
            executor,
            abi.encodeCall(QuicknodeEarnProxy.rebalance, (user, v, r, move, a1(v), u1(fee1)))
        );
        assertEq(sharesOf(v, user), s1 - fee1 - move, "rebalance out: V shares");
        assertGt(sharesOf(r, user), 0, "rebalance out: no R shares");
        assertEq(sharesOf(v, address(proxy)), fee1, "rebalance out: proxy fee shares");
        assertEq(sharesOf(r, address(proxy)), 0, "rebalance out: proxy holds R shares");
        assertClean("rebalance out", v, r);
        wait();

        // 4. Rebalance all of R back to V, no fee.
        uint256 s2 = sharesOf(v, user);
        uint256 rs = sharesOf(r, user);
        mustCall("rebalance in", executor, abi.encodeCall(QuicknodeEarnProxy.rebalance, (user, r, v, rs, noAddr(), noUint())));
        assertEq(sharesOf(r, user), 0, "rebalance in: R shares left");
        assertGt(sharesOf(v, user), s2, "rebalance in: no new V shares");
        assertEq(sharesOf(v, address(proxy)), fee1, "rebalance in: proxy fee shares");
        assertEq(sharesOf(r, address(proxy)), 0, "rebalance in: proxy holds R shares");
        assertClean("rebalance in", v, r);
        wait();

        // 5. Exit all of V, exit fee 1%.
        uint256 s3 = sharesOf(v, user);
        uint256 fee2 = s3 * FEE_BPS / 10_000;
        mustCall(
            "withdraw (exit)",
            user,
            abi.encodeCall(QuicknodeEarnProxy.selfBatchWithdraw, (a1(v), u1(s3), u1(fee2), noBurns()))
        );
        assertEq(sharesOf(v, user), 0, "withdraw (exit): V shares left");
        assertEq(sharesOf(v, address(proxy)), fee1 + fee2, "withdraw (exit): proxy fee shares");
        assertClean("withdraw (exit)", v, r);

        // 6. The owner sweeps the fee shares and redeems them.
        uint256 fees = fee1 + fee2;
        mustCall("sweep", owner, abi.encodeCall(QuicknodeEarnProxy.sweep, (v, fees)));
        assertEq(sharesOf(v, address(proxy)), 0, "sweep: proxy fee shares left");
        assertEq(sharesOf(v, owner), fees, "sweep: owner shares");
        vm.prank(owner);
        (bool ok, bytes memory ret) = v.call(abi.encodeCall(IVault.redeem, (fees, owner, owner)));
        assertTrue(ok, string.concat("fee redeem reverted: ", vm.toString(ret)));
        assertEq(sharesOf(v, owner), 0, "fee redeem: owner shares left");
        uint256 feeUsdt = usdtOf(owner);
        assertGt(feeUsdt, 0, "fee redeem: no USDT");

        // Value: user USDT + fee USDT covers the deposit, minus 1 bp + 10 wei of rounding.
        uint256 userUsdt = usdtOf(user);
        uint256 back = userUsdt + feeUsdt;
        assertGe(back + amt / 10_000 + 10, amt, "value lost in the round trip");
        assertLt(userUsdt, amt, "user got the fees back");
        assertEq(usdtOf(address(proxy)), 0, "end: proxy holds USDT");

        console2.log("vault #", n, v);
        console2.log("  amount, user back, fee back:", amt, userUsdt, feeUsdt);
        console2.log("  share decimals:", IVault(v).decimals());
        if (back >= amt) console2.log("  gain (wei):", back - amt);
        else console2.log("  loss (wei):", amt - back);
    }

    function test_v01_500() public {
        _flow(1, CANARY);
    }

    function test_v01_5000() public {
        _flow(1, LAUNCH_MIN);
    }

    function test_v02_500() public {
        _flow(2, CANARY);
    }

    function test_v02_5000() public {
        _flow(2, LAUNCH_MIN);
    }

    function test_v03_500() public {
        _flow(3, CANARY);
    }

    function test_v03_5000() public {
        _flow(3, LAUNCH_MIN);
    }

    function test_v04_500() public {
        _flow(4, CANARY);
    }

    function test_v04_5000() public {
        _flow(4, LAUNCH_MIN);
    }

    function test_v05_500() public {
        _flow(5, CANARY);
    }

    function test_v05_5000() public {
        _flow(5, LAUNCH_MIN);
    }

    function test_v06_500() public {
        _flow(6, CANARY);
    }

    function test_v06_5000() public {
        _flow(6, LAUNCH_MIN);
    }

    function test_v07_500() public {
        _flow(7, CANARY);
    }

    function test_v07_5000() public {
        _flow(7, LAUNCH_MIN);
    }

    function test_v08_500() public {
        _flow(8, CANARY);
    }

    function test_v08_5000() public {
        _flow(8, LAUNCH_MIN);
    }

    function test_v09_500() public {
        _flow(9, CANARY);
    }

    function test_v09_5000() public {
        _flow(9, LAUNCH_MIN);
    }

    function test_v10_500() public {
        _flow(10, CANARY);
    }

    function test_v10_5000() public {
        _flow(10, LAUNCH_MIN);
    }

    function test_v11_500() public {
        _flow(11, CANARY);
    }

    function test_v11_5000() public {
        _flow(11, LAUNCH_MIN);
    }

    function test_v12_500() public {
        _flow(12, CANARY);
    }

    function test_v12_5000() public {
        _flow(12, LAUNCH_MIN);
    }

    function test_v13_500() public {
        _flow(13, CANARY);
    }

    function test_v13_5000() public {
        _flow(13, LAUNCH_MIN);
    }

    function test_v14_500() public {
        _flow(14, CANARY);
    }

    function test_v14_5000() public {
        _flow(14, LAUNCH_MIN);
    }

    function test_v15_500() public {
        _flow(15, CANARY);
    }

    function test_v15_5000() public {
        _flow(15, LAUNCH_MIN);
    }

    function test_v16_500() public {
        _flow(16, CANARY);
    }

    function test_v16_5000() public {
        _flow(16, LAUNCH_MIN);
    }

    function test_v17_500() public {
        _flow(17, CANARY);
    }

    function test_v17_5000() public {
        _flow(17, LAUNCH_MIN);
    }

    function test_v18_500() public {
        _flow(18, CANARY);
    }

    function test_v18_5000() public {
        _flow(18, LAUNCH_MIN);
    }

    function test_v19_500() public {
        _flow(19, CANARY);
    }

    function test_v19_5000() public {
        _flow(19, LAUNCH_MIN);
    }

    function test_v20_500() public {
        _flow(20, CANARY);
    }

    function test_v20_5000() public {
        _flow(20, LAUNCH_MIN);
    }

    function test_v21_500() public {
        _flow(21, CANARY);
    }

    function test_v21_5000() public {
        _flow(21, LAUNCH_MIN);
    }

    function test_v22_500() public {
        _flow(22, CANARY);
    }

    function test_v22_5000() public {
        _flow(22, LAUNCH_MIN);
    }
}
