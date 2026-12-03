# USDT proxy fork tests

These Foundry tests run the audited `QuicknodeEarnProxy` (commit `9782b90`, no code change) with
Tether USDT as its token and no CCTP (both CCTP addresses are `0`), on an Ethereum mainnet fork.

| File | What it proves |
|---|---|
| `UsdtForkBase.sol` | Deploys the implementation `(USDT, 0, 0)` and the proxy through CreateX `deployCreate3` from a deployer EOA. Salt: deployer address + `bytes12(uint96(0x55534454))` (ASCII "USDT"). `initialize(deployer, vaults)` with all 22 vaults, then `setExecutor`, `transferOwnership`, `acceptOwnership`. |
| `UsdtProxyFork.t.sol` | Deploy facts; the implementation equals the live audited implementation byte for byte outside the 4 immutables; the USDT approve rule; every CCTP path reverts; a wrong-asset vault reverts; role guards. |
| `UsdtVaults.t.sol` | For each of the 22 vaults, at 500 and at 5,000 USDT: deposit, partial withdraw, rebalance out (1% fee in vault shares), rebalance in, exit (1% exit fee), fee sweep by the owner, fee redeem. A vault passes only if both of its tests pass. |

The deployer, owner and executor in the tests are test addresses (`makeAddr`), not real wallets.

## Setup

Run these from the repo root.

```bash
git submodule update --init lib/forge-std
```

OpenZeppelin must be exactly 5.6.1 for both packages (the audited build). `npm ci` does not work at
this commit: `package-lock.json` has no entry for `@openzeppelin/contracts-upgradeable`. Install the
two packages from their tarballs:

```bash
npm pack @openzeppelin/contracts@5.6.1 @openzeppelin/contracts-upgradeable@5.6.1 --json | grep integrity
```

Expected integrity values:

- `@openzeppelin/contracts@5.6.1`: `sha512-Ly6SlsVJ3mj+b18W3R8gNufB7dTICT105fJhodGAGgyC2oqnBAhqSiNDJ8V8DLY05cCz81GLI0CU5vNYA1EC/w==` (equal to `package-lock.json`)
- `@openzeppelin/contracts-upgradeable@5.6.1`: `sha512-n4a/vfRs114lXyUdYg7pyY8LvFKWvCDF5lEcRRAVxap8g6ZEdLqm+9tmt2zTtRHcNMxTYp9y5t6KBof4tHp7Og==`

```bash
mkdir -p node_modules/@openzeppelin/contracts node_modules/@openzeppelin/contracts-upgradeable
tar -xzf openzeppelin-contracts-5.6.1.tgz -C node_modules/@openzeppelin/contracts --strip-components=1
tar -xzf openzeppelin-contracts-upgradeable-5.6.1.tgz -C node_modules/@openzeppelin/contracts-upgradeable --strip-components=1
rm openzeppelin-contracts-5.6.1.tgz openzeppelin-contracts-upgradeable-5.6.1.tgz
```

## Run

The tests fork through the `ethereum` alias of `foundry.toml`, which reads `ETHEREUM_RPC_URL`.
With the variable unset, every test fails (none skips). Forge can print the RPC URL in a
connection error: do not paste raw output into a public place.

```bash
forge test --match-path 'test/fork/*'
```

The tests pin block `26546000` (2026-12-03). To run them at another block, set `USDT_FORK_BLOCK`.
A cap or a liquidity revert depends on the block; run the vault tests again just before a deploy.

The vault tests fail on purpose for a vault that refuses the flow. At the pinned block, 4 tests
fail at the deposit step: vault #6 (`CannotSendAssets()`, a Morpho V2 gate) and vault #22
(`AllCapsReached()`: its supply queue is empty, so it takes no deposits). Those vaults leave the deploy list.

The rebalance legs use reference vault #2 (and #3 when the vault under test is #2). If the
reference vault itself fails at a later block, every vault fails at a rebalance step; change the
reference vault before you read the results.

The vault tests run with `isolate` (inline config in `UsdtVaults.t.sol`), so each top-level call
is its own transaction, as on chain.

To get the vault results as JSON:

```bash
forge test --match-path test/fork/UsdtVaults.t.sol --json
```

Test `test_vNN_500` and `test_vNN_5000` belong to vault `#NN` of the list in `UsdtForkBase.sol`.

## Deploy gate (`script/gate.mjs`)

The gate checks a deployed implementation, with the 4 immutables masked:

- the forge build of this branch equals the audited implementation on chain (default: the live
  Ethereum USDC implementation `0x8Fa214346b389d4FE22cd4444a89924958D11807`, the audited build);
- the deployed implementation equals the forge build;
- each immutable equals its getter, and `__self` is the implementation address;
- the chain id (default 1), and optionally the token and zero CCTP addresses.

```bash
forge build --ast --force
node script/gate.mjs <implementation> --expect-token 0xdAC17F958D2ee523a2206206994597C13D831ec7 --expect-no-cctp
```

It reads the RPC URL from the env variable that `--rpc-env` names (default `ETHEREUM_RPC_URL`),
never from the command line, and it does not print RPC error details. On a local test chain,
pass `--chain-id <id>` and `--audited none`. Exit code 0 means `GATE PASS`.
