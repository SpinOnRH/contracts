/**
 * Live options through Callput, on Robinhood Chain mainnet: deploys CallputClaims and
 * CallputAdapter, sets their treasury, sets the adapter's assets (BTC and ETH, each with Callput's
 * option token), adds the adapter as a venue on the deployed guard, and records both in
 * deployments/4663.json. Nothing else is read or sent.
 *
 *   forge build                                    # once
 *   npm run deploy:callput                         # a dry run: the plan, nothing sent
 *   npm run deploy:callput -- --send
 *
 * Safe to run again: a contract the file names and that has code is kept; a step already done is
 * not sent again. Settings, as deploy-mainnet.ts: RPC_URL, and DEPLOYER_KEY (else
 * DEPLOYER_PRIVATE_KEY), from the environment or the repo's .env: the guard's admin.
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

import { ROOT, setting, deployerKey } from "./env";
import { verifyAfterDeploy } from "./verify";

const hex = (k: string) => (k.startsWith("0x") ? k : `0x${k}`) as Hex;

/** As deploy-mainnet.ts. */
const TREASURY: Address = "0x6d5dc628dAf2C6608D9DE1C9Af19564D36f46Fbf";
/** Callput on Robinhood Chain (its docs, and the hand test of 28 November 2026). */
const POSITION_MANAGER: Address = "0x426a6b482893557E58cF38de635fEbB30Fd6a3C3";
const SETTLE_MANAGER: Address = "0xd328D581f3Fb1Ca86D28D573bA1f17409e5112EF";
const CONTROLLER: Address = "0x0D240c1EbEeE7F74B40d6611326f5df98AB00e1B";
/** Each asset's index at Callput and its option token. */
const ASSETS: { name: string; index: number; token: Address }[] = [
  {
    name: "BTC",
    index: 1,
    token: "0x080084D6A1e9b6657EDc8DBa071BAa9D15Fcc500",
  },
  {
    name: "ETH",
    index: 2,
    token: "0x84D4ef4062E00F78B0Ea5aaC06D7D08Ab1258B02",
  },
];
/** The dollar token, and the fee tier of its Uniswap V3 pool against ETH: the route the bots buy and sell it through. */
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const USDG_FEE = 100;
/** Chainlink's ETH / USD and USDG / USD feeds, for the floor of a home's sale; the floor's first settings (the admin's to change). */
const ETH_USD: Address = "0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9";
const USDG_USD: Address = "0x61B7e5650328764B076A108EFF5fa7282a1B9aD2";
const HOME_MAX_SLIPPAGE_BPS = 200;
const HOME_MAX_FEED_AGE = 25 * 3600;
const ZERO: Address = "0x0000000000000000000000000000000000000000";
/** Routes.uniswap(false, USDG_FEE, 0, 0, 0, 0, 0, 0). */
const ROUTE = keccak256(
  encodeAbiParameters(
    parseAbiParameters(
      "string, bool, uint24, int24, address, address, uint24, int24, address",
    ),
    ["spin.route.uniswap", false, USDG_FEE, 0, ZERO, ZERO, 0, 0, ZERO],
  ),
);

const sending = process.argv.includes("--send");
const rpc = setting("RPC_URL");
const deployer = privateKeyToAccount(hex(deployerKey()));
const probe = createPublicClient({ transport: http(rpc) });
const chainId = await probe.getChainId();
if (chainId !== 4663)
  throw new Error(
    `chain ${chainId}: this script is for Robinhood Chain mainnet (4663) or a fork of it`,
  );
const chain = defineChain({
  id: chainId,
  name: "Robinhood Chain",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: [rpc] } },
});
const client = createPublicClient({ chain, transport: http(rpc) });
const wallet = createWalletClient({
  account: deployer,
  chain,
  transport: http(rpc),
});

const outFile = join(ROOT, "deployments", `${chainId}.json`);
const deployment = JSON.parse(readFileSync(outFile, "utf8")) as {
  contracts: Record<string, Address>;
  blocks: Record<string, number>;
};
const guard = deployment.contracts.SpinBotGuard;
const uniswap = deployment.contracts.UniswapAdapter;
if (!guard || !uniswap)
  throw new Error("the file names no SpinBotGuard or UniswapAdapter");

const artifact = (file: string) => {
  const path = join(ROOT, "out", file, `${file.replace(".sol", "")}.json`);
  if (!existsSync(path))
    throw new Error(`missing ${path}: run "forge build" at the repo root`);
  const a = JSON.parse(readFileSync(path, "utf8"));
  return { abi: a.abi as Abi, bytecode: a.bytecode.object as Hex };
};
const A = artifact("CallputAdapter.sol");
const C = artifact("CallputClaims.sol");
const G = artifact("SpinBotGuard.sol");
const read = (
  address: Address,
  abi: Abi,
  functionName: string,
  args: unknown[] = [],
) =>
  client.readContract({ address, abi, functionName, args }) as Promise<unknown>;
const call = async (
  address: Address,
  abi: Abi,
  functionName: string,
  args: unknown[],
  label: string,
) => {
  const hash = await wallet.writeContract({
    address,
    abi,
    functionName,
    args,
    chain,
    account: deployer,
  });
  if ((await client.waitForTransactionReceipt({ hash })).status !== "success")
    throw new Error(`${label}.${functionName} reverted`);
  console.log(
    `  ${label}.${functionName}(${args.map(String).join(", ")}): ${hash}`,
  );
};
const same = (a: unknown, b: string) =>
  String(a).toLowerCase() === b.toLowerCase();
const deploy = async (name: string, a: typeof A, args: unknown[]) => {
  const hash = await wallet.deployContract({
    abi: a.abi,
    bytecode: a.bytecode,
    args,
  });
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success" || !receipt.contractAddress)
    throw new Error(`${name}: deploy reverted`);
  deployment.contracts[name] = receipt.contractAddress;
  deployment.blocks[name] = Number(receipt.blockNumber);
  writeFileSync(outFile, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(
    `${name} ${receipt.contractAddress} (block ${receipt.blockNumber}): ${hash}`,
  );
  return receipt.contractAddress;
};
const keptAt = async (name: string) => {
  const known = deployment.contracts[name];
  return known && (await client.getCode({ address: known }))
    ? known
    : undefined;
};

const admin = (await read(guard, G.abi, "admin")) as Address;
console.log(`chain ${chainId} via ${new URL(rpc).host}`);
console.log(
  `deployer ${deployer.address}, ${formatEther(await client.getBalance({ address: deployer.address }))} ETH; the guard's admin ${admin}`,
);
if (!same(admin, deployer.address))
  throw new Error(
    "the deployer is not the guard's admin: it cannot add a venue",
  );
// The route must be the one the bots already buy and sell the dollar token through: the perps adapter's.
const perpsFile = join(ROOT, "deployments", "perps.json");
const perps = existsSync(perpsFile)
  ? (JSON.parse(readFileSync(perpsFile, "utf8")) as {
      HyperliquidAdapter?: Address | { address?: Address };
      /** The adapter's name until its second version. */
      PerpsAdapter?: Address | { address?: Address };
    })
  : undefined;
const hyperliquid = perps?.HyperliquidAdapter ?? perps?.PerpsAdapter;
const perpsAdapter =
  typeof hyperliquid === "string" ? hyperliquid : hyperliquid?.address;
if (perpsAdapter) {
  const theirs = (await read(
    perpsAdapter,
    [
      {
        type: "function",
        name: "route",
        stateMutability: "view",
        inputs: [],
        outputs: [{ type: "bytes32" }],
      },
    ],
    "route",
  )) as Hex;
  console.log(
    `the dollar token's route ${ROUTE}: ${same(theirs, ROUTE) ? "the same as HyperliquidAdapter's" : `NOT HyperliquidAdapter's (${theirs})`}`,
  );
  if (!same(theirs, ROUTE))
    throw new Error("the route is not the one the perps adapter uses");
} else
  console.log(
    `the dollar token's route ${ROUTE} (no HyperliquidAdapter to compare with)`,
  );

let claims = await keptAt("CallputClaims");
let adapter = await keptAt("CallputAdapter");
console.log(`guard ${guard}, UniswapAdapter ${uniswap}`);
console.log(`CallputClaims: ${claims ? `${claims} (kept)` : "new"}`);
console.log(
  `CallputAdapter: ${adapter ? `${adapter} (kept)` : `new (position manager ${POSITION_MANAGER}, settle manager ${SETTLE_MANAGER}, controller ${CONTROLLER}, USDG, the claims, the UniswapAdapter, the route, fee ${USDG_FEE})`}`,
);
console.log(
  `assets: ${ASSETS.map((a) => `${a.name} ${a.index} ${a.token}`).join("; ")}`,
);
if (!sending) {
  console.log(
    "A dry run: nothing sent. Add --send to deploy both, set their treasury and the assets, and add the adapter as a venue.",
  );
  process.exit(0);
}

claims ??= await deploy("CallputClaims", C, []);
adapter ??= await deploy("CallputAdapter", A, [
  POSITION_MANAGER,
  SETTLE_MANAGER,
  CONTROLLER,
  USDG,
  claims,
  uniswap,
  ROUTE,
  USDG_FEE,
  ETH_USD,
  USDG_USD,
  HOME_MAX_SLIPPAGE_BPS,
  HOME_MAX_FEED_AGE,
]);
if (!same(await read(claims, C.abi, "treasury"), TREASURY))
  await call(claims, C.abi, "setTreasury", [TREASURY], "CallputClaims");
if (!same(await read(adapter, A.abi, "treasury"), TREASURY))
  await call(adapter, A.abi, "setTreasury", [TREASURY], "CallputAdapter");
for (const a of ASSETS)
  if (!same(await read(adapter, A.abi, "optionToken", [a.index]), a.token))
    await call(
      adapter,
      A.abi,
      "setAsset",
      [a.index, a.token],
      "CallputAdapter",
    );
if (!(await read(guard, G.abi, "isVenue", [adapter])))
  await call(guard, G.abi, "addVenue", [adapter], "SpinBotGuard");
console.log(
  `done: CallputAdapter ${adapter} is a venue. Set it in the app's network settings (apps/worker/src/network.ts, options.adapter).`,
);
await verifyAfterDeploy([outFile]);
