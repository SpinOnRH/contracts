# Spin Contracts

The Solidity contracts of [Spin](https://spin.trading), with their tests and deploy scripts. They are deployed on Robinhood
Chain mainnet (chain 4663) and testnet (chain 46630).

## Contents

| Path              | What it holds                                                                                                                                                                                  |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `src/collection/` | `Spinners`, the ERC721-C collection. Each token has its own token-bound account (ERC-6551).                                                                                                    |
| `src/bots/`       | `SpinBotGuard`, which trades for a Spinner's account through approved venue adapters (`adapters/`); `Routes`, the route ids; `HookList`, the allowed Uniswap V4 hooks; `SpinnerCreatorVaults`. |
| `src/positions/`  | `SpinPositions` and `SpinPosition`, a Spinner's USDG position, and the venue adapters it can hold (`adapters/`).                                                                               |
| `src/fees/`       | `FeeSplitter`, which splits the protocol's fees between the burn wallet and the treasury.                                                                                                      |
| `src/testnet/`    | `TestPons`, a small bonding curve for the test network.                                                                                                                                        |
| `test/`           | Unit tests. `test/integration/` holds the fork tests, which run against mainnet.                                                                                                               |
| `script/`         | Deploy and admin scripts (TypeScript, run with `tsx`).                                                                                                                                         |
| `deployments/`    | The deployed addresses, one file per chain. The deploy scripts read and update them.                                                                                                           |

## Requirements

- [Foundry](https://getfoundry.sh) 1.8 or later (`forge`)
- Node.js 24 or later

## Setup

```sh
npm ci           # tsx, viem and TypeScript, for the scripts
npm run setup    # clones the pinned Solidity libraries into lib/ (see foundry.toml)
forge build
```

`lib/` is not committed. `npm run setup` clones each library at a fixed version. Run it again after
a version changes in `package.json`.

The testnet deploy also needs Tokenbound's contracts:

```sh
npm run setup:tokenbound
```

## Tests

```sh
npm run test:unit    # unit tests only: no RPC needed
npm test             # unit tests and fork tests
```

The fork tests in `test/integration/` run only when `RPC_URL` is set, and are skipped when it is
not. `RPC_URL` must be a Robinhood Chain mainnet **archive** node.

**Forge loads `.env` by itself.** If `.env` sets `RPC_URL`, `npm test` runs the fork tests. A fork
test reads chain state one storage slot at a time, so one run can make thousands of paid RPC calls.
Use `npm run test:unit` for usual work.

If your RPC provider refuses forge's `anvil_nodeInfo` probe (Alchemy returns HTTP 400),
`npm run rpc-shim` starts a local proxy that answers it. The proxy forwards everything else to
`RPC_URL_UPSTREAM`, else to `RPC_URL` from `.env`.

TypeScript check for the scripts:

```sh
npm run typecheck
```

## Settings (`.env`)

The scripts read each setting from the environment first, then from `.env` at the repo root
(`script/env.ts`). A value in the environment overrides the file:

```sh
RPC_URL=https://rpc.testnet.chain.robinhood.com DEPLOYER_KEY=0x… npm run deploy:testnet
```

`.env` is in `.gitignore`. **Do not commit it**: it holds private keys.

| Setting                                                                   | Used by                                           | What it is                                                                                                               |
| ------------------------------------------------------------------------- | ------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------ |
| `RPC_URL`                                                                 | all scripts, fork tests                           | The chain's RPC. Mainnet scripts and fork tests need mainnet. Testnet scripts default to Robinhood's public testnet RPC. |
| `DEPLOYER_KEY`                                                            | all deploy scripts                                | The deploying key. It becomes the admin of what it deploys.                                                              |
| `DEPLOYER_PRIVATE_KEY`                                                    | `deploy:mainnet`, `deploy:fobo`, `deploy:callput` | Used when `DEPLOYER_KEY` is not set.                                                                                     |
| `ARBITRUM_RPC_URL`, `HYPEREVM_RPC_URL`                                    | `safe`, `verify`, deploy scripts                  | Arbitrum and HyperEVM RPCs (default: the public ones).                                                                   |
| `NO_VERIFY`                                                               | deploy scripts                                    | Optional: `1` skips the source verification after a deploy.                                                              |
| `ETHERSCAN_API_KEY`                                                       | `forge verify-contract`                           | Optional: an Etherscan V2 key. The scripts verify on Sourcify and do not read it.                                        |
| `WHITELIST_SIGNER_KEY`                                                    | `deploy:mainnet`, `sign:whitelist`                | The whitelist signer. Its address is set on the collection.                                                              |
| `WHITELIST_SUPPLY`, `DEV_MINT`                                            | `deploy:mainnet`                                  | Optional: whitelist mints in all (default 100), dev mint (default 50).                                                   |
| `OPERATOR_MNEMONIC`, `SEND_LANES`                                         | deploy scripts (`script/operators.ts`)            | The senders' keys. Index 0 and up are the guard's operators.                                                             |
| `OPERATOR_ADDRESSES`, `OPERATOR_ADDRESS`, `OPERATOR_PRIVATE_KEY`          | deploy scripts (`script/operators.ts`)            | Other ways to name the operators when there is no mnemonic.                                                              |
| `OPERATOR_FLOAT_ETH`                                                      | deploy scripts                                    | ETH each operator is topped up to (default 0.01).                                                                        |
| `POSITIONS_OPERATOR_INDEX`, `POSITIONS_OPERATOR_ADDRESS`                  | `deploy:mainnet`, `deploy:positions`              | The positions' operator: the mnemonic at this index (default 100), or an address.                                        |
| `SPINNERS_ADDRESS`, `TREASURY_ADDRESS`, `FEE_SPLITTER`, `POSITION_VENUES` | `deploy:positions`                                | The collection, the treasury, the optional fee receiver and the venues to deploy.                                        |
| `SIGN_RPC_URL`                                                            | `sign:whitelist`                                  | Optional: an RPC for signing only (default `RPC_URL`).                                                                   |
| `BASE_URI`                                                                | `deploy:testnet`                                  | Optional: the test collection's metadata base URI (default empty; the owner can set it later).                           |
| `DEPLOYMENT_FILE`                                                         | testnet scripts                                   | Optional: the deployment file (default `deployments/<chainId>.json`).                                                    |

Mainnet and testnet use the same names. The testnet scripts stop on mainnet (chain 4663), and the
positions and FOBO scripts stop on all other chains.

## Deploying

The mainnet scripts (`deploy:mainnet`, `deploy:positions`, `deploy:fobo`, `deploy:callput`) print their plan and send
nothing unless you add `-- --send`. **The testnet scripts send at once.** Each script is safe to run
again: it keeps what `deployments/` lists and what has code, and it does not send a setting that is
already in place.

```sh
forge build                                  # first: the scripts read out/

npm run deploy:mainnet                       # dry run
npm run deploy:mainnet -- --send
npm run deploy:positions -- --send           # the USDG positions only
npm run deploy:fobo -- --send                # the FoboAdapter only

npm run deploy:testnet                       # testnet, sends: also deploys Tokenbound and TestPons
npm run setup:testnet-spin                   # testnet, sends: a test $SPIN and mint prices
npm run sign:whitelist -- <spinners address> <list.csv> [out.json]
```

After a deploy, the scripts print the addresses to copy into the app's and the worker's settings.

### Source verification

Every deployed contract's source is verified on [Sourcify](https://sourcify.dev), which Robinhood
Chain's Blockscout and the other explorers read. Each deploy script verifies what it deployed after a
deploy that sends (`script/verify.ts`; a failure is printed and does not stop the deploy). To check or
verify all that `deployments/` names:

```sh
npm run verify -- --check                    # each contract's state on each chain
npm run verify                               # verify what is not yet (from this checkout's source)
```

A contract is verified from the source and the optimizer settings of this checkout's build. A
replaced version that is not verified yet is listed and left: verify it from a checkout of the
commit it was deployed from (`git worktree add`, then `forge verify-contract <address>
<path>:<Name> --chain <id> --verifier sourcify --compilation-profile <profile>`).

## BooksAdapter

`script/deploy-books.ts` (`npm run deploy:books`) deploys BooksAdapter for one Trader Book factory
on Robinhood Chain, sets its treasury, and gives its admin role to the admin of SpinBotGuardV2. It
then prints the proposal that adds the adapter as a venue of SpinBotGuardV2 (`script/safe.ts`); it
is not added to the first guard. `bash script/deploy-books-rehearse.sh` runs the whole of it on a
local fork with keys of its own.

The adapter's suite, `test/integration/BooksAdapterFork.t.sol`, runs through SpinBotGuardV2 at a
pinned block: its RPC must serve that block's state.

## The deployments after the December 2026 review

`script/deploy-review.ts` deploys, on Robinhood Chain: the creator vault's implementation; UniswapAdapter,
FoboAdapter, LongAdapter, PairLaunchAdapter, CallputAdapter, HyperliquidAdapter and AtlasAdapter;
SpinBotGuardV2 with the deployed guard as its predecessor, and each adapter as its venue; and
SpinPositions with its venues' adapters. The new adapters are venues of the deployed guard too; the
earlier ones stay until `--retire`. A contract whose code is this build's is kept, and an earlier
version goes to `replaced` in its file.

```sh
COSIGNER_ADDRESS=0x… npm run deploy:review                # dry run
COSIGNER_ADDRESS=0x… npm run deploy:review -- --send
npm run deploy:review -- --send --retire                  # once the worker and app use the new adapters
npm run safe -- move --send                               # the new contracts' roles to the Safe

bash script/deploy-review-rehearse.sh                     # all of it on a local fork, with keys of its own
```

A call that needs a contract's admin is sent when the deployer is the admin. When the admin is the
Safe, the script prints the proposal to make. The rehearsal deploys on a fork, runs the script a
second time (nothing may be sent), moves a live Spinner's account to the new guard as its holder
does, and trades through both guards with the new adapters (`script/deploy-review-check.ts`).

## The admin Safe

`script/safe.ts` makes one Safe (SafeL2 1.4.1) at the same address on Robinhood Chain, Arbitrum and
HyperEVM, and gives it the admin and owner roles that the deployer holds. Its owners are the deployer
and a second signer, whose key `signer` makes in the macOS keychain. A transaction of the Safe needs
both signatures, in two steps: `propose` signs with the second signer and writes a file, and
`execute` reads the file, signs with the deployer's key and sends.

```sh
npm run safe -- signer                       # once: the second signer's key
npm run safe -- roles                        # who holds each role, on the three chains
npm run safe -- create                       # dry run; with --send, deploys the Safe on each chain
npm run safe -- move                         # dry run; with --send, gives each role to the Safe

npm run safe -- propose robinhood SpinBotGuard "setPaused(bool)" true
npm run safe -- execute safe-tx.local/<file>.json            # dry run
npm run safe -- execute safe-tx.local/<file>.json --send

bash script/safe-rehearse.sh                 # all of it on local forks, with its checks
```

`create` sends one empty transaction with both signatures on each chain, and `move` gives a role only
to a Safe that has executed it. Keep a copy of the second signer's key in a second place: with two
owners and a threshold of two, the Safe needs both keys.
