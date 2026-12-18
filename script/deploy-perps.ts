/**
 * The perps contracts, on Robinhood Chain (4663) and HyperEVM (999): the inbox, then the account's
 * code and the factory on HyperEVM, then the guard's adapter, then the adapter as a venue of the
 * deployed guard. Before the venue is added, the adapter's address for a Spinner's perps account is
 * compared with the factory's own, read from HyperEVM.
 *
 *   forge build
 *   npm run deploy:perps                 # a dry run: the plan, nothing sent
 *   npm run deploy:perps -- --send
 *
 * A new account code, factory and adapter beside an inbox that stays: keep only "SpinPerpsInbox" in
 * deployments/perps.json and name the earlier adapter under "retired" (it is removed from the guard).
 *
 * Safe to run again: a contract that deployments/perps.json names and that has code is kept, and a
 * step already done is not sent again. Settings: RPC_URL (Robinhood Chain), HYPEREVM_RPC_URL (else
 * the public one), DEPLOYER_KEY (else DEPLOYER_PRIVATE_KEY): the guard's admin, and the first
 * operator on HyperEVM.
 */
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeAbiParameters,
  formatEther,
  http,
  keccak256,
  parseAbiParameters,
  type Abi,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

import { ROOT, deployerKey, setting } from "./env";
import { verifyAfterDeploy } from "./verify";

const hex = (k: string) => (k.startsWith("0x") ? k : `0x${k}`) as Hex;
const same = (a: unknown, b: unknown) => String(a).toLowerCase() === String(b).toLowerCase();

/** As deploy-mainnet.ts. */
const TREASURY: Address = "0x6d5dc628dAf2C6608D9DE1C9Af19564D36f46Fbf";
const REGISTRY: Address = "0x000000006551c19487814612e58FE06813775758";
const ACCOUNT_V3: Address = "0x41C8f39463A868d3A88af00cd0fe7102F30E44eC";
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
/** Across's SpokePools (its suggested-fees API names them), Circle's USDC and CoreDepositWallet on HyperEVM. */
const SPOKE_HOME: Address = "0xD29C85F15DF544bA632C9E25829fd29d767d7978";
const SPOKE_PERPS: Address = "0x35E63eA3eb0fb7A3bc543C71FB66412e1F6B0E04";
const USDC_PERPS: Address = "0xb88339CB7199b77E23DB6E890353E22632Ba630f";
const CORE_DEPOSIT_WALLET: Address = "0x6B9E773128f453f5c2C60935Ee2DE2CBc5390A24";
/** The builder whose fee each account approves: 0.1% (100 tenths of a basis point). */
const BUILDER: Address = "0x01cDf3f5E76E72EAC2b634535c281Ae680696B26";
const BUILDER_FEE_RATE = 100n;
/** The route the bot buys and sells USDG through: Uniswap V3's WETH / USDG pool of 0.01% (Routes.uniswap). */
const ROUTE = keccak256(
  encodeAbiParameters(
    parseAbiParameters("string, bool, uint24, int24, address, address, uint24, int24, address"),
    ["spin.route.uniswap", false, 100, 0, "0x0000000000000000000000000000000000000000", "0x0000000000000000000000000000000000000000", 0, 0, "0x0000000000000000000000000000000000000000"],
  ),
);

const sending = process.argv.includes("--send");
const deployer = privateKeyToAccount(hex(deployerKey()));
const net = (id: number, name: string, symbol: string, rpc: string) => {
  const chain = defineChain({ id, name, nativeCurrency: { name: symbol, symbol, decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
  return {
    chain,
    pub: createPublicClient({ chain, transport: http(rpc) }),
    wallet: createWalletClient({ account: deployer, chain, transport: http(rpc) }),
  };
};
const home = net(4663, "Robinhood Chain", "ETH", setting("RPC_URL"));
const perps = net(999, "HyperEVM", "HYPE", setting("HYPEREVM_RPC_URL", "https://rpc.hyperliquid.xyz/evm"));
for (const n of [home, perps])
  if ((await n.pub.getChainId()) !== n.chain.id) throw new Error(`${n.chain.name}: the RPC is another chain's`);

const artifact = (file: string, name = file) =>
  JSON.parse(readFileSync(join(ROOT, "out", `${file}.sol`, `${name}.json`), "utf8")) as { abi: Abi; bytecode: { object: Hex } };
const A = {
  inbox: artifact("SpinPerpsInbox"),
  account: artifact("SpinPerpsAccount"),
  factory: artifact("SpinPerpsFactory"),
  adapter: artifact("HyperliquidAdapter"),
  guard: artifact("SpinBotGuard"),
};
const main = JSON.parse(readFileSync(join(ROOT, "deployments", "4663.json"), "utf8")) as { contracts: Record<string, Address> };
const GUARD = main.contracts.SpinBotGuard!;
const COLLECTION = main.contracts.Spinners!;

const FILE = join(ROOT, "deployments", "perps.json");
const d: Record<string, Address | Hex | Address[]> = existsSync(FILE) ? JSON.parse(readFileSync(FILE, "utf8")) : {};
const save = () => writeFileSync(FILE, `${JSON.stringify({ ...d, route: ROUTE, guard: GUARD, collection: COLLECTION }, null, 2)}\n`);

type Net = typeof home;
const deploy = async (n: Net, key: string, a: { abi: Abi; bytecode: { object: Hex } }, args: unknown[]): Promise<Address | undefined> => {
  const had = d[key] as Address | undefined;
  if (had && (await n.pub.getCode({ address: had }))) {
    console.log(`  ${key}: kept ${had}`);
    return had;
  }
  if (!sending) {
    const gas = await n.pub.estimateGas({ account: deployer.address, data: (await import("viem")).encodeDeployData({ abi: a.abi, bytecode: a.bytecode.object, args }) }).catch(() => undefined);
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

console.log(`${sending ? "SENDING" : "dry run"} as ${deployer.address}`);
console.log(`  ${home.chain.name}: ${formatEther(await home.pub.getBalance({ address: deployer.address }))} ETH; ${perps.chain.name}: ${formatEther(await perps.pub.getBalance({ address: deployer.address }))} HYPE`);
if (!same(await read(home, GUARD, A.guard.abi, "admin"), deployer.address)) throw new Error("the deployer is not the guard's admin");

console.log("1. The inbox (Robinhood Chain)");
const inbox = await deploy(home, "SpinPerpsInbox", A.inbox, [SPOKE_HOME, USDG, REGISTRY, ACCOUNT_V3, COLLECTION]);
await call(home, inbox, A.inbox.abi, "setTreasury", [TREASURY], async () => same(await read(home, inbox!, A.inbox.abi, "treasury"), TREASURY));

console.log("2. The account's code and the factory (HyperEVM)");
const implementation = inbox && (await deploy(perps, "SpinPerpsAccount", A.account, [USDC_PERPS, CORE_DEPOSIT_WALLET, SPOKE_PERPS, 4663n, USDG, inbox]));
const factory = implementation && (await deploy(perps, "SpinPerpsFactory", A.factory, [implementation]));
if (!inbox || !implementation || !factory) console.log("  (the account's code, the factory and what follows need the addresses above: sent with --send)");
await call(perps, factory, A.factory.abi, "setTreasury", [TREASURY], async () => same(await read(perps, factory!, A.factory.abi, "treasury"), TREASURY));
await call(perps, factory, A.factory.abi, "setOperator", [deployer.address, true], async () => Boolean(await read(perps, factory!, A.factory.abi, "isOperator", [deployer.address])));
await call(perps, factory, A.factory.abi, "setBuilder", [BUILDER, BUILDER_FEE_RATE], async () => same(await read(perps, factory!, A.factory.abi, "builder"), BUILDER));

console.log("3. The adapter (Robinhood Chain)");
const adapter = factory && inbox && implementation && (await deploy(home, "HyperliquidAdapter", A.adapter, [SPOKE_HOME, USDG, inbox, 999n, USDC_PERPS, factory, implementation, ROUTE, COLLECTION]));
await call(home, adapter || undefined, A.adapter.abi, "setTreasury", [TREASURY], async () => same(await read(home, adapter as Address, A.adapter.abi, "treasury"), TREASURY));

console.log("4. The two chains agree");
if (adapter && factory && implementation && inbox) {
  const checks: [string, unknown, unknown][] = [
    ["the factory's implementation", await read(perps, factory, A.factory.abi, "implementation"), implementation],
    ["the account's home inbox", await read(perps, implementation, A.account.abi, "homeInbox"), inbox],
    ["the account's home token", await read(perps, implementation, A.account.abi, "homeToken"), USDG],
    ["the account's home chain", await read(perps, implementation, A.account.abi, "homeChainId"), 4663n],
    ["the inbox's collection", await read(home, inbox, A.inbox.abi, "collection"), COLLECTION],
    ["the adapter's route", await read(home, adapter, A.adapter.abi, "route"), ROUTE],
  ];
  for (const id of [1n, 11n, 7777n])
    checks.push([`Spinner ${id}'s perps account, by the adapter and by the factory`, await read(home, adapter, A.adapter.abi, "perpsAccountOf", [id]), await read(perps, factory, A.factory.abi, "accountOf", [id])]);
  for (const [what, got, want] of checks) {
    if (!same(got, want)) throw new Error(`${what}: ${String(got)} is not ${String(want)}`);
    console.log(`  ${what}: ${String(got)}`);
  }
} else console.log("  (after the deployments)");

console.log("5. The adapter as a venue of the guard");
await call(home, adapter ? GUARD : undefined, A.guard.abi, "addVenue", [adapter], async () => Boolean(await read(home, GUARD, A.guard.abi, "isVenue", [adapter])));
// An earlier adapter (deployments/perps.json "retired") is a venue no longer.
for (const old of (d.retired as Address[] | undefined) ?? [])
  await call(home, adapter ? GUARD : undefined, A.guard.abi, "removeVenue", [old], async () => !(await read(home, GUARD, A.guard.abi, "isVenue", [old])));
if (sending) save();
console.log(sending ? `done: ${FILE}` : "nothing sent (add --send)");
if (sending) await verifyAfterDeploy([FILE]);
