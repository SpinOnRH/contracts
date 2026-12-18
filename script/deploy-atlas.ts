/**
 * The ATLAS contracts, on Arbitrum (42161) and Robinhood Chain (4663): the account's code and the
 * factory on Arbitrum, then the guard's adapter on Robinhood Chain, then the adapter as a venue of
 * the deployed guard. Before the venue is added, everything the two chains must agree on is read
 * from both and compared: a wrong address here cannot be repaired afterwards (a Spinner's ETH
 * would go through Across to an address nobody can deploy to).
 *
 *   forge build
 *   npm run deploy:atlas                 # a dry run: the plan and the checks that need no deployment, nothing sent
 *   npm run deploy:atlas -- --send
 *
 * Safe to run again: a contract that deployments/atlas.json names and that has code is kept, and a
 * step already done is not sent again. Settings: RPC_URL (Robinhood Chain), ARBITRUM_RPC_URL (else
 * the public one), DEPLOYER_KEY (else DEPLOYER_PRIVATE_KEY): the guard's admin, and an operator on
 * Arbitrum with the senders' operator keys (SENDER_OPERATORS); ATLAS_REGISTRAR: the address of the signer service's registrar key (its
 * `/registrar`), set on the factory when given (no ATLAS address can be set before it is).
 *
 * After it: one transfer of the least amount each way, with one Spinner, before any other use.
 * A change of the guard's collection needs a new account code, factory and adapter, after the
 * accounts are emptied: an account sends home to the collection it was built with.
 */
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeDeployData,
  formatEther,
  http,
  pad,
  parseAbi,
  type Abi,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

import { ROOT, deployerKey, setting } from "./env";
import { verifyAfterDeploy } from "./verify";

const hex = (k: string) => (k.startsWith("0x") ? k : `0x${k}`) as Hex;
const same = (a: unknown, b: unknown) => String(a).toLowerCase() === String(b).toLowerCase();

/** As deploy-mainnet.ts and deploy-perps.ts. */
const TREASURY: Address = "0x6d5dc628dAf2C6608D9DE1C9Af19564D36f46Fbf";
const REGISTRY: Address = "0x000000006551c19487814612e58FE06813775758";
const ACCOUNT_V3: Address = "0x41C8f39463A868d3A88af00cd0fe7102F30E44eC";
/** Across's SpokePools and each chain's WETH (the SpokePool's wrapped native token: checked below). */
const SPOKE_HOME: Address = "0xD29C85F15DF544bA632C9E25829fd29d767d7978";
const WETH_HOME: Address = "0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73";
const SPOKE_ARB: Address = "0xe35e9842fceaCA96570B734083f4a58e8F7C5f2A";
const WETH_ARB: Address = "0x82aF49447D8a07e3bd95BD0d56f35241523fBab1";
/** On Arbitrum: USDT0 and its OFT, Uniswap's SwapRouter02 and factory, Chainlink's ETH / USD feed. */
const USDT0: Address = "0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9";
const USDT0_OFT: Address = "0x14E4A1B13bf7F943c8ff7C51fb60FA964A298D92";
const ROUTER: Address = "0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45";
const UNISWAP_FACTORY: Address = "0x1F98431c8aD98523631AE4a59f267346ea31F984";
const ETH_USD: Address = "0x639Fe6ab55C921f74e7fac1ee960C0B6293ba612";
/** The pool of WETH and USDT0 the accounts swap in: 0.05%, the deep one (2,100 WETH on 30 November). */
const POOL_FEE = 500;
/**
 * Where a deposit goes on ATLAS, from the transfer LayerZero's Value Transfer API built for the
 * builder wallet's deposit of 30 November 2026 (Arbitrum tx 0x489456a5…a28a): the endpoint id,
 * ATLAS's deposit composer, the ATLAS chain id in the compose message, and the options (200,000
 * gas to receive, 59,900,000 to compose).
 */
const ATLAS_EID = 33002;
const ATLAS_COMPOSER: Address = "0x1Dc5d76fF5e53004A9e9e4Cc2b74e45E8929C5eB";
const ATLAS_CHAIN = 33003;
const ATLAS_OPTIONS: Hex = "0x00030100110100000000000000000000000000030d4001001303000000000000000000000000000003920060";
/** A live Spinner and its token-bound account: the registry on each chain must give this address. */
const KNOWN: { id: bigint; account: Address } = { id: 12n, account: "0x0B97bE2c45d0358a1e94205AA1171CE4A748ab1B" };

const sending = process.argv.includes("--send");
const deployer = privateKeyToAccount(hex(deployerKey()));
const registrar = setting("ATLAS_REGISTRAR", "") as Address | "";
/** The senders' operator keys, lane 0 and lane 1 (the worker's OPERATOR_MNEMONIC, address indexes 0 and 1). */
const SENDER_OPERATORS: Address[] = ["0xc7c9b132dadfa7c13a6cfcfd2f7cd766f5e950e1", "0x76b6465cdac39addc1f647f4eafc0f7f92c637e1"];
const net = (id: number, name: string, rpc: string) => {
  const chain = defineChain({ id, name, nativeCurrency: { name: "ETH", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
  return {
    chain,
    pub: createPublicClient({ chain, transport: http(rpc) }),
    wallet: createWalletClient({ account: deployer, chain, transport: http(rpc) }),
  };
};
const home = net(4663, "Robinhood Chain", setting("RPC_URL"));
const arb = net(42161, "Arbitrum", setting("ARBITRUM_RPC_URL", "https://arb1.arbitrum.io/rpc"));
for (const n of [home, arb])
  if ((await n.pub.getChainId()) !== n.chain.id) throw new Error(`${n.chain.name}: the RPC is another chain's`);

const artifact = (file: string, name = file) =>
  JSON.parse(readFileSync(join(ROOT, "out", `${file}.sol`, `${name}.json`), "utf8")) as { abi: Abi; bytecode: { object: Hex } };
const A = {
  account: artifact("SpinAtlasAccount"),
  factory: artifact("SpinAtlasFactory"),
  adapter: artifact("AtlasAdapter"),
  guard: artifact("SpinBotGuard"),
};
const main = JSON.parse(readFileSync(join(ROOT, "deployments", "4663.json"), "utf8")) as { contracts: Record<string, Address> };
const GUARD = main.contracts.SpinBotGuard!;
const COLLECTION = main.contracts.Spinners!;

const FILE = join(ROOT, "deployments", "atlas.json");
const d: Record<string, Address> = existsSync(FILE) ? JSON.parse(readFileSync(FILE, "utf8")) : {};
const save = () => writeFileSync(FILE, `${JSON.stringify({ ...d, guard: GUARD, collection: COLLECTION }, null, 2)}\n`);

type Net = typeof home;
const deploy = async (n: Net, key: string, a: { abi: Abi; bytecode: { object: Hex } }, args: unknown[]): Promise<Address | undefined> => {
  const had = d[key];
  if (had && (await n.pub.getCode({ address: had }))) {
    console.log(`  ${key}: kept ${had}`);
    return had;
  }
  if (!sending) {
    const gas = await n.pub
      .estimateGas({ account: deployer.address, data: encodeDeployData({ abi: a.abi, bytecode: a.bytecode.object, args }) })
      .catch(() => undefined);
    console.log(`  ${key}: to deploy on ${n.chain.name}${gas ? ` (about ${gas} gas)` : ""}`);
    return undefined;
  }
  const hash = await n.wallet.deployContract({ abi: a.abi, bytecode: a.bytecode.object, args });
  const r = await n.pub.waitForTransactionReceipt({ hash });
  if (r.status !== "success" || !r.contractAddress) throw new Error(`${key}: deployment failed (${hash})`);
  d[key] = r.contractAddress;
  save();
  console.log(`  ${key}: deployed ${r.contractAddress} (gas ${r.gasUsed}, ${hash})`);
  return r.contractAddress;
};
const read = (n: Net, address: Address, abi: Abi, functionName: string, args: unknown[] = []) =>
  n.pub.readContract({ address, abi, functionName, args });
const call = async (n: Net, address: Address | undefined, abi: Abi, functionName: string, args: unknown[], done: () => Promise<boolean>) => {
  if (address && (await done())) return console.log(`  ${functionName}: already so`);
  if (!sending || !address) return console.log(`  ${functionName}(${args.map(String).join(", ")}): to send on ${n.chain.name}`);
  const hash = await n.wallet.writeContract({ address, abi, functionName, args, account: deployer, chain: n.chain });
  const r = await n.pub.waitForTransactionReceipt({ hash });
  if (r.status !== "success") throw new Error(`${functionName} reverted (${hash})`);
  console.log(`  ${functionName}: sent (gas ${r.gasUsed}, ${hash})`);
};
const expect = (checks: [string, unknown, unknown][]) => {
  for (const [what, got, want] of checks) {
    if (!same(got, want)) throw new Error(`${what}: ${String(got)} is not ${String(want)}`);
    console.log(`  ${what}: ${String(got)}`);
  }
};

console.log(`${sending ? "SENDING" : "dry run"} as ${deployer.address}`);
console.log(
  `  ${home.chain.name}: ${formatEther(await home.pub.getBalance({ address: deployer.address }))} ETH; ${arb.chain.name}: ${formatEther(await arb.pub.getBalance({ address: deployer.address }))} ETH`,
);
if (!same(await read(home, GUARD, A.guard.abi, "admin"), deployer.address)) throw new Error("the deployer is not the guard's admin");

console.log("0. What the contracts are built on, read from both chains");
const ext = parseAbi([
  "function wrappedNativeToken() view returns (address)",
  "function token() view returns (address)",
  "function WETH9() view returns (address)",
  "function factory() view returns (address)",
  "function getPool(address,address,uint24) view returns (address)",
  "function description() view returns (string)",
  "function decimals() view returns (uint8)",
  "function peers(uint32) view returns (bytes32)",
  "function account(address,bytes32,uint256,address,uint256) view returns (address)",
  "function balanceOf(address) view returns (uint256)",
]);
const pool = (await read(arb, UNISWAP_FACTORY, ext, "getPool", [WETH_ARB, USDT0, POOL_FEE])) as Address;
expect([
  ["Across's wrapped token on Robinhood Chain", await read(home, SPOKE_HOME, ext, "wrappedNativeToken"), WETH_HOME],
  ["Across's wrapped token on Arbitrum", await read(arb, SPOKE_ARB, ext, "wrappedNativeToken"), WETH_ARB],
  ["the OFT's token", await read(arb, USDT0_OFT, ext, "token"), USDT0],
  ["the router's WETH", await read(arb, ROUTER, ext, "WETH9"), WETH_ARB],
  ["the router's factory", await read(arb, ROUTER, ext, "factory"), UNISWAP_FACTORY],
  ["the price feed", await read(arb, ETH_USD, ext, "description"), "ETH / USD"],
  ["the price feed's decimals", await read(arb, ETH_USD, ext, "decimals"), 8],
  ["the guard's collection", await read(home, GUARD, A.guard.abi, "collection"), COLLECTION],
  [`Spinner ${KNOWN.id}'s account, by Robinhood Chain's registry`, await read(home, REGISTRY, ext, "account", [ACCOUNT_V3, pad("0x", { size: 32 }), 4663n, COLLECTION, KNOWN.id]), KNOWN.account],
  [`Spinner ${KNOWN.id}'s account, by Arbitrum's registry`, await read(arb, REGISTRY, ext, "account", [ACCOUNT_V3, pad("0x", { size: 32 }), 4663n, COLLECTION, KNOWN.id]), KNOWN.account],
]);
if (same(pool, "0x0000000000000000000000000000000000000000")) throw new Error("no Uniswap pool of WETH and USDT0 at this fee");
console.log(`  the pool: ${pool}, ${formatEther((await read(arb, WETH_ARB, ext, "balanceOf", [pool])) as bigint)} WETH`);
if (BigInt((await read(arb, USDT0_OFT, ext, "peers", [ATLAS_EID])) as Hex) === 0n) throw new Error("the OFT has no peer on ATLAS's endpoint");
if ((await home.pub.getCode({ address: KNOWN.account })) === undefined) throw new Error("the known Spinner's account has no code");

console.log("1. The account's code and the factory (Arbitrum)");
const implementation = await deploy(arb, "SpinAtlasAccount", A.account, [
  WETH_ARB, USDT0, USDT0_OFT, ROUTER, SPOKE_ARB, ETH_USD, 4663n, WETH_HOME, REGISTRY, ACCOUNT_V3, COLLECTION,
]);
const factory =
  implementation &&
  (await deploy(arb, "SpinAtlasFactory", A.factory, [implementation, ATLAS_EID, pad(ATLAS_COMPOSER, { size: 32 }), ATLAS_CHAIN, ATLAS_OPTIONS, POOL_FEE]));
if (!implementation || !factory) console.log("  (the factory and what follows need the addresses above: sent with --send)");
await call(arb, factory, A.factory.abi, "setTreasury", [TREASURY], async () => same(await read(arb, factory!, A.factory.abi, "treasury"), TREASURY));
// The deployer, and the senders' operator keys (one per lane), which send each deposit and transfer home.
for (const operator of [deployer.address, ...SENDER_OPERATORS])
  await call(arb, factory, A.factory.abi, "setOperator", [operator, true], async () =>
    Boolean(await read(arb, factory!, A.factory.abi, "isOperator", [operator])),
  );
if (registrar)
  await call(arb, factory, A.factory.abi, "setRegistrar", [registrar], async () => same(await read(arb, factory!, A.factory.abi, "registrar"), registrar));
else console.log("  setRegistrar: ATLAS_REGISTRAR is not set (no ATLAS address can be set until it is)");

console.log("2. The adapter (Robinhood Chain)");
const adapter = factory && implementation && (await deploy(home, "AtlasAdapter", A.adapter, [SPOKE_HOME, WETH_HOME, 42161n, WETH_ARB, factory, implementation, COLLECTION]));
await call(home, adapter || undefined, A.adapter.abi, "setTreasury", [TREASURY], async () => same(await read(home, adapter as Address, A.adapter.abi, "treasury"), TREASURY));

console.log("3. The two chains agree");
if (adapter && factory && implementation) {
  const checks: [string, unknown, unknown][] = [
    ["the factory's implementation", await read(arb, factory, A.factory.abi, "implementation"), implementation],
    ["the adapter's factory", await read(home, adapter, A.adapter.abi, "atlasFactory"), factory],
    ["the adapter's implementation", await read(home, adapter, A.adapter.abi, "atlasImplementation"), implementation],
    ["the adapter's destination chain", await read(home, adapter, A.adapter.abi, "accountChainId"), 42161n],
    ["the adapter's destination token", await read(home, adapter, A.adapter.abi, "accountWeth"), WETH_ARB],
    ["the account's home chain", await read(arb, implementation, A.account.abi, "homeChainId"), 4663n],
    ["the account's home token", await read(arb, implementation, A.account.abi, "homeWeth"), WETH_HOME],
    ["the account's collection", await read(arb, implementation, A.account.abi, "collection"), COLLECTION],
    ["the factory's ATLAS endpoint", await read(arb, factory, A.factory.abi, "atlasEid"), ATLAS_EID],
    ["the factory's ATLAS composer", await read(arb, factory, A.factory.abi, "atlasComposer"), pad(ATLAS_COMPOSER, { size: 32 })],
    ["the factory's ATLAS options", await read(arb, factory, A.factory.abi, "atlasOptions"), ATLAS_OPTIONS],
  ];
  for (const id of [1n, 11n, KNOWN.id, 7777n])
    checks.push([`Spinner ${id}'s account on Arbitrum, by the adapter and by the factory`, await read(home, adapter, A.adapter.abi, "atlasAccountOf", [id]), await read(arb, factory, A.factory.abi, "accountOf", [id])]);
  expect(checks);
  // A trade's gas refund must cost less than the least amount a `home` unwraps (the adapter's own rule).
  const refund = (await read(home, GUARD, A.guard.abi, "maxGasRefund")) as bigint;
  const least = (await read(home, adapter, A.adapter.abi, "minUnwrap")) as bigint;
  if (least <= refund) throw new Error(`the adapter's minUnwrap (${least}) is not above the guard's maxGasRefund (${refund})`);
  console.log(`  the least unwrap ${formatEther(least)} ETH is above the guard's largest gas refund ${formatEther(refund)} ETH`);
} else console.log("  (after the deployments)");

console.log("4. The adapter as a venue of the guard");
await call(home, adapter ? GUARD : undefined, A.guard.abi, "addVenue", [adapter], async () => Boolean(await read(home, GUARD, A.guard.abi, "isVenue", [adapter])));
if (sending) save();
console.log(sending ? `done: ${FILE}` : "nothing sent (add --send)");
if (sending) await verifyAfterDeploy([FILE]);
