// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {QuicknodeEarnProxy, BridgeBurn} from "../../contracts/QuicknodeEarnProxy.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

/// @dev Tether USDT has no bool return on approve, transfer and transferFrom.
interface IUSDT {
    function approve(address spender, uint256 value) external;
    function transfer(address to, uint256 value) external;
    function balanceOf(address who) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
}

interface IVault {
    function asset() external view returns (address);
    function decimals() external view returns (uint8);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function balanceOf(address who) external view returns (uint256);
    function approve(address spender, uint256 value) external returns (bool);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256);
}

interface ICreateX {
    function deployCreate3(bytes32 salt, bytes memory initCode) external payable returns (address);
    function computeCreate3Address(bytes32 salt) external view returns (address);
}

/// @notice Ethereum fork base for the USDT proxy. It deploys the audited `QuicknodeEarnProxy`
///         with USDT as its token and no CCTP, the same way as the planned USDT deploy:
///         a deployer EOA calls CreateX `deployCreate3` with a deployer-guarded salt and
///         `initialize(deployer, vaults)`, then sets the executor and hands the ownership on.
/// @dev    Fork by the `ethereum` alias in `foundry.toml` (env `ETHEREUM_RPC_URL`). With the env
///         unset, `setUp` reverts: the tests fail, they do not skip.
abstract contract UsdtForkBase is Test {
    /// @dev Pinned block (2026-12-03), shortly after the vault list was read from the Morpho API.
    ///      Set env `USDT_FORK_BLOCK` to run the same tests at another block (for example just
    ///      before the deploy).
    uint256 internal constant FORK_BLOCK = 26_546_000;

    address internal constant USDT = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant CREATEX = 0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed;

    /// @dev Salt version for the USDT proxy: ASCII "USDT".
    uint96 internal constant SALT_VERSION = 0x55534454;

    /// @dev A USDC vault, for the wrong-asset tests (Steakhouse USDC).
    address internal constant VAULT_USDC = 0xBEEF01735c132Ada46AA9aA4c54623cAA92A64CB;

    /// @dev Reference vaults for the rebalance legs: #2 Steakhouse USDT (V1), and
    ///      #3 Steakhouse Prime USDT (V2) when the vault under test is #2.
    address internal constant REF_A = 0xbEef047a543E45807105E51A8BBEFCc5950fcfBa;
    address internal constant REF_B = 0xbeef003C68896c7D2c3c60d363e8d71a49Ab2bf9;

    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address internal deployer = makeAddr("deployer");
    address internal owner = makeAddr("owner");
    address internal executor = makeAddr("usdtExecutor");
    address internal user = makeAddr("user");

    QuicknodeEarnProxy internal impl;
    QuicknodeEarnProxy internal proxy;
    address internal predicted;

    /// @notice The 22 Morpho USDT vaults on Ethereum with more than 5,000 USDT in total deposits
    ///         (Morpho API, 2026-12-02), in the order of the candidate list (#1 to #22).
    function vaults() internal pure returns (address[] memory v) {
        v = new address[](22);
        v[0] = 0xb0c424116172B55CbB6dD3136F5989F7959e5B91; // #1  V2 Spark Blue Chip USDT Vault
        v[1] = 0xbEef047a543E45807105E51A8BBEFCc5950fcfBa; // #2  V1 Steakhouse USDT
        v[2] = 0xbeef003C68896c7D2c3c60d363e8d71a49Ab2bf9; // #3  V2 Steakhouse Prime USDT
        v[3] = 0x23f5E9c35820f4baB695Ac1F19c203cC3f8e1e11; // #4  V2 sky.money USDT Savings
        v[4] = 0xA0804346780b4c2e3bE118ac957D1DB82F9d7484; // #5  V1 Smokehouse USDT
        v[5] = 0xb48C056C5608bA2Ee4cD94AF2bF4b1F25295Bd7e; // #6  V2 Flowdesk Confidential High Yield USDT
        v[6] = 0x500aE64100D7DbDb640531085C2F5d40cDC8930D; // #7  V2 Wintermute USDT Select
        v[7] = 0x71ffB6a81786eC285D429d531Cf655107B9D878d; // #8  V2 Galaxy USDT Quality
        v[8] = 0x79FD640000F8563A866322483524a4b48f1Ed702; // #9  V1 Gauntlet USDT Frontier
        v[9] = 0xa71D08A159258553a5Ac190d60Fa919425Ff02EA; // #10 V1 Hakutora USDT
        v[10] = 0x8CB3649114051cA5119141a34C200D65dc0Faa73; // #11 V1 Gauntlet USDT Prime
        v[11] = 0x870F0BF29A25A40E7CC087cD5C53e70C11F2C8A8; // #12 V2 KPK USDT Prime
        v[12] = 0xb8274eFADB953FE9ae052D481a3FC5B6A3ceD703; // #13 V2 Uniswap USDT
        v[13] = 0xc54b4E08C1Dcc199fdd35c6b5Ab589ffD3428a8d; // #14 V1 Vault Bridge USDT
        v[14] = 0xBf29043164660C60A2a72Cd15FFe2304e87B6838; // #15 V2 Wintermute USDT Prime
        v[15] = 0xbeeff07d991C04CD640DE9F15C08ba59c4FEDEb7; // #16 V2 Steakhouse High Yield USDT
        v[16] = 0xE571B648569619566CF6ce1060C97B621CB635D3; // #17 V2 Gauntlet USDT Frontier
        v[17] = 0x2bD3A43863c07B6A01581FADa0E1614ca5DF0E3d; // #18 V2 sky.money USDT Risk Capital
        v[18] = 0xf3557AD5E984211ac8A0874A670344f2C3376471; // #19 V2 Gauntlet USDT Prime
        v[19] = 0x888883f0eDDF69Ca4BfD00Af93714Ff97F188888; // #20 V1 Hyperithm USDT Core
        v[20] = 0x85F3d81a39dF458E45d5EA20f9EB937fAafd282f; // #21 V2 UltraYield USDT Core
        v[21] = 0x2C25f6C25770fFEC5959D34B94Bf898865e5D6b1; // #22 V1 Flagship USDT
    }

    /// @dev Raw salt: deployer (20 bytes) + bytes12(uint96(SALT_VERSION)). Byte 21 is 0x00.
    function saltFor(address from, uint96 version) internal pure returns (bytes32) {
        return bytes32(abi.encodePacked(from, bytes12(version)));
    }

    function salt() internal view returns (bytes32) {
        return saltFor(deployer, SALT_VERSION);
    }

    /// @dev CreateX `_guard`, branch MsgSender + RedeployProtectionFlag.False:
    ///      keccak256(bytes32(msg.sender) ++ salt).
    function guardedSaltFor(address from, bytes32 rawSalt) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(bytes32(uint256(uint160(from))), rawSalt));
    }

    function proxyInitCode(address implementation, address initialOwner, address[] memory list)
        internal
        pure
        returns (bytes memory)
    {
        bytes memory initData = abi.encodeCall(QuicknodeEarnProxy.initialize, (initialOwner, list));
        return abi.encodePacked(type(ERC1967Proxy).creationCode, abi.encode(implementation, initData));
    }

    function deployAll() internal {
        vm.startPrank(deployer);
        impl = new QuicknodeEarnProxy(USDT, address(0), address(0));
        predicted = ICreateX(CREATEX).computeCreate3Address(guardedSaltFor(deployer, salt()));
        address got = ICreateX(CREATEX).deployCreate3(salt(), proxyInitCode(address(impl), deployer, vaults()));
        require(got == predicted, "CREATE3 address differs from the prediction");
        proxy = QuicknodeEarnProxy(got);
        proxy.setExecutor(executor);
        proxy.transferOwnership(owner);
        vm.stopPrank();
        vm.prank(owner);
        proxy.acceptOwnership();
    }

    function setUp() public virtual {
        vm.createSelectFork("ethereum", vm.envOr("USDT_FORK_BLOCK", FORK_BLOCK));
        deployAll();
    }

    // ------------------------------------------------------------------ helpers

    function usdtOf(address who) internal view returns (uint256) {
        return IUSDT(USDT).balanceOf(who);
    }

    function sharesOf(address vault, address who) internal view returns (uint256) {
        return IVault(vault).balanceOf(who);
    }

    function a1(address x) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = x;
    }

    function a2(address x, address y) internal pure returns (address[] memory r) {
        r = new address[](2);
        r[0] = x;
        r[1] = y;
    }

    function u1(uint256 x) internal pure returns (uint256[] memory r) {
        r = new uint256[](1);
        r[0] = x;
    }

    function u2(uint256 x, uint256 y) internal pure returns (uint256[] memory r) {
        r = new uint256[](2);
        r[0] = x;
        r[1] = y;
    }

    function noBurns() internal pure returns (BridgeBurn[] memory b) {
        b = new BridgeBurn[](0);
    }

    function noAddr() internal pure returns (address[] memory r) {
        r = new address[](0);
    }

    function noUint() internal pure returns (uint256[] memory r) {
        r = new uint256[](0);
    }

    /// @dev Give `who` exactly `amount` USDT and an allowance of `amount` to the proxy
    ///      (approve 0 first, as USDT requires).
    function fundAndApprove(address who, uint256 amount) internal {
        deal(USDT, who, amount);
        vm.startPrank(who);
        IUSDT(USDT).approve(address(proxy), 0);
        IUSDT(USDT).approve(address(proxy), amount);
        vm.stopPrank();
    }

    /// @dev A call from `from` that must succeed. On a revert, the test fails with the label
    ///      and the raw revert data.
    function mustCall(string memory label, address from, bytes memory data) internal returns (bytes memory ret) {
        vm.prank(from);
        bool ok;
        (ok, ret) = address(proxy).call(data);
        assertTrue(ok, string.concat(label, " reverted: ", vm.toString(ret)));
    }
}
