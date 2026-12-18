/**
 * The OrbioAdapter alone, on Robinhood Chain mainnet (4663): deploys it on ORBIO's exchange, USDG,
 * the Uniswap V3 pool of wrapped ETH and USDG, and the Spinners collection, sets its treasury, gives
 * its admin role to the admin of SpinBotGuardV2, and records it in deployments/4663.json. It then
 * prints the proposal that adds it as a venue of SpinBotGuardV2: that call is the guard's admin's
 * (script/safe.ts). It is not added to the first guard.
 *
 *   forge build                                  # once
 *   npm run deploy:orbio                         # a dry run: the plan, nothing sent
 *   npm run deploy:orbio -- --send
 *
 * Safe to run again: an OrbioAdapter the file names and whose code is this build's is kept; a step
 * already done is not sent again. Settings, from the environment or the repo's .env: RPC_URL,
 * DEPLOYER_KEY (else DEPLOYER_PRIVATE_KEY), and DEPLOYMENTS_DIR (optional: read and write the
 * deployment files there, for a rehearsal on a fork).
 */
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  createPublicClient,
  createWalletClient,
  defineChain,
  formatEther,
  http,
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
/** ORBIO on Robinhood Chain: the exchange that sells CREDIT and activates it, and the token it is paid in. */
const EXCHANGE: Address = "0x6951fFd32630b05e06F50062AEA801625A58eBC0";
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
/** The Uniswap V3 factory of the Universal Router's pools, and the fee of its pool of wrapped ETH and USDG. */
const V3_FACTORY: Address = "0x1f7d7550B1b028f7571E69A784071F0205FD2EfA";
const USDG_FEE = 100;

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

const outFile = join(
  process.env.DEPLOYMENTS_DIR?.trim() || join(ROOT, "deployments"),
  `${chainId}.json`,
);
const deployment = JSON.parse(readFileSync(outFile, "utf8")) as {
  contracts: Record<string, Address>;
  blocks: Record<string, number>;
};
const guard = deployment.contracts.SpinBotGuardV2;
const uniswap = deployment.contracts.UniswapAdapter;
const collection = deployment.contracts.Spinners;
if (!guard || !uniswap || !collection)
  throw new Error(
    "the file names no SpinBotGuardV2, UniswapAdapter or Spinners",
  );

const artifact = (file: string) => {
  const path = join(ROOT, "out", file, `${file.replace(".sol", "")}.json`);
  if (!existsSync(path))
    throw new Error(`missing ${path}: run "forge build" at the repo root`);
  const a = JSON.parse(readFileSync(path, "utf8"));
  return {
    abi: a.abi as Abi,
    bytecode: a.bytecode.object as Hex,
    deployed: a.deployedBytecode.object as Hex,
    immutables: Object.values(
      (a.deployedBytecode.immutableReferences ?? {}) as Record<
        string,
        { start: number; length: number }[]
      >,
    ).flat(),
  };
};
const O = artifact("OrbioAdapter.sol");
const U = artifact("UniswapAdapter.sol");
const G = artifact("SpinBotGuardV2.sol");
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

for (const [name, address] of [
  ["ORBIO's exchange", EXCHANGE],
  ["USDG", USDG],
  ["the V3 factory", V3_FACTORY],
  ["UniswapAdapter", uniswap],
  ["the Spinners collection", collection],
] as const)
  if (!(await client.getCode({ address })))
    throw new Error(`${name} ${address} has no code`);

const guardAdmin = (await read(guard, G.abi, "admin")) as Address;
const known = deployment.contracts.OrbioAdapter;
const code = known && (await client.getCode({ address: known }));
/** Runtime code with its immutable values zeroed: the same build has the same bytes. */
const masked = (hex: string) => {
  const bytes = Buffer.from(hex.slice(2), "hex");
  for (const { start, length } of O.immutables)
    bytes.fill(0, start, start + length);
  return bytes.toString("hex");
};
// The guard's own collection and token-bound accounts: the adapter finds a Spinner's holder as the guard does.
const [guardCollection, registry, accountImplementation, routerNow, wethNow] =
  (await Promise.all([
    read(guard, G.abi, "collection"),
    read(guard, G.abi, "registry"),
    read(guard, G.abi, "accountImplementation"),
    read(uniswap, U.abi, "router"),
    read(uniswap, U.abi, "weth"),
  ])) as Address[];
// The pool the swap goes through, in the V3 factory of the router's pools: the adapter does not check it.
const pool = (await read(
  V3_FACTORY,
  [
    {
      type: "function",
      name: "getPool",
      stateMutability: "view",
      inputs: [{ type: "address" }, { type: "address" }, { type: "uint24" }],
      outputs: [{ type: "address" }],
    },
  ] as const satisfies Abi,
  "getPool",
  [wethNow, USDG, USDG_FEE],
)) as Address;
if (/^0x0{40}$/i.test(pool))
  throw new Error(
    `no Uniswap V3 pool of wrapped ETH and USDG at the fee ${USDG_FEE}`,
  );
if (!same(guardCollection, collection))
  throw new Error(
    `SpinBotGuardV2's collection is ${guardCollection}, not the file's Spinners ${collection}`,
  );
// Kept only when it is this build, on this script's exchange, USDG, pool fee, the guard's collection and accounts, and the UniswapAdapter's router and wrapped ETH.
const kept = Boolean(
  known &&
  code &&
  code.length === O.deployed.length &&
  masked(code) === masked(O.deployed) &&
  same(await read(known, O.abi, "exchange"), EXCHANGE) &&
  same(await read(known, O.abi, "usdg"), USDG) &&
  Number(await read(known, O.abi, "usdgFee")) === USDG_FEE &&
  same(await read(known, O.abi, "collection"), collection) &&
  same(await read(known, O.abi, "registry"), registry!) &&
  same(
    await read(known, O.abi, "accountImplementation"),
    accountImplementation!,
  ) &&
  same(await read(known, O.abi, "router"), routerNow!) &&
  same(await read(known, O.abi, "weth"), wethNow!),
);
/** An adapter the file names that is replaced, and still a venue: the admin removes it. */
const replaced =
  known && !kept && (await read(guard, G.abi, "isVenue", [known]))
    ? known
    : undefined;
console.log(`chain ${chainId} via ${new URL(rpc).host}`);
console.log(
  `deployer ${deployer.address}, ${formatEther(await client.getBalance({ address: deployer.address }))} ETH`,
);
console.log(`SpinBotGuardV2 ${guard}, its admin ${guardAdmin}`);
console.log(
  `OrbioAdapter: ${kept ? `${known} (kept)` : `new (UniswapAdapter ${uniswap}, ORBIO's exchange ${EXCHANGE}, USDG ${USDG} at the V3 fee ${USDG_FEE}, the collection ${collection})`}`,
);
if (replaced)
  console.log(
    `the earlier OrbioAdapter ${replaced} is not this build or not on these contracts, and is a venue of SpinBotGuardV2: it is replaced`,
  );
if (!sending) {
  console.log(
    "A dry run: nothing sent. Add --send to deploy OrbioAdapter, set its treasury and give its admin role to the guard's admin.",
  );
  process.exit(0);
}

let adapter = known;
if (!kept) {
  const hash = await wallet.deployContract({
    abi: O.abi,
    bytecode: O.bytecode,
    args: [
      uniswap,
      EXCHANGE,
      USDG,
      USDG_FEE,
      collection,
      registry,
      accountImplementation,
      deployer.address,
    ],
  });
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success" || !receipt.contractAddress)
    throw new Error("OrbioAdapter: deploy reverted");
  adapter = receipt.contractAddress;
  deployment.contracts.OrbioAdapter = adapter;
  deployment.blocks.OrbioAdapter = Number(receipt.blockNumber);
  writeFileSync(outFile, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(
    `OrbioAdapter ${adapter} (block ${receipt.blockNumber}): ${hash}`,
  );
}
const admin = (await read(adapter!, O.abi, "admin")) as Address;
const treasury = (await read(adapter!, O.abi, "treasury")) as Address;
if (!same(treasury, TREASURY)) {
  if (!same(admin, deployer.address))
    throw new Error(
      `OrbioAdapter's treasury is ${treasury}, not ${TREASURY}, and its admin is ${admin}: that admin sets it, or this script's TREASURY changes`,
    );
  await call(adapter!, O.abi, "setTreasury", [TREASURY], "OrbioAdapter");
}
if (same(admin, deployer.address) && !same(guardAdmin, deployer.address))
  await call(adapter!, O.abi, "setAdmin", [guardAdmin], "OrbioAdapter");
if (await read(guard, G.abi, "isVenue", [adapter]))
  console.log(`done: OrbioAdapter ${adapter} is a venue of SpinBotGuardV2.`);
else if (same(guardAdmin, deployer.address))
  await call(guard, G.abi, "addVenue", [adapter], "SpinBotGuardV2");
else
  console.log(
    `\nFor the guard's admin: npm run safe -- propose robinhood SpinBotGuardV2 "addVenue(address)" ${adapter}`,
  );
if (replaced) {
  if (same(guardAdmin, deployer.address))
    await call(guard, G.abi, "removeVenue", [replaced], "SpinBotGuardV2");
  else
    console.log(
      `For the guard's admin, once the worker uses ${adapter}: npm run safe -- propose robinhood SpinBotGuardV2 "removeVenue(address)" ${replaced}`,
    );
}
await verifyAfterDeploy([outFile]);
