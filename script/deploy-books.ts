/**
 * The BooksAdapter alone, on Robinhood Chain mainnet (4663): deploys it for one Trader Book
 * factory, sets its treasury, gives its admin role to the admin of SpinBotGuardV2, and records it
 * in deployments/4663.json. It then prints the proposal that adds it as a venue of SpinBotGuardV2:
 * that call is the guard's admin's (script/safe.ts). It is not added to the first guard.
 *
 *   forge build                                  # once
 *   npm run deploy:books                         # a dry run: the plan, nothing sent
 *   npm run deploy:books -- --send
 *
 * Safe to run again: a BooksAdapter the file names and whose code is this build's is kept; a step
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
const WETH: Address = "0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73";
/** The Trader Book factory whose Books the adapter trades. */
const BOOKS_FACTORY: Address = "0xa2f8a664ff3cB5c6117fD7005Ac243DB86B4c01f";
/** Uniswap on Robinhood Chain: the V3 factory of the Universal Router's pools, and the V4 pool manager. */
const V3_FACTORY: Address = "0x1f7d7550B1b028f7571E69A784071F0205FD2EfA";
const POOL_MANAGER: Address = "0x8366a39CC670B4001A1121B8F6A443A643e40951";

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
if (!guard || !uniswap)
  throw new Error("the file names no SpinBotGuardV2 or UniswapAdapter");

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
const B = artifact("BooksAdapter.sol");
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

/** The values the adapter is built on, read from the chain: each must be what this script names. */
const books = [
  {
    type: "function",
    name: "weth",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "address" }],
  },
  {
    type: "function",
    name: "pad",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "address" }],
  },
  {
    type: "function",
    name: "settler",
    stateMutability: "view",
    inputs: [],
    outputs: [{ type: "address" }],
  },
] as const satisfies Abi;
const [factoryWeth, pad, settler] = await Promise.all([
  read(BOOKS_FACTORY, books, "weth"),
  read(BOOKS_FACTORY, books, "pad"),
  read(BOOKS_FACTORY, books, "settler"),
]);
if (!same(factoryWeth, WETH))
  throw new Error(`the factory's wrapped ETH is ${String(factoryWeth)}`);
for (const [name, address] of [
  ["the V3 factory", V3_FACTORY],
  ["the V4 pool manager", POOL_MANAGER],
  ["UniswapAdapter", uniswap],
] as const)
  if (!(await client.getCode({ address })))
    throw new Error(`${name} ${address} has no code`);

const guardAdmin = (await read(guard, G.abi, "admin")) as Address;
const known = deployment.contracts.BooksAdapter;
const code = known && (await client.getCode({ address: known }));
/** Runtime code with its immutable values zeroed: the same build has the same bytes. */
const masked = (hex: string) => {
  const bytes = Buffer.from(hex.slice(2), "hex");
  for (const { start, length } of B.immutables)
    bytes.fill(0, start, start + length);
  return bytes.toString("hex");
};
// Kept only when it is this build, on this script's factory, UniswapAdapter, V3 factory and pool manager.
const kept = Boolean(
  known &&
  code &&
  code.length === B.deployed.length &&
  masked(code) === masked(B.deployed) &&
  same(await read(known, B.abi, "factory"), BOOKS_FACTORY) &&
  same(await read(known, B.abi, "uniswap"), uniswap) &&
  same(await read(known, B.abi, "v3Factory"), V3_FACTORY) &&
  same(await read(known, B.abi, "poolManager"), POOL_MANAGER),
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
  `the Books factory ${BOOKS_FACTORY}: pad ${String(pad)}, settler ${String(settler)}`,
);
console.log(
  `BooksAdapter: ${kept ? `${known} (kept)` : `new (the factory, UniswapAdapter ${uniswap}, the V3 factory ${V3_FACTORY}, the V4 pool manager ${POOL_MANAGER})`}`,
);
if (replaced)
  console.log(
    `the earlier BooksAdapter ${replaced} is not this build or not on these contracts, and is a venue of SpinBotGuardV2: it is replaced`,
  );
if (!sending) {
  console.log(
    "A dry run: nothing sent. Add --send to deploy BooksAdapter, set its treasury and give its admin role to the guard's admin.",
  );
  process.exit(0);
}

let adapter = known;
if (!kept) {
  const hash = await wallet.deployContract({
    abi: B.abi,
    bytecode: B.bytecode,
    args: [BOOKS_FACTORY, uniswap, V3_FACTORY, POOL_MANAGER, deployer.address],
  });
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success" || !receipt.contractAddress)
    throw new Error("BooksAdapter: deploy reverted");
  adapter = receipt.contractAddress;
  deployment.contracts.BooksAdapter = adapter;
  deployment.blocks.BooksAdapter = Number(receipt.blockNumber);
  writeFileSync(outFile, `${JSON.stringify(deployment, null, 2)}\n`);
  console.log(
    `BooksAdapter ${adapter} (block ${receipt.blockNumber}): ${hash}`,
  );
}
const admin = (await read(adapter!, B.abi, "admin")) as Address;
const treasury = (await read(adapter!, B.abi, "treasury")) as Address;
if (!same(treasury, TREASURY)) {
  if (!same(admin, deployer.address))
    throw new Error(
      `BooksAdapter's treasury is ${treasury}, not ${TREASURY}, and its admin is ${admin}: that admin sets it, or this script's TREASURY changes`,
    );
  await call(adapter!, B.abi, "setTreasury", [TREASURY], "BooksAdapter");
}
if (same(admin, deployer.address) && !same(guardAdmin, deployer.address))
  await call(adapter!, B.abi, "setAdmin", [guardAdmin], "BooksAdapter");
if (await read(guard, G.abi, "isVenue", [adapter]))
  console.log(`done: BooksAdapter ${adapter} is a venue of SpinBotGuardV2.`);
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
