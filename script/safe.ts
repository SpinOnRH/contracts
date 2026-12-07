/**
 * The admin Safe: one Safe (SafeL2 1.4.1) at the same address on Robinhood Chain, Arbitrum and
 * HyperEVM, that holds the admin and owner roles of the deployed contracts. Its owners are the
 * deployer and a second signer; a transaction of the Safe needs both.
 *
 *   npm run safe -- signer                       # make the second signer's key, print its address
 *   npm run safe -- roles                        # who holds each admin and owner role
 *   npm run safe -- create [--send]              # deploy the Safe on each chain; prove both keys execute on it
 *   npm run safe -- move [--send]                # give each role the deployer holds to the Safe
 *   npm run safe -- propose <chain> <contract> "<function>(<types>)" [arguments…]
 *                                                # the first signature, written to safe-tx.local/
 *   npm run safe -- execute <file> [--send]      # the second signature, and the send
 *   npm run safe -- undelegate [--send]          # remove the deployer's EIP-7702 delegation
 *
 * `create`, `move` and `execute` print their plan and send nothing without `--send`. `propose`
 * sends nothing: it signs and writes a file. `--chain <name>` limits `roles`, `create` and `move` to
 * one chain (robinhood, arbitrum, hyperevm).
 *
 * A contract is an address, or its name in deployments/ (Spinners, SpinBotGuard, SpinAtlasFactory…).
 * An argument is a number, true or false, an address, hex bytes, or JSON for an array or a tuple
 * (in JSON, write a large number as a string). `--value <wei>` sends ETH with the call, and
 * `--data 0x…` takes the place of the function and its arguments.
 *
 * Settings, from the environment or the repo's .env: RPC_URL (Robinhood Chain), ARBITRUM_RPC_URL
 * and HYPEREVM_RPC_URL (each else the public one), DEPLOYER_KEY (else DEPLOYER_PRIVATE_KEY).
 * The second signer's key: SAFE_SIGNER_KEY, else the macOS keychain item `spin-safe-signer` that
 * `signer` makes. SAFE_OWNERS: more owner addresses, separated by commas (none by default).
 * SAFE_THRESHOLD: 2 by default. SAFE_SALT: 0 by default.
 *
 * DEPLOYMENTS_DIR: read the deployment files there, not in deployments/.
 *
 * `--fork` is for a rehearsal on local forks: the RPC's own chain id is used for each signature,
 * and nothing is written to deployments/.
 */
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  concat,
  createPublicClient,
  createWalletClient,
  decodeEventLog,
  defineChain,
  encodeFunctionData,
  formatEther,
  getAddress,
  getContractAddress,
  hashTypedData,
  http,
  isAddress,
  isAddressEqual,
  keccak256,
  pad,
  parseAbi,
  parseAbiItem,
  recoverAddress,
  toHex,
  zeroAddress,
  type AbiFunction,
  type AbiParameter,
  type Address,
  type Hex,
  type PublicClient,
  type WalletClient,
} from "viem";
import { generatePrivateKey, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";

import { ROOT, setting, deployerKey } from "./env";

// --- Safe 1.4.1, the same addresses on each chain -----------------------------------------------

const SAFE_SINGLETON: Address = "0x29fcB43b46531BcA003ddC8FCB67FFE91900C762"; // SafeL2
const SAFE_FACTORY: Address = "0x4e1DCf7AD4e460CfD30791CCC4F9c8a4f820ec67";
const SAFE_FALLBACK: Address = "0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99";
const SAFE_VERSION = "1.4.1";
const MULTICALL3: Address = "0xcA11bde05977b3631167028862bE2a173976CA11";

const safeAbi = parseAbi([
  "function VERSION() view returns (string)",
  "function setup(address[] owners, uint256 threshold, address to, bytes data, address fallbackHandler, address paymentToken, uint256 payment, address paymentReceiver)",
  "function getOwners() view returns (address[])",
  "function getThreshold() view returns (uint256)",
  "function nonce() view returns (uint256)",
  "function getTransactionHash(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, uint256 nonce) view returns (bytes32)",
  "function execTransaction(address to, uint256 value, bytes data, uint8 operation, uint256 safeTxGas, uint256 baseGas, uint256 gasPrice, address gasToken, address refundReceiver, bytes signatures) payable returns (bool)",
  "event ExecutionSuccess(bytes32 indexed txHash, uint256 payment)",
]);
const factoryAbi = parseAbi([
  "function createProxyWithNonce(address singleton, bytes initializer, uint256 saltNonce) returns (address proxy)",
  "function proxyCreationCode() pure returns (bytes)",
]);
const roleAbi = parseAbi([
  "function admin() view returns (address)",
  "function owner() view returns (address)",
  "function pendingOwner() view returns (address)",
  "function setAdmin(address admin_)",
  "function transferOwnership(address newOwner)",
  "function acceptOwnership()",
]);

const SAFE_TX_TYPES = {
  SafeTx: [
    { name: "to", type: "address" },
    { name: "value", type: "uint256" },
    { name: "data", type: "bytes" },
    { name: "operation", type: "uint8" },
    { name: "safeTxGas", type: "uint256" },
    { name: "baseGas", type: "uint256" },
    { name: "gasPrice", type: "uint256" },
    { name: "gasToken", type: "address" },
    { name: "refundReceiver", type: "address" },
    { name: "nonce", type: "uint256" },
  ],
} as const;

// --- Settings -----------------------------------------------------------------------------------

const argv = process.argv.slice(2);
const flag = (name: string) => {
  const i = argv.indexOf(name);
  if (i < 0) return false;
  argv.splice(i, 1);
  return true;
};
const option = (name: string) => {
  const i = argv.indexOf(name);
  if (i < 0) return undefined;
  const [, v] = argv.splice(i, 2);
  if (v === undefined) throw new Error(`${name} needs a value`);
  return v;
};
const sending = flag("--send");
const fork = flag("--fork");
const onlyChain = option("--chain");
const valueOption = option("--value");
const dataOption = option("--data");
const [command, ...rest] = argv;

const hex = (k: string) => (k.startsWith("0x") ? k : `0x${k}`) as Hex;
const same = (a?: Address | null, b?: Address | null) => !!a && !!b && isAddressEqual(a, b);

const KEYCHAIN = ["-s", "spin-safe-signer", "-a", "spin"];
const keychainKey = (): string => {
  try {
    return execFileSync("security", ["find-generic-password", ...KEYCHAIN, "-w"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch {
    return "";
  }
};
/** The second signer: SAFE_SIGNER_KEY, else the keychain item. */
const signerAccount = (): PrivateKeyAccount => {
  const key = setting("SAFE_SIGNER_KEY", "") || keychainKey();
  if (!key) throw new Error("no second signer: run `npm run safe -- signer`, or set SAFE_SIGNER_KEY");
  return privateKeyToAccount(hex(key));
};
const deployerAccount = () => privateKeyToAccount(hex(deployerKey()));

/** The Safe's owners (deployer, signer, then SAFE_OWNERS) and threshold. */
const safeConfig = (deployer: Address, signer: Address) => {
  const more = setting("SAFE_OWNERS", "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean)
    .map((a) => {
      if (!isAddress(a)) throw new Error(`SAFE_OWNERS: ${a} is not an address`);
      return getAddress(a);
    });
  const owners = [deployer, signer, ...more];
  if (new Set(owners.map((o) => o.toLowerCase())).size !== owners.length) throw new Error("the Safe's owners must differ");
  const threshold = BigInt(setting("SAFE_THRESHOLD", "2"));
  if (threshold < 2n || threshold > BigInt(owners.length)) throw new Error(`a threshold of ${threshold} with ${owners.length} owners`);
  return { owners, threshold, salt: BigInt(setting("SAFE_SALT", "0")) };
};

// --- Chains -------------------------------------------------------------------------------------

type Net = { key: string; id: number; name: string; symbol: string; pub: PublicClient; rpc: string; signingId: number };

const CHAINS = [
  { key: "robinhood", id: 4663, name: "Robinhood Chain", symbol: "ETH", rpc: () => setting("RPC_URL") },
  { key: "arbitrum", id: 42161, name: "Arbitrum", symbol: "ETH", rpc: () => setting("ARBITRUM_RPC_URL", "https://arb1.arbitrum.io/rpc") },
  { key: "hyperevm", id: 999, name: "HyperEVM", symbol: "HYPE", rpc: () => setting("HYPEREVM_RPC_URL", "https://rpc.hyperliquid.xyz/evm") },
] as const;

const nets = new Map<string, Net>();
const net = async (key: string): Promise<Net> => {
  const known = nets.get(key);
  if (known) return known;
  const c = CHAINS.find((x) => x.key === key);
  if (!c) throw new Error(`chain ${key}: one of ${CHAINS.map((x) => x.key).join(", ")}`);
  const rpc = c.rpc();
  const signingId = await createPublicClient({ transport: http(rpc) }).getChainId();
  if (signingId !== c.id && !fork) throw new Error(`${c.name}: the RPC is chain ${signingId}, not ${c.id} (a rehearsal on a fork takes --fork)`);
  if (signingId === c.id && fork) throw new Error(`${c.name}: --fork is for a local fork with a chain id of its own, and this RPC is chain ${c.id}`);
  const chain = defineChain({ id: signingId, name: c.name, nativeCurrency: { name: c.symbol, symbol: c.symbol, decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
  const n: Net = { key: c.key, id: c.id, name: c.name, symbol: c.symbol, rpc, signingId, pub: createPublicClient({ chain, transport: http(rpc) }) as PublicClient };
  nets.set(key, n);
  return n;
};
const wallet = (n: Net, account: PrivateKeyAccount): WalletClient =>
  createWalletClient({ account, chain: n.pub.chain, transport: http(n.rpc) });
const chosen = () => CHAINS.map((c) => c.key).filter((k) => !onlyChain || k === onlyChain);

// --- The deployed contracts, by chain -----------------------------------------------------------

type Deployed = { chain: string; name: string; address: Address };

const readJson = (file: string): Record<string, unknown> => {
  const path = join(setting("DEPLOYMENTS_DIR", join(ROOT, "deployments")), file);
  return existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {};
};
const isAddr = (v: unknown): v is Address => typeof v === "string" && /^0x[0-9a-fA-F]{40}$/.test(v);

/** Each contract that deployments/ names, on the chain where it is. Other addresses there (the guard, the collection, operators, the treasury) are not contracts of that file. */
const deployed = (): Deployed[] => {
  const out: Deployed[] = [];
  const add = (chain: string, name: string, address: unknown) => {
    if (!isAddr(address)) return;
    if (!out.some((d) => d.chain === chain && same(d.address, address))) out.push({ chain, name, address: getAddress(address) });
  };
  const each = (chain: string, prefix: string, group: unknown) => {
    if (!group || typeof group !== "object") return;
    for (const [k, v] of Object.entries(group)) {
      if (Array.isArray(v)) v.forEach((a, i) => add(chain, `${prefix}${k}.${i}`, a));
      else add(chain, `${prefix}${k}`, v);
    }
  };

  const main = readJson("4663.json") as { contracts?: unknown; retired?: { contracts?: unknown; positions?: unknown }; replaced?: unknown };
  each("robinhood", "", main.contracts);
  each("robinhood", "retired.", main.retired?.contracts);
  add("robinhood", "retired.positions", main.retired?.positions);
  each("robinhood", "replaced.", main.replaced);

  const positions = readJson("positions-4663.json") as { spinPositions?: unknown; adapters?: unknown; replaced?: { spinPositions?: unknown; adapters?: unknown }[] };
  add("robinhood", "SpinPositions", positions.spinPositions);
  each("robinhood", "positions.", positions.adapters);
  (positions.replaced ?? []).forEach((r, i) => {
    add("robinhood", `replaced.SpinPositions.${i}`, r.spinPositions);
    each("robinhood", `replaced.positions.${i}.`, r.adapters);
  });

  const atlas = readJson("atlas.json");
  add("arbitrum", "SpinAtlasFactory", atlas.SpinAtlasFactory);
  add("arbitrum", "SpinAtlasAccount", atlas.SpinAtlasAccount);
  add("robinhood", "AtlasAdapter", atlas.AtlasAdapter);
  each("robinhood", "replaced.AtlasAdapter.", { ...((atlas.replaced as unknown[] | undefined) ?? []) });

  for (const [file, tag] of [["perps.json", ""], ["perps-v1.json", "v1."]] as const) {
    const perps = readJson(file) as Record<string, unknown> & { retired?: unknown };
    add("robinhood", `${tag}SpinPerpsInbox`, perps.SpinPerpsInbox);
    add("hyperevm", `${tag}SpinPerpsFactory`, perps.SpinPerpsFactory);
    add("hyperevm", `${tag}SpinPerpsAccount`, perps.SpinPerpsAccount);
    add("robinhood", `${tag}HyperliquidAdapter`, perps.HyperliquidAdapter ?? perps.PerpsAdapter);
    each("robinhood", `${tag}HyperliquidAdapter.retired.`, perps.retired);
    each("robinhood", `${tag}HyperliquidAdapter.replaced.`, { ...((perps.replaced as unknown[] | undefined) ?? []) });
  }
  return out;
};

type Role = Deployed & { admin?: Address; owner?: Address; pendingOwner?: Address };

/** admin(), owner() and pendingOwner() of each contract of one chain that has code. A contract with neither role is left out. */
const roles = async (n: Net): Promise<Role[]> => {
  const list = deployed().filter((d) => d.chain === n.key);
  const fns = ["admin", "owner", "pendingOwner"] as const;
  const results = await n.pub.multicall({
    multicallAddress: MULTICALL3,
    allowFailure: true,
    contracts: list.flatMap((d) => fns.map((functionName) => ({ address: d.address, abi: roleAbi, functionName }))),
  });
  const out: Role[] = [];
  const silent: Deployed[] = [];
  list.forEach((d, i) => {
    const [admin, owner, pendingOwner] = fns.map((_, j) => {
      const r = results[i * 3 + j]!;
      return r.status === "success" && isAddr(r.result) ? getAddress(r.result) : undefined;
    });
    if (admin || owner) out.push({ ...d, admin, owner, pendingOwner });
    else silent.push(d);
  });
  // A contract with no role is an implementation or has no admin. With no code, deployments/ or this script names the wrong chain for it.
  for (const d of silent) {
    const code = await n.pub.getCode({ address: d.address });
    if (!code || code === "0x") throw new Error(`${d.name} ${d.address} has no code on ${n.name}`);
  }
  return out;
};

// --- The Safe -----------------------------------------------------------------------------------

type SafeTx = { to: Address; value: bigint; data: Hex; nonce: bigint };

const typedSafeTx = (n: Net, safe: Address, tx: SafeTx) => ({
  domain: { chainId: n.signingId, verifyingContract: safe },
  types: SAFE_TX_TYPES,
  primaryType: "SafeTx" as const,
  message: { to: tx.to, value: tx.value, data: tx.data, operation: 0, safeTxGas: 0n, baseGas: 0n, gasPrice: 0n, gasToken: zeroAddress, refundReceiver: zeroAddress, nonce: tx.nonce },
});

/** The Safe's own hash of a transaction, which must be the hash that is signed here. */
const safeTxHash = async (n: Net, safe: Address, tx: SafeTx): Promise<Hex> => {
  const local = hashTypedData(typedSafeTx(n, safe, tx));
  const onChain = await n.pub.readContract({
    address: safe,
    abi: safeAbi,
    functionName: "getTransactionHash",
    args: [tx.to, tx.value, tx.data, 0, 0n, 0n, 0n, zeroAddress, zeroAddress, tx.nonce],
  });
  if (local !== onChain) throw new Error(`${n.name}: the Safe gives another hash for this transaction`);
  return local;
};

/** Signatures in the order the Safe wants: by signer address, ascending. */
const packed = (sigs: { signer: Address; signature: Hex }[]) =>
  concat([...sigs].sort((a, b) => (BigInt(a.signer) < BigInt(b.signer) ? -1 : 1)).map((s) => s.signature));

/** Sends a Safe transaction that both signatures cover, from the deployer, and waits for its success event. */
const execute = async (n: Net, safe: Address, tx: SafeTx, sigs: { signer: Address; signature: Hex }[], deployer: PrivateKeyAccount) => {
  const args = [tx.to, tx.value, tx.data, 0, 0n, 0n, 0n, zeroAddress, zeroAddress, packed(sigs)] as const;
  const call = { address: safe, abi: safeAbi, functionName: "execTransaction", args, account: deployer } as const;
  await n.pub.simulateContract(call);
  if (!sending) return undefined;
  const gas = ((await n.pub.estimateContractGas(call)) * 12n) / 10n;
  const hash = await wallet(n, deployer).writeContract({ ...call, chain: n.pub.chain, gas });
  const receipt = await n.pub.waitForTransactionReceipt({ hash });
  const done = receipt.logs.some((l) => {
    if (!same(l.address, safe)) return false;
    try {
      return decodeEventLog({ abi: safeAbi, data: l.data, topics: l.topics }).eventName === "ExecutionSuccess";
    } catch {
      return false;
    }
  });
  if (receipt.status !== "success" || !done) throw new Error(`${n.name}: the Safe transaction ${hash} did not execute`);
  return hash;
};

const initializer = (owners: Address[], threshold: bigint) =>
  encodeFunctionData({ abi: safeAbi, functionName: "setup", args: [owners, threshold, zeroAddress, "0x", SAFE_FALLBACK, zeroAddress, 0n, zeroAddress] });

/** The Safe's address for these owners, worked out as the factory does (CREATE2): the same on each chain. */
const safeAddress = async (owners: Address[], threshold: bigint, salt: bigint): Promise<Address> => {
  const found = new Set<string>();
  for (const key of CHAINS.map((c) => c.key)) {
    const n = await net(key);
    const creationCode = await n.pub.readContract({ address: SAFE_FACTORY, abi: factoryAbi, functionName: "proxyCreationCode" });
    found.add(
      getContractAddress({
        opcode: "CREATE2",
        from: SAFE_FACTORY,
        salt: keccak256(concat([keccak256(initializer(owners, threshold)), pad(toHex(salt), { size: 32 })])),
        bytecode: concat([creationCode, pad(SAFE_SINGLETON, { size: 32 })]),
      }),
    );
  }
  if (found.size !== 1) throw new Error(`the chains' factories give different Safe addresses: ${[...found].join(", ")}`);
  return getAddress([...found][0]!);
};

type SafeState = { code: boolean; owners: Address[]; threshold: bigint; nonce: bigint };
const safeState = async (n: Net, safe: Address): Promise<SafeState> => {
  const code = await n.pub.getCode({ address: safe });
  if (!code || code === "0x") return { code: false, owners: [], threshold: 0n, nonce: 0n };
  const read = <T>(functionName: "getOwners" | "getThreshold" | "nonce" | "VERSION") =>
    n.pub.readContract({ address: safe, abi: safeAbi, functionName }) as Promise<T>;
  if ((await read<string>("VERSION")) !== SAFE_VERSION) throw new Error(`${n.name}: ${safe} is not a Safe ${SAFE_VERSION}`);
  return { code: true, owners: [...(await read<Address[]>("getOwners"))], threshold: await read<bigint>("getThreshold"), nonce: await read<bigint>("nonce") };
};
const asConfigured = (s: SafeState, owners: Address[], threshold: bigint) =>
  s.code && s.threshold === threshold && s.owners.length === owners.length && owners.every((o) => s.owners.some((x) => same(x, o)));

/** A Safe that may hold a role: it is there, its owners and threshold are the configured ones, and both keys have executed on it. */
const requireReady = async (n: Net, safe: Address, owners: Address[], threshold: bigint) => {
  const s = await safeState(n, safe);
  if (!s.code) throw new Error(`${n.name}: no Safe at ${safe}: run create first`);
  if (!asConfigured(s, owners, threshold)) throw new Error(`${n.name}: the Safe's owners or threshold are not the configured ones`);
  if (s.nonce === 0n) throw new Error(`${n.name}: no transaction has executed on the Safe: run create first`);
  return s;
};

// --- Commands -----------------------------------------------------------------------------------

const cmdSigner = () => {
  if (setting("SAFE_SIGNER_KEY", "")) return console.log(`second signer (SAFE_SIGNER_KEY): ${signerAccount().address}`);
  if (!keychainKey()) {
    execFileSync("security", ["-i"], { input: `add-generic-password ${KEYCHAIN.join(" ")} -w ${generatePrivateKey()}\n`, stdio: ["pipe", "ignore", "inherit"] });
    if (!keychainKey()) throw new Error("the keychain did not keep the key");
    console.log("made a key in the macOS keychain (item spin-safe-signer)");
  }
  console.log(`second signer: ${signerAccount().address}`);
  console.log("keep a copy of the key in a second place: security find-generic-password -s spin-safe-signer -a spin -w");
};

const who = (a: Address | undefined, deployer: Address, safe?: Address) =>
  !a ? "" : same(a, deployer) ? "deployer" : same(a, safe) ? "Safe" : same(a, zeroAddress) ? "none" : a;

const cmdRoles = async () => {
  const deployer = deployerAccount().address;
  let safe: Address | undefined;
  let config: ReturnType<typeof safeConfig> | undefined;
  try {
    config = safeConfig(deployer, signerAccount().address);
    safe = await safeAddress(config.owners, config.threshold, config.salt);
  } catch (e) {
    console.log(`(no Safe address yet: ${(e as Error).message})`);
  }
  console.log(`deployer ${deployer}${safe ? `, Safe ${safe}` : ""}`);
  let held = 0;
  for (const key of chosen()) {
    const n = await net(key);
    const balance = formatEther(await n.pub.getBalance({ address: deployer }));
    const s = safe ? await safeState(n, safe) : undefined;
    const state = !s ? "" : !s.code ? "; Safe: not deployed" : `; Safe: ${s.threshold} of ${s.owners.length}, ${s.nonce} executed${config && asConfigured(s, config.owners, config.threshold) ? "" : " (NOT the configured owners)"}`;
    console.log(`\n${n.name}: deployer has ${balance} ${n.symbol}${state}`);
    for (const r of await roles(n)) {
      const mine = same(r.admin, deployer) || same(r.owner, deployer);
      if (mine) held++;
      const parts = [r.admin && `admin ${who(r.admin, deployer, safe)}`, r.owner && `owner ${who(r.owner, deployer, safe)}`, r.pendingOwner && !same(r.pendingOwner, zeroAddress) && `pending owner ${who(r.pendingOwner, deployer, safe)}`];
      console.log(`  ${mine ? "*" : " "} ${r.name.padEnd(34)} ${r.address}  ${parts.filter(Boolean).join(", ")}`);
    }
  }
  console.log(`\n${held} role${held === 1 ? "" : "s"} with the deployer (*)`);
};

const cmdCreate = async () => {
  const deployer = deployerAccount();
  const signer = signerAccount();
  const { owners, threshold, salt } = safeConfig(deployer.address, signer.address);
  const safe = await safeAddress(owners, threshold, salt);
  console.log(`Safe ${safe}: ${threshold} of ${owners.length} (${owners.join(", ")})`);
  for (const key of chosen()) {
    const n = await net(key);
    for (const [name, address] of [["Safe singleton", SAFE_SINGLETON], ["Safe factory", SAFE_FACTORY], ["Safe fallback handler", SAFE_FALLBACK]] as const) {
      const code = await n.pub.getCode({ address });
      if (!code || code === "0x") throw new Error(`${n.name}: no ${name} at ${address}`);
    }
    let s = await safeState(n, safe);
    if (s.code) {
      if (!asConfigured(s, owners, threshold)) throw new Error(`${n.name}: a Safe is at ${safe} with other owners or another threshold`);
      console.log(`${n.name}: the Safe is deployed`);
    } else if (!sending) {
      console.log(`${n.name}: to deploy (createProxyWithNonce), then one empty transaction with both signatures`);
      continue;
    } else {
      const hash = await wallet(n, deployer).writeContract({
        address: SAFE_FACTORY,
        abi: factoryAbi,
        functionName: "createProxyWithNonce",
        args: [SAFE_SINGLETON, initializer(owners, threshold), salt],
        account: deployer,
        chain: n.pub.chain,
      });
      await n.pub.waitForTransactionReceipt({ hash });
      s = await safeState(n, safe);
      if (!asConfigured(s, owners, threshold)) throw new Error(`${n.name}: the Safe was not deployed at ${safe} as configured`);
      console.log(`${n.name}: deployed (${hash})`);
    }
    if (s.nonce > 0n) {
      console.log(`${n.name}: both keys have executed on the Safe`);
      continue;
    }
    // The proof: an empty call to the Safe itself that needs both signatures.
    const tx: SafeTx = { to: safe, value: 0n, data: "0x", nonce: 0n };
    await safeTxHash(n, safe, tx);
    const typed = typedSafeTx(n, safe, tx);
    const sigs = [
      { signer: signer.address, signature: await signer.signTypedData(typed) },
      { signer: deployer.address, signature: await deployer.signTypedData(typed) },
    ];
    const hash = await execute(n, safe, tx, sigs, deployer);
    console.log(hash ? `${n.name}: both keys executed an empty transaction (${hash})` : `${n.name}: to send: one empty transaction with both signatures`);
  }
  if (sending && !fork) {
    writeFileSync(join(ROOT, "deployments", "safe.json"), `${JSON.stringify({ address: safe, version: SAFE_VERSION, owners, threshold: Number(threshold), salt: salt.toString(), chains: chosen() }, null, 2)}\n`);
    console.log("recorded in deployments/safe.json");
  }
};

const cmdMove = async () => {
  const deployer = deployerAccount();
  const signer = signerAccount();
  const { owners, threshold, salt } = safeConfig(deployer.address, signer.address);
  const safe = await safeAddress(owners, threshold, salt);
  console.log(`to the Safe ${safe}`);
  let left = 0;
  for (const key of chosen()) {
    const n = await net(key);
    const list = (await roles(n)).filter((r) => same(r.admin, deployer.address) || same(r.owner, deployer.address) || (same(r.pendingOwner, safe) && !same(r.owner, safe)));
    console.log(`\n${n.name}: ${list.length} to move`);
    if (!list.length) continue;
    if (sending) await requireReady(n, safe, owners, threshold);
    else {
      const s = await safeState(n, safe);
      if (!s.code || s.nonce === 0n) console.log("  (the Safe is not ready on this chain: create comes first)");
    }
    const send = async (r: Role, functionName: "setAdmin" | "transferOwnership") => {
      const call = { address: r.address, abi: roleAbi, functionName, args: [safe], account: deployer } as const;
      await n.pub.simulateContract(call);
      if (!sending) return console.log(`    ${r.name}.${functionName}(Safe): to send`);
      const hash = await wallet(n, deployer).writeContract({ ...call, chain: n.pub.chain });
      const receipt = await n.pub.waitForTransactionReceipt({ hash });
      if (receipt.status !== "success") throw new Error(`${r.name}.${functionName}: ${hash} failed`);
      console.log(`    ${r.name}.${functionName}(Safe): ${hash}`);
    };
    const now = (r: Role, functionName: "admin" | "owner" | "pendingOwner") =>
      n.pub.readContract({ address: r.address, abi: roleAbi, functionName });
    for (const r of list) {
      console.log(`  ${r.name} ${r.address}`);
      try {
        if (same(r.admin, deployer.address)) {
          await send(r, "setAdmin");
          if (sending && !same(await now(r, "admin"), safe)) throw new Error("the admin is not the Safe");
        }
        if (same(r.owner, deployer.address) && !same(r.pendingOwner, safe)) await send(r, "transferOwnership");
        if (!same(r.owner, deployer.address) && !same(r.pendingOwner, safe)) continue;
        // An owner in two steps: the Safe accepts, with both signatures.
        const twoStep = r.pendingOwner !== undefined;
        if (twoStep && sending) {
          const tx: SafeTx = { to: r.address, value: 0n, data: encodeFunctionData({ abi: roleAbi, functionName: "acceptOwnership" }), nonce: (await safeState(n, safe)).nonce };
          await safeTxHash(n, safe, tx);
          const typed = typedSafeTx(n, safe, tx);
          const hash = await execute(n, safe, tx, [
            { signer: signer.address, signature: await signer.signTypedData(typed) },
            { signer: deployer.address, signature: await deployer.signTypedData(typed) },
          ], deployer);
          console.log(`    Safe: ${r.name}.acceptOwnership(): ${hash}`);
        } else if (twoStep) console.log(`    Safe: ${r.name}.acceptOwnership(): to send, with both signatures`);
        if (sending && !same(await now(r, "owner"), safe)) throw new Error("the owner is not the Safe");
      } catch (e) {
        left++;
        console.log(`    NOT MOVED: ${(e as Error).message.split("\n")[0]}`);
      }
    }
  }
  if (left) throw new Error(`${left} role${left === 1 ? "" : "s"} not moved`);
  console.log(sending ? "\ndone: run `roles` to read the state" : "\nnothing sent (add --send)");
};

// --- propose and execute ------------------------------------------------------------------------

const coerce = (p: AbiParameter, v: unknown): unknown => {
  const array = p.type.match(/^(.*)\[\d*\]$/);
  if (array) {
    const list = typeof v === "string" ? JSON.parse(v) : v;
    if (!Array.isArray(list)) throw new Error(`${p.type}: a JSON array`);
    return list.map((x) => coerce({ ...p, type: array[1]! }, x));
  }
  if (p.type === "tuple") {
    const o = typeof v === "string" ? JSON.parse(v) : v;
    const parts = (p as AbiParameter & { components: AbiParameter[] }).components;
    return Array.isArray(o) ? parts.map((c, i) => coerce(c, o[i])) : Object.fromEntries(parts.map((c) => [c.name, coerce(c, (o as Record<string, unknown>)[c.name!])]));
  }
  if (/^u?int/.test(p.type)) return BigInt(v as string | number);
  if (p.type === "bool") {
    if (v === true || v === "true") return true;
    if (v === false || v === "false") return false;
    throw new Error(`bool: true or false, not ${String(v)}`);
  }
  if (p.type === "address") return getAddress(String(v));
  return v;
};

const encodeCall = (fn: string, args: string[]): Hex => {
  const item = parseAbiItem(`function ${fn}`) as AbiFunction;
  if (item.inputs.length !== args.length) throw new Error(`${fn} takes ${item.inputs.length} argument(s), ${args.length} given`);
  return encodeFunctionData({ abi: [item], functionName: item.name, args: item.inputs.map((p, i) => coerce(p, args[i])) });
};

type Proposal = {
  chain: string;
  chainId: number;
  safe: Address;
  to: Address;
  contract: string;
  fn: string | null;
  args: string[];
  value: string;
  data: Hex;
  nonce: string;
  safeTxHash: Hex;
  signer: Address;
  signature: Hex;
  executed?: Hex;
};

const describe = (p: Pick<Proposal, "contract" | "to" | "fn" | "args" | "value" | "data">) =>
  `${p.contract === p.to ? p.to : `${p.contract} (${p.to})`}: ${p.fn ? `${p.fn.replace(/\(.*$/, "")}(${p.args.join(", ")})` : `data ${p.data}`}${p.value !== "0" ? `, with ${formatEther(BigInt(p.value))} of the Safe's balance` : ""}`;

const cmdPropose = async () => {
  const [chainKey, target, fn, ...args] = rest;
  if (!chainKey || !target || (!fn && !dataOption)) throw new Error('propose <chain> <contract> "<function>(<types>)" [arguments…]');
  const n = await net(chainKey);
  const deployer = deployerAccount().address;
  const signer = signerAccount();
  const { owners, threshold, salt } = safeConfig(deployer, signer.address);
  const safe = await safeAddress(owners, threshold, salt);
  const s = await requireReady(n, safe, owners, threshold);

  let to: Address;
  if (isAddress(target)) to = getAddress(target);
  else {
    const matches = deployed().filter((d) => d.chain === n.key && d.name.toLowerCase() === target.toLowerCase());
    if (matches.length !== 1) throw new Error(`${target}: ${matches.length ? "more than one contract" : "no contract"} of that name on ${n.name}`);
    to = matches[0]!.address;
  }
  const data = dataOption ? (dataOption as Hex) : encodeCall(fn!, args);
  const value = BigInt(valueOption ?? "0");
  // The call as the Safe makes it: an error here is the contract's answer.
  await n.pub.call({ account: safe, to, data, value });

  const tx: SafeTx = { to, value, data, nonce: s.nonce };
  const hash = await safeTxHash(n, safe, tx);
  const proposal: Proposal = {
    chain: n.key,
    chainId: n.signingId,
    safe,
    to,
    contract: target,
    fn: dataOption ? null : fn!,
    args: dataOption ? [] : args,
    value: value.toString(),
    data,
    nonce: s.nonce.toString(),
    safeTxHash: hash,
    signer: signer.address,
    signature: await signer.signTypedData(typedSafeTx(n, safe, tx)),
  };
  const dir = join(ROOT, "safe-tx.local");
  mkdirSync(dir, { recursive: true });
  const file = join(dir, `${fork ? "fork-" : ""}${n.key}-${s.nonce}-${(fn ?? "data").replace(/\(.*$/, "")}-${hash.slice(2, 10)}.json`);
  writeFileSync(file, `${JSON.stringify(proposal, null, 2)}\n`);
  console.log(`${n.name}, Safe transaction ${s.nonce}`);
  console.log(`  ${describe(proposal)}`);
  console.log(`  signed by ${signer.address} (1 of ${threshold})`);
  console.log(`  ${file}`);
  console.log(`next: npm run safe -- execute ${file} --send`);
};

const cmdExecute = async () => {
  const [file] = rest;
  if (!file || !existsSync(file)) throw new Error("execute <file>: a file that propose wrote");
  const p = JSON.parse(readFileSync(file, "utf8")) as Proposal;
  if (p.executed) throw new Error(`executed already: ${p.executed}`);
  const n = await net(p.chain);
  if (n.signingId !== p.chainId) throw new Error(`the file is for chain ${p.chainId}, and the RPC is chain ${n.signingId}`);
  const deployer = deployerAccount();
  const { owners, threshold, salt } = safeConfig(deployer.address, signerAccount().address);
  const safe = await safeAddress(owners, threshold, salt);
  if (!same(safe, p.safe)) throw new Error(`the file is for the Safe ${p.safe}`);
  const s = await requireReady(n, safe, owners, threshold);

  // What is shown is what is sent: the data is made again from the function and its arguments.
  if (p.fn && encodeCall(p.fn, p.args) !== p.data) throw new Error("the file's data is not its function and arguments");
  const tx: SafeTx = { to: getAddress(p.to), value: BigInt(p.value), data: p.data, nonce: BigInt(p.nonce) };
  const hash = await safeTxHash(n, safe, tx);
  if (hash !== p.safeTxHash) throw new Error("the file's hash is not this transaction's");
  if (tx.nonce !== s.nonce) throw new Error(`the file is the Safe's transaction ${tx.nonce}, and the Safe is at ${s.nonce}: propose again`);
  const first = await recoverAddress({ hash, signature: p.signature });
  if (!s.owners.some((o) => same(o, first))) throw new Error(`the first signature is ${first}'s, which is not an owner`);
  if (same(first, deployer.address)) throw new Error("the first signature is the deployer's: the second must be another owner's");

  console.log(`${n.name}, Safe transaction ${tx.nonce}`);
  console.log(`  ${describe(p)}`);
  console.log(`  signed by ${first}; the deployer ${deployer.address} signs and sends`);
  const sent = await execute(n, safe, tx, [
    { signer: first, signature: p.signature },
    { signer: deployer.address, signature: await deployer.signTypedData(typedSafeTx(n, safe, tx)) },
  ], deployer);
  if (!sent) return console.log("  the call passes; nothing sent (add --send)");
  writeFileSync(file, `${JSON.stringify({ ...p, executed: sent }, null, 2)}\n`);
  console.log(`  executed: ${sent}`);
};

/** Removes the deployer's EIP-7702 delegation: an authorization for the zero address, which clears the account's code. */
const cmdUndelegate = async () => {
  const deployer = deployerAccount();
  for (const key of chosen()) {
    const n = await net(key);
    const code = await n.pub.getCode({ address: deployer.address });
    if (!code || code === "0x") {
      console.log(`${n.name}: the deployer has no delegation`);
      continue;
    }
    if (!code.startsWith("0xef0100") || code.length !== 48) throw new Error(`${n.name}: the deployer's code is not a delegation`);
    console.log(`${n.name}: the deployer delegates to ${getAddress(`0x${code.slice(8)}`)}`);
    if (!sending) {
      console.log("  to send: an authorization for the zero address");
      continue;
    }
    const w = wallet(n, deployer);
    const authorization = await w.signAuthorization({ account: deployer, contractAddress: zeroAddress, executor: "self" });
    const hash = await w.sendTransaction({ account: deployer, chain: n.pub.chain, to: deployer.address, authorizationList: [authorization] });
    const receipt = await n.pub.waitForTransactionReceipt({ hash });
    const left = await n.pub.getCode({ address: deployer.address });
    if (receipt.status !== "success" || (left && left !== "0x")) throw new Error(`${n.name}: ${hash} did not remove the delegation`);
    console.log(`  removed (${hash})`);
  }
};

const commands: Record<string, () => void | Promise<void>> = { signer: cmdSigner, roles: cmdRoles, create: cmdCreate, move: cmdMove, propose: cmdPropose, execute: cmdExecute, undelegate: cmdUndelegate };
const run = command ? commands[command] : undefined;
if (!run) {
  console.error(`npm run safe -- <${Object.keys(commands).join(" | ")}>`);
  process.exit(1);
}
await run();
