// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {QuicknodeEarnProxy, BridgeBurn, UsdtForkBase, IUSDT, IVault, ICreateX} from "./UsdtForkBase.sol";

/// @notice Contract-level fork tests for the USDT proxy: the deploy facts, the bytecode
///         parity with the live audited implementation, the USDT approve rule, the
///         disabled CCTP paths, the wrong-asset vault paths and the role guards.
contract UsdtProxyForkTest is UsdtForkBase {
    /// @dev The live Ethereum USDC proxy and its implementation (the audited build of 9782b90).
    address internal constant LIVE_USDC_PROXY = 0x48b415841165304f7EfaA7D5dD5FC65cc7B4bd8e;
    address internal constant LIVE_USDC_IMPL = 0x8Fa214346b389d4FE22cd4444a89924958D11807;
    address internal constant LIVE_MESSAGE_TRANSMITTER = 0x81D40F21F12A8F0E3252Bccb954D722d4c464B64;
    address internal constant LIVE_TOKEN_MESSENGER = 0x28b5a0e9C621a5BadaA536219b3a228C8168cf5d;

    function callAs(address from, address target, bytes memory data) internal returns (bool ok, bytes memory ret) {
        vm.prank(from);
        (ok, ret) = target.call(data);
    }

    /// @dev The call must revert with exactly `expected`, and the proxy must still hold no USDT.
    function expectFail(string memory label, address from, bytes memory data, bytes memory expected) internal {
        (bool ok, bytes memory ret) = callAs(from, address(proxy), data);
        assertFalse(ok, label);
        assertEq(ret, expected, label);
        assertEq(usdtOf(address(proxy)), 0, string.concat(label, ": proxy holds USDT"));
    }

    function userDeposit(uint256 a, uint256 b) internal {
        fundAndApprove(user, a + b);
        vm.prank(user);
        proxy.selfBatchDeposit(a2(REF_A, REF_B), u2(a, b), noBurns());
        vm.startPrank(user);
        IVault(REF_A).approve(address(proxy), type(uint256).max);
        IVault(REF_B).approve(address(proxy), type(uint256).max);
        vm.stopPrank();
    }

    function exitBurn(address to, uint256 amount) internal pure returns (BridgeBurn[] memory b) {
        b = new BridgeBurn[](1);
        b[0] = BridgeBurn({
            destDomain: 6,
            mintRecipient: bytes32(uint256(uint160(to))),
            destinationCaller: bytes32(0),
            amount: amount,
            maxFee: 0,
            minFinalityThreshold: 2000
        });
    }

    function cctpMessage(address beneficiary) internal pure returns (bytes memory m) {
        m = new bytes(408);
        assembly {
            mstore(add(m, add(32, 376)), beneficiary)
        }
    }

    // ------------------------------------------------------------------ deploy

    /// @dev The facts that DG4 and DG5 check after the real deploy.
    function test_deploy_facts() public view {
        assertGt(CREATEX.code.length, 0, "CreateX has no code");
        assertEq(address(proxy), predicted, "proxy address");
        assertEq(
            predicted,
            ICreateX(CREATEX).computeCreate3Address(guardedSaltFor(deployer, salt())),
            "prediction from the guarded salt"
        );
        assertEq(bytes20(salt()), bytes20(deployer), "salt prefix is the deployer");
        assertEq(uint8(salt()[20]), 0, "salt byte 21 (no cross-chain protection)");
        assertEq(uint96(uint256(salt())), SALT_VERSION, "salt version");
        assertEq(address(uint160(uint256(vm.load(address(proxy), IMPL_SLOT)))), address(impl), "impl slot");

        assertEq(proxy.owner(), owner, "owner");
        assertEq(proxy.pendingOwner(), address(0), "pendingOwner");
        assertEq(proxy.executor(), executor, "executor");
        assertEq(proxy.relayer(), address(0), "relayer");
        assertEq(address(proxy.usdc()), USDT, "token");
        assertEq(proxy.messageTransmitter(), address(0), "messageTransmitter");
        assertEq(proxy.tokenMessenger(), address(0), "tokenMessenger");
        assertEq(address(impl.usdc()), USDT, "impl token");
        assertEq(impl.owner(), address(0), "impl has no owner");

        address[] memory want = vaults();
        address[] memory got = proxy.getApprovedVaults();
        assertEq(got.length, 22, "vault count");
        for (uint256 i = 0; i < want.length; i++) {
            assertEq(got[i], want[i], "vault order");
            assertTrue(proxy.isVaultApproved(want[i]), "vault approved");
            assertEq(IVault(want[i]).asset(), USDT, "vault asset (DG5)");
        }
    }

    /// @dev The implementation under test is byte for byte the live audited implementation,
    ///      except the 4 immutables (token, 2 CCTP addresses, UUPS self address). The offsets
    ///      are the `immutableReferences` of the 9782b90 build (solc 0.8.28, via-IR, 200 runs).
    function test_impl_matches_live_audited_code() public view {
        assertEq(
            address(uint160(uint256(vm.load(LIVE_USDC_PROXY, IMPL_SLOT)))), LIVE_USDC_IMPL, "live impl slot"
        );
        bytes memory ours = address(impl).code;
        bytes memory live = LIVE_USDC_IMPL.code;
        assertEq(ours.length, 13_067, "our code size");
        assertEq(live.length, 13_067, "live code size");

        uint16[10] memory tokenAt = [uint16(596), 2078, 2879, 5833, 7472, 7622, 8960, 9323, 11469, 12114];
        uint16[3] memory transmitterAt = [uint16(2188), 2989, 5361];
        uint16[5] memory messengerAt = [uint16(1169), 5800, 7191, 7706, 11953];
        uint16[2] memory selfAt = [uint16(6430), 6790];

        for (uint256 i = 0; i < tokenAt.length; i++) {
            assertEq(wordAt(ours, tokenAt[i]), asWord(USDT), "our token word");
            assertEq(wordAt(live, tokenAt[i]), asWord(USDC), "live token word");
            mask(ours, tokenAt[i]);
            mask(live, tokenAt[i]);
        }
        for (uint256 i = 0; i < transmitterAt.length; i++) {
            assertEq(wordAt(ours, transmitterAt[i]), bytes32(0), "our transmitter word");
            assertEq(wordAt(live, transmitterAt[i]), asWord(LIVE_MESSAGE_TRANSMITTER), "live transmitter word");
            mask(ours, transmitterAt[i]);
            mask(live, transmitterAt[i]);
        }
        for (uint256 i = 0; i < messengerAt.length; i++) {
            assertEq(wordAt(ours, messengerAt[i]), bytes32(0), "our messenger word");
            assertEq(wordAt(live, messengerAt[i]), asWord(LIVE_TOKEN_MESSENGER), "live messenger word");
            mask(ours, messengerAt[i]);
            mask(live, messengerAt[i]);
        }
        for (uint256 i = 0; i < selfAt.length; i++) {
            assertEq(wordAt(ours, selfAt[i]), asWord(address(impl)), "our self word");
            assertEq(wordAt(live, selfAt[i]), asWord(LIVE_USDC_IMPL), "live self word");
            mask(ours, selfAt[i]);
            mask(live, selfAt[i]);
        }
        assertEq(keccak256(ours), keccak256(live), "code differs outside the immutables");
    }

    function asWord(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    function wordAt(bytes memory code, uint256 offset) internal pure returns (bytes32 w) {
        assembly {
            w := mload(add(add(code, 32), offset))
        }
    }

    function mask(bytes memory code, uint256 offset) internal pure {
        assembly {
            mstore(add(add(code, 32), offset), 0)
        }
    }

    function test_reinitialize_blocked() public {
        address[] memory none = new address[](0);
        bytes memory invalidInit = abi.encodeWithSelector(bytes4(0xf92ee8a9)); // InvalidInitialization()
        (bool ok, bytes memory ret) =
            callAs(user, address(proxy), abi.encodeCall(QuicknodeEarnProxy.initialize, (user, none)));
        assertFalse(ok);
        assertEq(ret, invalidInit);
        (ok, ret) = callAs(user, address(impl), abi.encodeCall(QuicknodeEarnProxy.initialize, (user, none)));
        assertFalse(ok);
        assertEq(ret, invalidInit);
    }

    /// @dev The same deployer cannot deploy twice with the same salt: CreateX reverts with
    ///      `FailedContractCreation(CreateX)`.
    function test_redeploy_same_salt_fails() public {
        (bool ok, bytes memory ret) = callAs(
            deployer,
            CREATEX,
            abi.encodeCall(ICreateX.deployCreate3, (salt(), proxyInitCode(address(impl), deployer, vaults())))
        );
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSignature("FailedContractCreation(address)", CREATEX));
        assertEq(proxy.owner(), owner);
    }

    /// @dev Another caller with the deployer's salt does not reach the predicted address:
    ///      CreateX treats the salt as random and hashes it. A squat first does not block
    ///      the deployer either.
    function test_other_caller_cannot_take_the_address() public {
        address attacker = makeAddr("attacker");
        bytes32 s = salt();
        vm.prank(attacker);
        address got = ICreateX(CREATEX).deployCreate3(s, proxyInitCode(address(impl), attacker, vaults()));
        assertTrue(got != predicted);
        assertEq(got, ICreateX(CREATEX).computeCreate3Address(keccak256(abi.encode(s))));
        assertEq(proxy.owner(), owner);

        bytes32 s2 = saltFor(deployer, SALT_VERSION + 1);
        address p2 = ICreateX(CREATEX).computeCreate3Address(guardedSaltFor(deployer, s2));
        vm.prank(attacker);
        address got2 = ICreateX(CREATEX).deployCreate3(s2, proxyInitCode(address(impl), attacker, vaults()));
        assertTrue(got2 != p2);
        assertEq(p2.code.length, 0);
        vm.prank(deployer);
        assertEq(ICreateX(CREATEX).deployCreate3(s2, proxyInitCode(address(impl), deployer, vaults())), p2);
    }

    // ------------------------------------------------------------ batch path

    /// @dev Two vaults in one deposit and one withdraw (the arrays that the app sends).
    function test_batch_deposit_and_withdraw_two_vaults() public {
        userDeposit(3_000e6, 2_000e6);
        uint256 sa = sharesOf(REF_A, user);
        uint256 sb = sharesOf(REF_B, user);
        assertGt(sa, 0);
        assertGt(sb, 0);
        assertEq(usdtOf(user), 0);
        assertEq(usdtOf(address(proxy)), 0);
        vm.prank(user);
        proxy.selfBatchWithdraw(a2(REF_A, REF_B), u2(sa, sb), u2(sa / 100, 0), noBurns());
        assertEq(sharesOf(REF_A, user), 0);
        assertEq(sharesOf(REF_B, user), 0);
        assertEq(sharesOf(REF_A, address(proxy)), sa / 100);
        assertGt(usdtOf(user), 4_900e6);
        assertEq(usdtOf(address(proxy)), 0);
    }

    // ------------------------------------------------------ USDT approve rule

    /// @dev A leftover proxy allowance does not block a deposit: the contract uses forceApprove.
    function test_leftover_proxy_allowance_deposit() public {
        vm.prank(address(proxy));
        IUSDT(USDT).approve(REF_A, 1);
        assertEq(IUSDT(USDT).allowance(address(proxy), REF_A), 1);
        userDeposit(1_000e6, 1_000e6);
        assertEq(IUSDT(USDT).allowance(address(proxy), REF_A), 0);
        assertGt(sharesOf(REF_A, user), 0);
        assertEq(usdtOf(address(proxy)), 0);
    }

    function test_leftover_proxy_allowance_rebalance() public {
        userDeposit(1_000e6, 1_000e6);
        vm.prank(address(proxy));
        IUSDT(USDT).approve(REF_B, 1);
        uint256 sb = sharesOf(REF_B, user);
        uint256 sa = sharesOf(REF_A, user);
        vm.prank(executor);
        proxy.rebalance(user, REF_A, REF_B, sa, noAddr(), noUint());
        assertGt(sharesOf(REF_B, user), sb);
        assertEq(IUSDT(USDT).allowance(address(proxy), REF_B), 0);
        assertEq(usdtOf(address(proxy)), 0);
    }

    /// @dev A wallet must approve 0 before it changes a non-zero USDT allowance.
    function test_wallet_approve_zero_first() public {
        deal(USDT, user, 3_000e6);
        vm.startPrank(user);
        IUSDT(USDT).approve(address(proxy), 2_000e6);
        proxy.selfBatchDeposit(a1(REF_A), u1(1_000e6), noBurns());
        assertEq(IUSDT(USDT).allowance(user, address(proxy)), 1_000e6);
        (bool ok,) = USDT.call(abi.encodeCall(IUSDT.approve, (address(proxy), 5_000e6)));
        assertFalse(ok, "non-zero to non-zero approve must revert");
        assertEq(IUSDT(USDT).allowance(user, address(proxy)), 1_000e6);
        IUSDT(USDT).approve(address(proxy), 0);
        IUSDT(USDT).approve(address(proxy), 5_000e6);
        assertEq(IUSDT(USDT).allowance(user, address(proxy)), 5_000e6);
        vm.stopPrank();
    }

    // ------------------------------------------------ CCTP paths are disabled

    function test_no_cctp_deposit_with_burn_reverts() public {
        fundAndApprove(user, 2_000e6);
        expectFail(
            "selfBatchDeposit with a burn",
            user,
            abi.encodeCall(QuicknodeEarnProxy.selfBatchDeposit, (a1(REF_A), u1(1_000e6), exitBurn(user, 1_000e6))),
            abi.encodeWithSelector(QuicknodeEarnProxy.ZeroAddress.selector)
        );
        assertEq(usdtOf(user), 2_000e6);
    }

    function test_no_cctp_withdraw_with_burn_reverts() public {
        userDeposit(1_000e6, 1_000e6);
        uint256 sa = sharesOf(REF_A, user);
        expectFail(
            "selfBatchWithdraw with a burn",
            user,
            abi.encodeCall(
                QuicknodeEarnProxy.selfBatchWithdraw, (a1(REF_A), u1(sa), u1(0), exitBurn(user, type(uint256).max))
            ),
            abi.encodeWithSelector(QuicknodeEarnProxy.ZeroAddress.selector)
        );
        assertEq(sharesOf(REF_A, user), sa);
    }

    function test_no_cctp_withdraw_and_bridge_reverts() public {
        userDeposit(1_000e6, 1_000e6);
        uint256 sa = sharesOf(REF_A, user);
        expectFail(
            "withdrawAndBridge, exit pairing",
            executor,
            abi.encodeCall(
                QuicknodeEarnProxy.withdrawAndBridge,
                (user, REF_A, sa, noAddr(), noUint(), uint32(6), bytes32(uint256(uint160(user))), bytes32(0), 0, uint32(2000))
            ),
            abi.encodeWithSelector(QuicknodeEarnProxy.ZeroAddress.selector)
        );
        bytes32 self = bytes32(uint256(uint160(address(proxy))));
        expectFail(
            "withdrawAndBridge, rebalance pairing",
            executor,
            abi.encodeCall(
                QuicknodeEarnProxy.withdrawAndBridge,
                (user, REF_A, sa, noAddr(), noUint(), uint32(6), self, self, 0, uint32(2000))
            ),
            abi.encodeWithSelector(QuicknodeEarnProxy.ZeroAddress.selector)
        );
        assertEq(sharesOf(REF_A, user), sa);
    }

    function test_no_cctp_relay_without_relayer_reverts() public {
        expectFail(
            "relayAndDeposit, relayer unset",
            makeAddr("anyone"),
            abi.encodeCall(QuicknodeEarnProxy.relayAndDeposit, (cctpMessage(user), "", user, a1(REF_A), u1(1))),
            abi.encodeWithSelector(QuicknodeEarnProxy.UnauthorizedRelayer.selector)
        );
    }

    /// @dev Even with a relayer set, the relay cannot mint: the message transmitter is 0.
    function test_no_cctp_relay_with_relayer_reverts() public {
        address relayer = makeAddr("relayer");
        vm.prank(owner);
        proxy.setRelayer(relayer);
        userDeposit(1_000e6, 1_000e6);
        expectFail(
            "relayAndDeposit, relayer set",
            relayer,
            abi.encodeCall(QuicknodeEarnProxy.relayAndDeposit, (cctpMessage(user), "", user, a1(REF_A), u1(1))),
            ""
        );
    }

    function test_no_cctp_emergency_claim_reverts() public {
        expectFail(
            "emergencyClaimBridge",
            user,
            abi.encodeCall(QuicknodeEarnProxy.emergencyClaimBridge, (cctpMessage(user), "")),
            ""
        );
    }

    // ------------------------------------------------------ wrong-asset vault

    function addUsdcVault() internal {
        vm.prank(owner);
        proxy.addVault(VAULT_USDC);
        assertTrue(proxy.isVaultApproved(VAULT_USDC));
        assertEq(IVault(VAULT_USDC).asset(), USDC);
    }

    function test_deposit_into_usdc_vault_reverts() public {
        addUsdcVault();
        fundAndApprove(user, 1_000e6);
        bytes memory data =
            abi.encodeCall(QuicknodeEarnProxy.selfBatchDeposit, (a1(VAULT_USDC), u1(1_000e6), noBurns()));
        bytes memory expected = abi.encodeWithSignature("Error(string)", "ERC20: transfer amount exceeds allowance");
        expectFail("deposit into a USDC vault", user, data, expected);
        deal(USDC, address(proxy), 5_000e6);
        expectFail("deposit into a USDC vault, proxy holds USDC", user, data, expected);
        assertEq(usdtOf(user), 1_000e6);
    }

    function test_rebalance_into_usdc_vault_reverts() public {
        addUsdcVault();
        userDeposit(1_000e6, 1_000e6);
        vm.prank(user);
        IVault(VAULT_USDC).approve(address(proxy), type(uint256).max);
        uint256 sa = sharesOf(REF_A, user);
        expectFail(
            "rebalance into a USDC vault",
            executor,
            abi.encodeCall(QuicknodeEarnProxy.rebalance, (user, REF_A, VAULT_USDC, sa, noAddr(), noUint())),
            abi.encodeWithSignature("Error(string)", "ERC20: transfer amount exceeds allowance")
        );
        assertEq(sharesOf(REF_A, user), sa);
    }

    // ------------------------------------------------------------ role guards

    function test_role_guards() public {
        bytes memory notOwner = abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", user);
        expectFail("setExecutor by non-owner", user, abi.encodeCall(QuicknodeEarnProxy.setExecutor, (user)), notOwner);
        expectFail("setRelayer by non-owner", user, abi.encodeCall(QuicknodeEarnProxy.setRelayer, (user)), notOwner);
        expectFail("addVault by non-owner", user, abi.encodeCall(QuicknodeEarnProxy.addVault, (VAULT_USDC)), notOwner);
        expectFail("sweep by non-owner", user, abi.encodeCall(QuicknodeEarnProxy.sweep, (REF_A, 1)), notOwner);
        expectFail(
            "upgrade by non-owner",
            user,
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", address(impl), ""),
            notOwner
        );
        expectFail(
            "rebalance by non-executor",
            user,
            abi.encodeCall(QuicknodeEarnProxy.rebalance, (user, REF_A, REF_B, 1, noAddr(), noUint())),
            abi.encodeWithSelector(QuicknodeEarnProxy.UnauthorizedExecutor.selector)
        );
        // The deployer keeps no role after the hand-over.
        bytes memory notOwnerDeployer = abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", deployer);
        expectFail(
            "setExecutor by the old deployer",
            deployer,
            abi.encodeCall(QuicknodeEarnProxy.setExecutor, (deployer)),
            notOwnerDeployer
        );
    }
}
