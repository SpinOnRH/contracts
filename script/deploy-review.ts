/**
 * The deployments that follow the December 2026 review, on Robinhood Chain mainnet (4663):
 *
 *   1. the creator vault's implementation, set on SpinnerCreatorVaults;
 *   2. UniswapAdapter, UpAdapter, FoboAdapter, LongAdapter and PairLaunchAdapter;
 *   3. CallputAdapter (with the new UniswapAdapter), HyperliquidAdapter and AtlasAdapter, each with
 *      the settings of the adapter it replaces;
 *   4. SpinBotGuardV2, with the deployed guard as its predecessor and the deployed guard's
 *      settings, its operators, the co-signer, the guardian, and every adapter as a venue;
 *   5. the new adapters as venues of the deployed guard too (the earlier ones stay until --retire);
 *   6. SpinPositions and its venues' adapters.
 *
 * Nothing here changes a holder's account. The contracts on HyperEVM and Arbitrum stay.
 *
 *   forge build                                  # once
 *   npm run deploy:review                        # a dry run: the plan, nothing sent
 *   npm run deploy:review -- --send
 *   npm run deploy:review -- --send --retire     # once the worker and app use the new adapters:
 *                                                # the earlier ones are venues of the deployed guard no longer
 *
 * Safe to run again: a contract that deployments/ names and whose code is this build's is kept,
 * and a setting already in place is not sent again. An earlier version goes to `replaced` in its
 * file. A call that needs a contract's admin is sent when the deployer is the admin; when the
 * admin is another address (the Safe), the script prints the proposal to make (script/safe.ts)
 * and goes on. Afterwards `npm run safe -- move` gives the new contracts' roles to the Safe.
 *
 * Settings, from the environment or the repo's .env:
 *   RPC_URL            Robinhood Chain mainnet, or a fork of it
 *   DEPLOYMENTS_DIR    optional: read and write the deployment files there (a rehearsal on a fork
 *                      works on a copy of deployments/)
 *   DEPLOYER_KEY       the deploying key (else DEPLOYER_PRIVATE_KEY)
 *   COSIGNER_ADDRESS   the address that signs each trade of the new guard with the operator
 *                      (the zero address: no second signature)
 *   GUARDIAN_ADDRESS   optional: the address that can pause the new guard and remove from it
 *   HYPEREVM_RPC_URL, ARBITRUM_RPC_URL   each else the public one: read only (the least transfer home)
 *   HYPERLIQUID_MIN_TRANSFER, ATLAS_MIN_TRANSFER   optional: each adapter's least transfer out
 *                      (default: the least that still covers a transfer home, see below)
 *   ONLY               optional, comma-separated steps to run: vault, adapters, guard, positions
 */
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeAbiParameters,
  formatEther,
  getAddress,
  http,
  isAddress,
  isAddressEqual,
  keccak256,
  parseAbi,
  parseAbiParameters,
  toFunctionSignature,
  zeroAddress,
  type Abi,
  type AbiFunction,
  type Address,
  type Hex,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";

import { ROOT, deployerKey, setting } from "./env";
import { verifyAfterDeploy } from "./verify";
import { deployPositions, type PositionsDeployment } from "./positions";

const hex = (k: string) => (k.startsWith("0x") ? k : `0x${k}`) as Hex;
const same = (a: unknown, b: unknown) => String(a).toLowerCase() === String(b).toLowerCase();

/** As deploy-mainnet.ts. */
const TREASURY: Address = "0x6d5dc628dAf2C6608D9DE1C9Af19564D36f46Fbf";
const M = {
  registry: "0x000000006551c19487814612e58FE06813775758",
  accountV3: "0x41C8f39463A868d3A88af00cd0fe7102F30E44eC",
  ponsFactory: "0x7eD598BcEf8bd9Edd8C97A195C6d13f40801EC7e",
  ponsHook: "0xE5e702641Ea86F4ae6cC3cDaeD2B886f976Be044",
  ponsEscrow: "0xd3AFEB2a57f70eF218Aa82451c51B2fb0416Ac9e",
  torchFactory: "0x7891eA889899928aFE637e4Cca8106188427776a",
  torchRouter: "0x340278A0eF7c7e83418771504871619453bd0fA6",
  upRouter: "0xf5198743240fAC98db71868F34c70139b1eb0474",
  upFactory: "0xFA5429AEBa338BEa2BFcc1b9a889862Ee395bc28",
  upClRouter: "0xC062b870E813fcA720f1e002c234369Ab3aB9415",
  universalRouter: "0x8876789976dEcBfCbBbe364623C63652db8C0904",
  permit2: "0x000000000022D473030F116dDEE9F6B43aC78BA3",
  weth: "0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73",
  dopplerAirlock: "0xeb7C034704eF8Dcd2D32324c1545f62fB4aD0862",
  foboHook: "0x0Af57F62982D03066ef917AcAd87F771c06528Ec",
  dopplerInitializer: "0x4e3468951D49f2EEa976eD0D6e75fFCb44a9a544",
} as const satisfies Record<string, Address>;
const DOPPLER_HOOKS: Address[] = ["0x6f02324d20CC679d0E585290CAa6b16baCbC0F77"];

/** As deploy-callput.ts. */
const CALLPUT = {
  positionManager: "0x426a6b482893557E58cF38de635fEbB30Fd6a3C3",
  settleManager: "0xd328D581f3Fb1Ca86D28D573bA1f17409e5112EF",
  controller: "0x0D240c1EbEeE7F74B40d6611326f5df98AB00e1B",
  ethUsd: "0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9",
  usdgUsd: "0x61B7e5650328764B076A108EFF5fa7282a1B9aD2",
} as const satisfies Record<string, Address>;
const CALLPUT_ASSETS: { name: string; index: number; token: Address }[] = [
  { name: "BTC", index: 1, token: "0x080084D6A1e9b6657EDc8DBa071BAa9D15Fcc500" },
  { name: "ETH", index: 2, token: "0x84D4ef4062E00F78B0Ea5aaC06D7D08Ab1258B02" },
];
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const USDG_FEE = 100;
const HOME_MAX_SLIPPAGE_BPS = 200;
const HOME_MAX_FEED_AGE = 25 * 3600;
/** Routes.uniswap(false, USDG_FEE, 0, 0, 0, 0, 0, 0): the route the bots buy and sell USDG through. */
const USDG_ROUTE = keccak256(
  encodeAbiParameters(parseAbiParameters("string, bool, uint24, int24, address, address, uint24, int24, address"), [
    "spin.route.uniswap", false, USDG_FEE, 0, zeroAddress, zeroAddress, 0, 0, zeroAddress,
  ]),
);
/** As deploy-perps.ts and deploy-atlas.ts. */
const SPOKE_HOME: Address = "0xD29C85F15DF544bA632C9E25829fd29d767d7978";
const USDC_PERPS: Address = "0xb88339CB7199b77E23DB6E890353E22632Ba630f";
const WETH_ARB: Address = "0x82aF49447D8a07e3bd95BD0d56f35241523fBab1";

// --- Settings -----------------------------------------------------------------------------------

const sending = process.argv.includes("--send");
const retire = process.argv.includes("--retire");
const only = setting("ONLY", "").split(",").map((s) => s.trim()).filter(Boolean);
const STEPS = ["vault", "adapters", "guard", "positions"];
for (const s of only) if (!STEPS.includes(s)) throw new Error(`ONLY: no step "${s}" (${STEPS.join(", ")})`);
const step = (s: string) => !only.length || only.includes(s);

const rpc = setting("RPC_URL");
const deployer = privateKeyToAccount(hex(deployerKey()));
const chainId = await createPublicClient({ transport: http(rpc) }).getChainId();
if (chainId !== 4663) throw new Error(`chain ${chainId}: this script is for Robinhood Chain mainnet (4663), or a fork of it`);
const chain = defineChain({ id: chainId, name: "Robinhood Chain", nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
const client = createPublicClient({ chain, transport: http(rpc) });
const wallet = createWalletClient({ account: deployer, chain, transport: http(rpc) });
const remote = (name: string, fallback: string) => createPublicClient({ transport: http(setting(name, fallback)) });

const address = (name: string, fallback?: string): Address | undefined => {
  const v = setting(name, fallback ?? "");
  if (!v) return undefined;
  if (!isAddress(v)) throw new Error(`${name} is not an address`);
  return getAddress(v);
};
const cosigner = address("COSIGNER_ADDRESS");
const guardian = address("GUARDIAN_ADDRESS");

// --- Files --------------------------------------------------------------------------------------

type Main = { contracts: Record<string, Address>; blocks: Record<string, number>; operators?: Address[]; replaced?: Record<string, Address[]> };
type Flat = Record<string, unknown> & { replaced?: Address[] };
const DIR = setting("DEPLOYMENTS_DIR", join(ROOT, "deployments"));
const file = (name: string) => join(DIR, name);
const readFile = <T>(name: string): T => JSON.parse(readFileSync(file(name), "utf8")) as T;
const writeJson = (name: string, value: unknown) => writeFileSync(file(name), `${JSON.stringify(value, null, 2)}\n`);
const main = readFile<Main>("4663.json");
const perps = readFile<Flat>("perps.json");
const atlas = readFile<Flat>("atlas.json");
const positionsFile = "positions-4663.json";
type PositionsFile = Partial<PositionsDeployment> & { operator?: Address; replaced?: { spinPositions?: Address; adapters?: Record<string, Address> }[] } & Record<string, unknown>;
let positions: PositionsFile = existsSync(file(positionsFile)) ? readFile<PositionsFile>(positionsFile) : {};

// --- Artifacts and calls ------------------------------------------------------------------------

type Artifact = { abi: Abi; bytecode: Hex; runtime: Hex; immutables: { start: number; length: number }[] };
const artifact = (source: string, name = source): Artifact => {
  const path = join(ROOT, "out", `${source}.sol`, `${name}.json`);
  if (!existsSync(path)) throw new Error(`missing ${path}: run "forge build" at the repo root`);
  const a = JSON.parse(readFileSync(path, "utf8"));
  return {
    abi: a.abi as Abi,
    bytecode: a.bytecode.object as Hex,
    runtime: a.deployedBytecode.object as Hex,
    immutables: Object.values((a.deployedBytecode.immutableReferences ?? {}) as Record<string, { start: number; length: number }[]>).flat(),
  };
};

/** Runtime code with its immutables blanked and its metadata hash cut off: the same for two deployments of one build. */
const logic = (code: Hex, immutables: Artifact["immutables"]) => {
  const bytes = Buffer.from(code.slice(2), "hex");
  for (const { start, length } of immutables) bytes.fill(0, Math.min(start, bytes.length), Math.min(start + length, bytes.length));
  const metadata = bytes.length >= 2 ? bytes.readUInt16BE(bytes.length - 2) + 2 : 0;
  return bytes.subarray(0, metadata <= bytes.length ? bytes.length - metadata : bytes.length).toString("hex");
};
const hasCode = async (a?: Address) => {
  const code = a && (await client.getCode({ address: a }));
  return code && code !== "0x" ? code : undefined;
};
/** Whether the contract at `a` is this build of `art`. */
const current = async (a: Address | undefined, art: Artifact) => {
  const code = await hasCode(a);
  return Boolean(code && logic(code, art.immutables) === logic(art.runtime, art.immutables));
};

const read = (a: Address, abi: Abi, functionName: string, args: unknown[] = []) =>
  client.readContract({ address: a, abi, functionName, args }) as Promise<unknown>;
const deployNew = async (label: string, art: Artifact, args: unknown[]) => {
  const hash = await wallet.deployContract({ abi: art.abi, bytecode: art.bytecode, args });
  const r = await client.waitForTransactionReceipt({ hash });
  if (r.status !== "success" || !r.contractAddress) throw new Error(`${label}: the deployment failed (${hash})`);
  const size = ((await client.getCode({ address: r.contractAddress })) ?? "0x").length / 2 - 1;
  console.log(`  ${label}: deployed ${r.contractAddress} (${size} bytes, gas ${r.gasUsed})`);
  return { address: r.contractAddress, block: Number(r.blockNumber) };
};

/** A contract of deployments/4663.json: kept when it is this build, else deployed, and the earlier one recorded as replaced. */
const replaceMain = async (key: string, art: Artifact, args: () => unknown[] | undefined): Promise<Address | undefined> => {
  const known = main.contracts[key];
  if (await current(known, art)) {
    console.log(`  ${key}: kept ${known}`);
    return known;
  }
  const a = args();
  if (!sending || !a) {
    console.log(`  ${key}: to deploy${known ? ` (replaces ${known})` : ""}${a ? "" : ", after the contracts it is built on"}`);
    return undefined;
  }
  const made = await deployNew(key, art, a);
  if (known && (await hasCode(known))) main.replaced = { ...main.replaced, [key]: [...(main.replaced?.[key] ?? []), known] };
  main.contracts[key] = made.address;
  main.blocks[key] = made.block;
  writeJson("4663.json", main);
  return made.address;
};

const proposals: string[] = [];
const shown = (v: unknown): string => (Array.isArray(v) ? JSON.stringify(v.map(shown)) : String(v));
/**
 * A call that needs `target`'s admin, unless `done` says it is in place: sent when the deployer is
 * the admin; else printed as the proposal for the admin (the Safe) to make.
 */
const adminCall = async (label: string, target: Address | undefined, abi: Abi, functionName: string, args: unknown[], done: () => Promise<boolean>) => {
  const text = `${label}.${functionName}(${args.map(shown).join(", ")})`;
  if (!target || args.some((a) => a === undefined)) return console.log(`  ${text}: after the deployments`);
  if (await done()) return console.log(`  ${text}: already so`);
  const admin = (await read(target, abi, "admin")) as Address;
  if (!isAddressEqual(admin, deployer.address)) {
    const fn = abi.find((x): x is AbiFunction => x.type === "function" && x.name === functionName && x.inputs.length === args.length)!;
    const line = `npm run safe -- propose robinhood ${target} "${toFunctionSignature(fn)}" ${args.map((a) => (Array.isArray(a) ? `'${shown(a)}'` : shown(a))).join(" ")}`;
    proposals.push(line);
    return console.log(`  ${text}: for the admin ${admin} to send`);
  }
  if (!sending) return console.log(`  ${text}: to send`);
  const hash = await wallet.writeContract({ address: target, abi, functionName, args, chain, account: deployer });
  if ((await client.waitForTransactionReceipt({ hash })).status !== "success") throw new Error(`${text} reverted (${hash})`);
  console.log(`  ${text}: sent`);
};

// --- The run ------------------------------------------------------------------------------------

const A = {
  guard: artifact("SpinBotGuard"),
  guardV2: artifact("SpinBotGuardV2"),
  vaults: artifact("SpinnerCreatorVaults"),
  vault: artifact("SpinnerCreatorVaults", "SpinnerCreatorVault"),
  uniswap: artifact("UniswapAdapter"),
  up: artifact("UpAdapter"),
  fobo: artifact("FoboAdapter"),
  long: artifact("LongAdapter"),
  pair: artifact("PairLaunchAdapter"),
  callput: artifact("CallputAdapter"),
  hyperliquid: artifact("HyperliquidAdapter"),
  atlas: artifact("AtlasAdapter"),
  positions: artifact("SpinPositions"),
};
const need = (key: string) => {
  const a = main.contracts[key];
  if (!a) throw new Error(`deployments/4663.json names no ${key}`);
  return a;
};
const GUARD = need("SpinBotGuard");
const COLLECTION = need("Spinners");
const HOOK_LIST = need("HookList");
const VAULTS = need("SpinnerCreatorVaults");

console.log(`${sending ? "SENDING" : "dry run"} on chain ${chainId} via ${new URL(rpc).host}; files in ${DIR}`);
console.log(`deployer ${deployer.address}, ${formatEther(await client.getBalance({ address: deployer.address }))} ETH`);
console.log(`the deployed guard ${GUARD} (admin ${String(await read(GUARD, A.guard.abi, "admin"))}), the collection ${COLLECTION}`);
if (!same(await read(GUARD, A.guard.abi, "collection"), COLLECTION)) throw new Error("the deployed guard's collection is not the file's");

if (step("vault")) {
  console.log("\n1. The creator vault's implementation");
  const vault = await replaceMain("SpinnerCreatorVault", A.vault, () => [VAULTS, M.torchRouter, M.torchFactory, M.ponsFactory, M.ponsEscrow]);
  await adminCall("SpinnerCreatorVaults", vault && VAULTS, A.vaults.abi, "setImplementation", [vault], async () => same(await read(VAULTS, A.vaults.abi, "implementation"), vault));
}

/** The new adapters: name, address (when deployed) and the earlier addresses that the deployed guard may still list. */
const fresh: { name: string; address?: Address; earlier: Address[] }[] = [];
const treasuryOf = async (label: string, a: Address | undefined, abi: Abi) =>
  adminCall(label, a, abi, "setTreasury", [TREASURY], async () => same(await read(a!, abi, "treasury"), TREASURY));

if (step("adapters") || step("guard")) {
  console.log("\n2. The adapters that trade through the Universal Router, and UP's");
  const uniswap = await replaceMain("UniswapAdapter", A.uniswap, () => [M.universalRouter, M.permit2, M.weth, M.ponsFactory, M.ponsHook, deployer.address, HOOK_LIST]);
  const fobo = await replaceMain("FoboAdapter", A.fobo, () => [M.universalRouter, M.permit2, M.weth, M.foboHook, HOOK_LIST]);
  const long = await replaceMain("LongAdapter", A.long, () => [M.universalRouter, M.permit2, M.weth, M.dopplerAirlock, M.dopplerInitializer, HOOK_LIST, DOPPLER_HOOKS]);
  const pair = await replaceMain("PairLaunchAdapter", A.pair, () => [M.universalRouter, M.permit2, M.weth, M.ponsFactory, M.ponsHook, M.torchFactory, 3000, 60, HOOK_LIST]);
  for (const [name, a, abi] of [["UniswapAdapter", uniswap, A.uniswap.abi], ["FoboAdapter", fobo, A.fobo.abi], ["LongAdapter", long, A.long.abi], ["PairLaunchAdapter", pair, A.pair.abi]] as const) {
    await treasuryOf(name, a, abi);
    if (a && !same(await read(a, abi, "hookList"), HOOK_LIST)) throw new Error(`${name} reads another HookList`);
    fresh.push({ name, address: a, earlier: main.replaced?.[name] ?? [] });
  }
  // UP's own routers, and no hook list: a buy through two concentrated pools sweeps the middle token (the review's N-01).
  const up = await replaceMain("UpAdapter", A.up, () => [M.upRouter, M.upFactory, M.upClRouter, M.weth]);
  await treasuryOf("UpAdapter", up, A.up.abi);
  fresh.push({ name: "UpAdapter", address: up, earlier: main.replaced?.UpAdapter ?? [] });

  console.log("\n3. CallputAdapter, HyperliquidAdapter and AtlasAdapter");
  const claims = need("CallputClaims");
  const oldCallput = main.contracts.CallputAdapter;
  if (oldCallput && !(await current(oldCallput, A.callput)) && !same(await read(oldCallput, A.callput.abi, "route"), USDG_ROUTE))
    throw new Error("the deployed CallputAdapter's route is not the one this script sets");
  const callput = await replaceMain("CallputAdapter", A.callput, () =>
    uniswap && [CALLPUT.positionManager, CALLPUT.settleManager, CALLPUT.controller, USDG, claims, uniswap, USDG_ROUTE, USDG_FEE, CALLPUT.ethUsd, CALLPUT.usdgUsd, HOME_MAX_SLIPPAGE_BPS, HOME_MAX_FEED_AGE],
  );
  await treasuryOf("CallputAdapter", callput, A.callput.abi);
  for (const asset of CALLPUT_ASSETS)
    await adminCall("CallputAdapter", callput, A.callput.abi, "setAsset", [asset.index, asset.token], async () => same(await read(callput!, A.callput.abi, "optionToken", [asset.index]), asset.token));
  if (callput && !same(await read(callput, A.callput.abi, "swapper"), uniswap)) throw new Error("CallputAdapter sells through another UniswapAdapter: deploy it again");
  fresh.push({ name: "CallputAdapter", address: callput, earlier: main.replaced?.CallputAdapter ?? [] });

  /**
   * An adapter of a flat file (perps.json, atlas.json): kept when it is this build; else deployed with
   * the relay settings of the one it replaces. Its least transfer out is at least what still covers the
   * least transfer home after the largest relay fee, so no balance that went out is too small to come back.
   */
  const replaceFlat = async (o: {
    fileName: string;
    data: Flat;
    key: string;
    earlierKey?: string;
    art: Artifact;
    args: unknown[];
    accountOf: string;
    homeMinimum: () => Promise<bigint>;
    minTransferSetting: string;
    step: bigint;
  }) => {
    const known = (o.data[o.key] ?? (o.earlierKey ? o.data[o.earlierKey] : undefined)) as Address | undefined;
    let a = known;
    if (await current(known, o.art)) console.log(`  ${o.key}: kept ${known}`);
    else if (!sending) {
      console.log(`  ${o.key}: to deploy${known ? ` (replaces ${known})` : ""}`);
      a = undefined;
    } else {
      const made = await deployNew(o.key, o.art, o.args);
      a = made.address;
      if (known) o.data.replaced = [...(o.data.replaced ?? []), known];
      if (o.earlierKey) delete o.data[o.earlierKey];
      o.data[o.key] = a;
      writeJson(o.fileName, o.data);
    }
    const earlier = (o.data.replaced ?? []).filter((x) => !same(x, a));
    const from = !a || same(a, known) ? earlier.at(-1) : known;
    await treasuryOf(o.key, a, o.art.abi);
    if (a && from) {
      const settings = async (x: Address) => [await read(x, o.art.abi, "relayFeeBps"), await read(x, o.art.abi, "relayFeeFlat"), await read(x, o.art.abi, "minTransfer")] as [number, bigint, bigint];
      const [bps, flat, earlierMin] = await settings(from);
      const home = await o.homeMinimum();
      // The least `out` with out - (out * bps / 10,000 + flat) >= home, up to the next `step`.
      const covers = ((home + flat) * 10_000n + (10_000n - BigInt(bps)) - 1n) / (10_000n - BigInt(bps));
      const wanted = setting(o.minTransferSetting, "");
      const min = wanted ? BigInt(wanted) : [earlierMin, ((covers + o.step - 1n) / o.step) * o.step].reduce((x, y) => (x > y ? x : y));
      console.log(`  ${o.key}: the least transfer home is ${home}, the largest relay fee ${bps} bps and ${flat}; the least transfer out was ${earlierMin}, and ${covers} covers a way home`);
      await adminCall(o.key, a, o.art.abi, "setRelayFee", [bps, flat, min], async () => {
        const [b, f, m] = await settings(a!);
        return b === bps && f === flat && m === min;
      });
      for (const id of [1n, 11n, 7777n])
        if (!same(await read(a, o.art.abi, o.accountOf, [id]), await read(from, o.art.abi, o.accountOf, [id]))) throw new Error(`${o.key}: Spinner ${id}'s account is not the earlier adapter's`);
      console.log(`  ${o.key}: each Spinner's account on the other chain is the earlier adapter's`);
    }
    return { address: a, earlier: [...new Set([...(o.data.replaced ?? [])])].filter((x) => !same(x, a)), from };
  };

  const minAbi = parseAbi(["function minTransfer() view returns (uint64)"]);
  const hyperliquid = await replaceFlat({
    fileName: "perps.json",
    data: perps,
    key: "HyperliquidAdapter",
    earlierKey: "PerpsAdapter",
    art: A.hyperliquid,
    args: [SPOKE_HOME, USDG, perps.SpinPerpsInbox, 999n, USDC_PERPS, perps.SpinPerpsFactory, perps.SpinPerpsAccount, USDG_ROUTE, COLLECTION],
    accountOf: "perpsAccountOf",
    homeMinimum: async () => BigInt(await remote("HYPEREVM_RPC_URL", "https://rpc.hyperliquid.xyz/evm").readContract({ address: perps.SpinPerpsFactory as Address, abi: minAbi, functionName: "minTransfer" })),
    minTransferSetting: "HYPERLIQUID_MIN_TRANSFER",
    step: 100_000n,
  });
  if (hyperliquid.address && !same(await read(hyperliquid.address, A.hyperliquid.abi, "route"), USDG_ROUTE)) throw new Error("HyperliquidAdapter's route is not the USDG route");
  fresh.push({ name: "HyperliquidAdapter", address: hyperliquid.address, earlier: hyperliquid.earlier });

  const atlasAdapter = await replaceFlat({
    fileName: "atlas.json",
    data: atlas,
    key: "AtlasAdapter",
    art: A.atlas,
    args: [SPOKE_HOME, M.weth, 42161n, WETH_ARB, atlas.SpinAtlasFactory, atlas.SpinAtlasAccount, COLLECTION],
    accountOf: "atlasAccountOf",
    homeMinimum: async () => BigInt(await remote("ARBITRUM_RPC_URL", "https://arb1.arbitrum.io/rpc").readContract({ address: atlas.SpinAtlasFactory as Address, abi: minAbi, functionName: "minTransfer" })),
    minTransferSetting: "ATLAS_MIN_TRANSFER",
    step: 10n ** 14n,
  });
  if (atlasAdapter.address && atlasAdapter.from) {
    const least = (await read(atlasAdapter.from, A.atlas.abi, "minUnwrap")) as bigint;
    await adminCall("AtlasAdapter", atlasAdapter.address, A.atlas.abi, "setMinUnwrap", [least], async () => (await read(atlasAdapter.address!, A.atlas.abi, "minUnwrap")) === least);
    const refund = (await read(GUARD, A.guard.abi, "maxGasRefund")) as bigint;
    if (least <= refund) throw new Error(`AtlasAdapter's minUnwrap (${least}) is not above the guard's maxGasRefund (${refund})`);
  }
  fresh.push({ name: "AtlasAdapter", address: atlasAdapter.address, earlier: atlasAdapter.earlier });
}

if (step("guard")) {
  console.log("\n4. SpinBotGuardV2");
  if (!cosigner) throw new Error("set COSIGNER_ADDRESS: the address that signs each trade with the operator (the zero address for no second signature)");
  const g = async (name: string) => read(GUARD, A.guard.abi, name);
  const live = {
    treasury: (await g("treasury")) as Address,
    feeBps: (await g("feeBps")) as number,
    maxGasPrice: (await g("maxGasPrice")) as bigint,
    maxGasRefund: (await g("maxGasRefund")) as bigint,
    gasOverhead: (await g("gasOverhead")) as number,
    batchGasOverhead: (await g("batchGasOverhead")) as number,
    tradeGasLimit: (await g("tradeGasLimit")) as bigint,
  };
  console.log(`  the deployed guard's settings: treasury ${live.treasury}, fee ${live.feeBps} bps, gas price at most ${live.maxGasPrice}, refund at most ${live.maxGasRefund}, overhead ${live.gasOverhead} and ${live.batchGasOverhead}, trade gas limit ${live.tradeGasLimit}`);
  let v2 = (await hasCode(main.contracts.SpinBotGuardV2)) ? main.contracts.SpinBotGuardV2 : undefined;
  if (v2) console.log(`  SpinBotGuardV2: kept ${v2}`);
  else if (!sending) console.log("  SpinBotGuardV2: to deploy (admin: the deployer; predecessor: the deployed guard)");
  else {
    const made = await deployNew("SpinBotGuardV2", A.guardV2, [M.registry, M.accountV3, COLLECTION, deployer.address, live.treasury, live.feeBps, live.maxGasPrice, live.maxGasRefund, live.gasOverhead, live.batchGasOverhead, GUARD]);
    v2 = main.contracts.SpinBotGuardV2 = made.address;
    main.blocks.SpinBotGuardV2 = made.block;
    writeJson("4663.json", main);
  }
  const abi = A.guardV2.abi;
  if (v2) {
    for (const [name, want] of [["predecessor", GUARD], ["collection", COLLECTION], ["registry", M.registry], ["accountImplementation", M.accountV3]] as const)
      if (!same(await read(v2, abi, name), want)) throw new Error(`SpinBotGuardV2's ${name} is not ${want}`);
  }
  await adminCall("SpinBotGuardV2", v2, abi, "setCosigner", [cosigner], async () => same(await read(v2!, abi, "cosigner"), cosigner));
  if (guardian) await adminCall("SpinBotGuardV2", v2, abi, "setGuardian", [guardian], async () => same(await read(v2!, abi, "guardian"), guardian));
  else console.log("  setGuardian: GUARDIAN_ADDRESS is not set (the admin alone can pause)");
  await adminCall("SpinBotGuardV2", v2, abi, "setTradeGasLimit", [live.tradeGasLimit], async () => (await read(v2!, abi, "tradeGasLimit")) === live.tradeGasLimit);
  for (const operator of main.operators ?? []) {
    if (!(await read(GUARD, A.guard.abi, "isOperator", [operator]))) throw new Error(`${operator} is no operator of the deployed guard`);
    await adminCall("SpinBotGuardV2", v2, abi, "setOperator", [operator, true], async () => Boolean(await read(v2!, abi, "isOperator", [operator])));
  }
  const kept = ["PonsAdapter", "PonsLaunchAdapter", "TorchLaunchAdapter"].map((name) => ({ name, address: need(name) as Address | undefined }));
  for (const venue of [...kept, ...fresh])
    await adminCall(`SpinBotGuardV2 (${venue.name})`, venue.address && v2, abi, "addVenue", [venue.address], async () => Boolean(await read(v2!, abi, "isVenue", [venue.address])));

  console.log("\n5. The new adapters as venues of the deployed guard");
  for (const venue of fresh) {
    await adminCall(`SpinBotGuard (${venue.name})`, venue.address && GUARD, A.guard.abi, "addVenue", [venue.address], async () => Boolean(await read(GUARD, A.guard.abi, "isVenue", [venue.address])));
    for (const old of venue.earlier) {
      if (!(await read(GUARD, A.guard.abi, "isVenue", [old]))) continue;
      if (retire) await adminCall(`SpinBotGuard (earlier ${venue.name})`, GUARD, A.guard.abi, "removeVenue", [old], async () => false);
      else console.log(`  ${old} (earlier ${venue.name}) is still a venue: run again with --retire once the worker and app use the new one`);
    }
  }
}

if (step("positions")) {
  console.log("\n6. SpinPositions and its venues");
  const operator = positions.operator;
  if (!operator) throw new Error(`deployments/${positionsFile} names no operator`);
  const isCurrent = await current(positions.spinPositions, A.positions);
  if (isCurrent) console.log(`  SpinPositions: kept ${positions.spinPositions}`);
  else if (!sending) console.log(`  SpinPositions and its ${Object.keys(positions.adapters ?? {}).length} venues' adapters: to deploy${positions.spinPositions ? ` (replaces ${positions.spinPositions})` : ""}`);
  if (sending) {
    if (!isCurrent && positions.spinPositions) {
      // The earlier factory and its adapters go to the record; the new ones start from nothing.
      positions = { ...positions, replaced: [...(positions.replaced ?? []), { spinPositions: positions.spinPositions, adapters: positions.adapters }], spinPositions: undefined, adapters: {}, blocks: {} };
      writeJson(positionsFile, positions);
    }
    const d = await deployPositions(client, wallet, {
      collection: COLLECTION,
      treasury: TREASURY,
      feeTo: need("FeeSplitter"),
      operator,
      existing: positions,
      save: (made) => {
        positions = { ...positions, ...made };
        writeJson(positionsFile, positions);
      },
      log: (l) => console.log(`  ${l}`),
    });
    positions = { ...positions, ...d };
    writeJson(positionsFile, positions);
  }
}

console.log("\nThe addresses");
for (const key of ["SpinBotGuardV2", "SpinnerCreatorVault", "UniswapAdapter", "UpAdapter", "FoboAdapter", "LongAdapter", "PairLaunchAdapter", "CallputAdapter"]) console.log(`  ${key.padEnd(20)} ${main.contracts[key] ?? "-"}`);
console.log(`  ${"HyperliquidAdapter".padEnd(20)} ${String(perps.HyperliquidAdapter ?? "-")}`);
console.log(`  ${"AtlasAdapter".padEnd(20)} ${String(atlas.AtlasAdapter ?? "-")}`);
console.log(`  ${"SpinPositions".padEnd(20)} ${positions.spinPositions ?? "-"}`);
for (const [name, a] of Object.entries(positions.adapters ?? {})) console.log(`    ${name.padEnd(18)} ${a}`);
if (proposals.length) {
  console.log("\nFor the admin (the Safe): one proposal each, then execute");
  for (const p of proposals) console.log(`  ${p}`);
}
console.log(sending ? "\ndone. Next: `npm run safe -- move` gives the new contracts' roles to the Safe." : "\nnothing sent (add --send)");
if (sending) await verifyAfterDeploy([DIR]);
