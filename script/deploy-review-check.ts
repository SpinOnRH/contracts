/**
 * After script/deploy-review.ts on a local fork of Robinhood Chain (script/deploy-review-rehearse.sh
 * runs it): reads what was deployed from DEPLOYMENTS_DIR, checks SpinBotGuardV2's settings, moves a
 * live Spinner's account to the new guard as its holder does, and trades through both guards with
 * the new UniswapAdapter. Only for anvil: it sends as the holder and the operator by impersonation.
 *
 * Settings: RPC_URL (the fork), DEPLOYMENTS_DIR, COSIGNER_KEY (the key whose address the rehearsal
 * gave as COSIGNER_ADDRESS).
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";

import {
  createPublicClient,
  createTestClient,
  createWalletClient,
  decodeAbiParameters,
  decodeEventLog,
  defineChain,
  encodeAbiParameters,
  formatEther,
  http,
  keccak256,
  pad,
  parseAbi,
  parseAbiParameters,
  parseEther,
  type Address,
  type Hex,
} from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";

import { ROOT, setting } from "./env";

const rpc = setting("RPC_URL");
const DIR = setting("DEPLOYMENTS_DIR");
const cosigner = privateKeyToAccount(setting("COSIGNER_KEY") as Hex);
const main = JSON.parse(readFileSync(join(DIR, "4663.json"), "utf8")) as { contracts: Record<string, Address>; operators: Address[] };
const named = (key: string): Address => {
  const a = main.contracts[key];
  if (!a) throw new Error(`the deployment file names no ${key}`);
  return a;
};
const [V1, V2, UNISWAP, COLLECTION] = [named("SpinBotGuard"), named("SpinBotGuardV2"), named("UniswapAdapter"), named("Spinners")] as const;
const OPERATOR = main.operators[0]!;
const REGISTRY: Address = "0x000000006551c19487814612e58FE06813775758";
const ACCOUNT_V3: Address = "0x41C8f39463A868d3A88af00cd0fe7102F30E44eC";

const chain = defineChain({ id: 4663, name: "fork", nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
const pub = createPublicClient({ chain, transport: http(rpc) });
const test = createTestClient({ chain, mode: "anvil", transport: http(rpc) });
const wallet = createWalletClient({ chain, transport: http(rpc) });
if ((await pub.request({ method: "web3_clientVersion" })).toLowerCase().includes("anvil") === false) throw new Error("this check is for a local anvil fork only");

const guardAbi = parseAbi([
  "struct Limits { uint128 maxTradeWei; uint128 maxDailyWei; uint64 expiresAt; }",
  "struct Trade { address account; address venue; bytes params; uint256 nonce; uint256 deadline; bytes signature; }",
  "function trade(Trade t) returns (int256)",
  "function tradeMany(Trade[] trades) returns (bool[])",
  "function tradeDigest(address account, address venue, bytes params, uint256 nonce, uint256 deadline) view returns (bytes32)",
  "function configure(address account, Limits l)",
  "function limits(address account, address holder) view returns (uint128, uint128, uint64)",
  "function credit(address account, address token, bytes32 route) view returns (uint256)",
  "function spend(address account) view returns (uint64, uint192)",
  "function cosigner() view returns (address)",
  "function guardian() view returns (address)",
  "function predecessor() view returns (address)",
  "function paused() view returns (bool)",
  "function feeBps() view returns (uint16)",
  "function treasury() view returns (address)",
  "function maxGasPrice() view returns (uint256)",
  "function maxGasRefund() view returns (uint256)",
  "function gasOverhead() view returns (uint32)",
  "function isOperator(address) view returns (bool)",
  "function isVenue(address) view returns (bool)",
  "event Traded(address indexed account, address indexed venue, int256 ethDelta, uint256 fee, uint256 gasRefund)",
  "event TradeFailed(address indexed account, uint256 index, bytes reason)",
]);
const v1Abi = parseAbi([
  "struct Limits { uint128 maxTradeWei; uint128 maxDailyWei; uint64 expiresAt; }",
  "function trade(address account, address venue, bytes params) returns (int256)",
  "function configure(address account, Limits l)",
]);
const accountAbi = parseAbi([
  "function setPermissions(address[] callers, bool[] permissions)",
  "function permissions(address owner, address caller) view returns (bool)",
]);
const tokenAbi = parseAbi(["function balanceOf(address) view returns (uint256)", "function ownerOf(uint256) view returns (address)"]);
const registryAbi = parseAbi(["function account(address implementation, bytes32 salt, uint256 chainId, address tokenContract, uint256 tokenId) view returns (address)"]);
const PARAMS = parseAbiParameters("(bool v4, bool buy, address token, uint24 fee, int24 tickSpacing, address hooks, address via, uint24 viaFee, int24 viaTickSpacing, address viaHooks, uint256 amountIn, uint256 minOut)");

let failed = 0;
const ok = (what: string, pass: boolean, detail = "") => {
  console.log(`  ${pass ? "ok" : "FAILED"}: ${what}${detail ? ` (${detail})` : ""}`);
  if (!pass) failed++;
};
const sendAs = async (from: Address, to: Address, data: Hex) => {
  await test.impersonateAccount({ address: from });
  await test.setBalance({ address: from, value: parseEther("1") });
  // The call first, so that a revert shows its reason.
  await pub.call({ account: from, to, data });
  // A fixed gas limit, as the senders give more than the estimate: a trade's own gas checks make an exact estimate too low.
  const hash = await wallet.sendTransaction({ account: from, to, data, gas: 5_000_000n });
  const receipt = await pub.waitForTransactionReceipt({ hash });
  await test.stopImpersonatingAccount({ address: from });
  if (receipt.status !== "success") throw new Error(`a call from ${from} to ${to} reverted`);
  return receipt;
};
const { encodeFunctionData } = await import("viem");
const call = <const A extends readonly unknown[]>(abi: A, functionName: string, args: unknown[]) => encodeFunctionData({ abi, functionName, args } as never);

/** The trade as the worker must make it: the operator's call, with the co-signer's signature over the EIP-712 Trade. */
const signed = async (account: Address, venue: Address, params: Hex, by = cosigner) => {
  const nonce = BigInt(keccak256(generatePrivateKey()));
  const deadline = (await pub.getBlock()).timestamp + 300n;
  const signature = await by.signTypedData({
    domain: { name: "SpinBotGuard", version: "2", chainId: 4663, verifyingContract: V2 },
    types: { Trade: [{ name: "account", type: "address" }, { name: "venue", type: "address" }, { name: "params", type: "bytes32" }, { name: "nonce", type: "uint256" }, { name: "deadline", type: "uint256" }] },
    primaryType: "Trade",
    message: { account, venue, params: keccak256(params), nonce, deadline },
  });
  return { account, venue, params, nonce, deadline, signature };
};
const refused = async (what: string, to: Address, data: Hex) => {
  try {
    await pub.call({ account: OPERATOR, to, data });
    ok(what, false, "was not refused");
  } catch (e) {
    ok(`${what}: refused`, true, String((e as { shortMessage?: string }).shortMessage ?? e).slice(0, 90));
  }
};
const traded = (logs: readonly { address: Address; data: Hex; topics: readonly Hex[] }[], guard: Address) => {
  for (const l of logs) {
    if (l.address.toLowerCase() !== guard.toLowerCase()) continue;
    try {
      const e = decodeEventLog({ abi: guardAbi, data: l.data, topics: l.topics as [Hex, ...Hex[]] });
      if (e.eventName === "Traded") return e.args as { ethDelta: bigint; fee: bigint; gasRefund: bigint };
    } catch {}
  }
  return undefined;
};
const read = <T>(address: Address, functionName: string, args: unknown[] = []) => pub.readContract({ address, abi: guardAbi, functionName, args } as never) as Promise<T>;

console.log("SpinBotGuardV2's settings");
ok("the co-signer is the one given", (await read<Address>(V2, "cosigner")).toLowerCase() === cosigner.address.toLowerCase());
ok("the predecessor is the deployed guard", (await read<Address>(V2, "predecessor")).toLowerCase() === V1.toLowerCase());
for (const name of ["feeBps", "treasury", "maxGasPrice", "maxGasRefund", "gasOverhead", "paused"])
  ok(`${name} is the deployed guard's`, String(await read(V2, name)) === String(await read(V1, name)), String(await read(V2, name)));
for (const o of main.operators) ok(`operator ${o}`, await read<boolean>(V2, "isOperator", [o]));
for (const name of ["PonsAdapter", "UpAdapter", "UniswapAdapter", "PonsLaunchAdapter", "TorchLaunchAdapter", "PairLaunchAdapter", "LongAdapter", "FoboAdapter", "CallputAdapter"])
  ok(`venue ${name}`, await read<boolean>(V2, "isVenue", [named(name)]));
for (const [file, key] of [["perps.json", "HyperliquidAdapter"], ["atlas.json", "AtlasAdapter"]] as const) {
  const a = (JSON.parse(readFileSync(join(DIR, file), "utf8")) as Record<string, Address>)[key]!;
  ok(`venue ${key}, of both guards`, (await read<boolean>(V2, "isVenue", [a])) && (await read<boolean>(V1, "isVenue", [a])));
}

// Two live Spinners that hold $SPIN bought through the earlier UniswapAdapter (test/integration/GuardMigrationFork.t.sol).
const source = readFileSync(join(ROOT, "test", "integration", "GuardMigrationFork.t.sol"), "utf8");
const holding = (id: number) => {
  const m = source.match(new RegExp(`Holding\\(${id}, (0x[0-9a-fA-F]{40}), (0x[0-9a-f]{64}), 0x[0-9a-fA-F]{40}, hex"([0-9a-f]+)"`));
  if (!m) throw new Error(`no holding of Spinner ${id} in the migration test`);
  return { token: m[1] as Address, route: m[2] as Hex, buy: decodeAbiParameters(PARAMS, `0x${m[3]}`)[0] };
};
const accountOf = (id: bigint) => pub.readContract({ address: REGISTRY, abi: registryAbi, functionName: "account", args: [ACCOUNT_V3, pad("0x", { size: 32 }), 4663n, COLLECTION, id] });
const limits = { maxTradeWei: parseEther("0.2"), maxDailyWei: parseEther("1"), expiresAt: (await pub.getBlock()).timestamp + 30n * 86_400n };
const balance = (token: Address, of: Address) => pub.readContract({ address: token, abi: tokenAbi, functionName: "balanceOf", args: [of] });

console.log("\nSpinner 767 moves to the new guard, and sells there what it bought through the deployed guard");
{
  const h = holding(767);
  const account = await accountOf(767n);
  const holder = await pub.readContract({ address: COLLECTION, abi: tokenAbi, functionName: "ownerOf", args: [767n] });
  await test.setBalance({ address: account, value: (await pub.getBalance({ address: account })) + parseEther("0.5") });
  const creditBefore = await read<bigint>(V1, "credit", [account, h.token, h.route]);
  await sendAs(holder, account, call(accountAbi, "setPermissions", [[V2, V1], [true, false]]));
  ok("one transaction: the new guard is permitted, the deployed guard is not", (await pub.readContract({ address: account, abi: accountAbi, functionName: "permissions", args: [holder, V2] })) && !(await pub.readContract({ address: account, abi: accountAbi, functionName: "permissions", args: [holder, V1] })));
  ok("the credit follows", (await read<bigint>(V2, "credit", [account, h.token, h.route])) === creditBefore && creditBefore > 0n, `${creditBefore}`);
  await sendAs(holder, V2, call(guardAbi, "configure", [account, limits]));

  const held = await balance(h.token, account);
  const amountIn = (held < creditBefore ? held : creditBefore) / 10n;
  const sell = encodeAbiParameters(PARAMS, [{ ...h.buy, buy: false, amountIn, minOut: 1n }]);
  const t = await signed(account, UNISWAP, sell);
  ok("the signed hash is the guard's", (await read<Hex>(V2, "tradeDigest", [t.account, t.venue, t.params, t.nonce, t.deadline])) !== "0x");
  await refused("a trade with another key's signature", V2, call(guardAbi, "trade", [await signed(account, UNISWAP, sell, privateKeyToAccount(generatePrivateKey()))]));
  await refused("a trade whose params changed after the signature", V2, call(guardAbi, "trade", [{ ...t, params: encodeAbiParameters(PARAMS, [{ ...h.buy, buy: false, amountIn: amountIn * 2n, minOut: 1n }]) }]));
  await refused("the deployed guard, for an account that moved", V1, call(v1Abi, "trade", [account, UNISWAP, sell]));
  const ethBefore = await pub.getBalance({ address: account });
  const sale = await sendAs(OPERATOR, V2, call(guardAbi, "trade", [t]));
  const e = traded(sale.logs, V2);
  ok("the sale goes through with both signatures", Boolean(e) && (await balance(h.token, account)) === held - amountIn && (await pub.getBalance({ address: account })) > ethBefore, e ? `${formatEther(e.ethDelta)} ETH, fee ${formatEther(e.fee)}` : "");
  ok("the credit is used", (await read<bigint>(V2, "credit", [account, h.token, h.route])) === creditBefore - amountIn);
  await refused("the same signed trade again", V2, call(guardAbi, "trade", [t]));
  if (e) {
    const cost = sale.gasUsed * sale.effectiveGasPrice;
    console.log(`  the sale used ${sale.gasUsed} gas (${formatEther(cost)} ETH); the guard refunded ${formatEther(e.gasRefund)} ETH (${cost ? (e.gasRefund * 100n) / cost : 0n}% of the cost)`);
  }

  const buy = encodeAbiParameters(PARAMS, [{ ...h.buy, buy: true, amountIn: parseEther("0.002"), minOut: 1n }]);
  const heldBefore = await balance(h.token, account);
  const many = await sendAs(OPERATOR, V2, call(guardAbi, "tradeMany", [[await signed(account, UNISWAP, buy)]]));
  ok("a buy in a tradeMany goes through", Boolean(traded(many.logs, V2)) && (await balance(h.token, account)) > heldBefore);
  const [, level] = await read<[bigint, bigint]>(V2, "spend", [account]);
  ok("the buy counts in the day's level", level >= parseEther("0.002"), formatEther(level));
}

console.log("\nSpinner 888 stays on the deployed guard, and trades there through the new UniswapAdapter");
{
  const h = holding(888);
  const account = await accountOf(888n);
  const holder = await pub.readContract({ address: COLLECTION, abi: tokenAbi, functionName: "ownerOf", args: [888n] });
  await test.setBalance({ address: account, value: (await pub.getBalance({ address: account })) + parseEther("0.5") });
  if (!(await pub.readContract({ address: account, abi: accountAbi, functionName: "permissions", args: [holder, V1] }))) await sendAs(holder, account, call(accountAbi, "setPermissions", [[V1], [true]]));
  await sendAs(holder, V1, call(v1Abi, "configure", [account, limits]));
  const held = await balance(h.token, account);
  const sold = await sendAs(OPERATOR, V1, call(v1Abi, "trade", [account, UNISWAP, encodeAbiParameters(PARAMS, [{ ...h.buy, buy: false, amountIn: held / 10n, minOut: 1n }])]));
  ok("a sale of tokens bought through the earlier adapter", Boolean(traded(sold.logs, V1)) && (await balance(h.token, account)) === held - held / 10n);
  const bought = await sendAs(OPERATOR, V1, call(v1Abi, "trade", [account, UNISWAP, encodeAbiParameters(PARAMS, [{ ...h.buy, buy: true, amountIn: parseEther("0.002"), minOut: 1n }])]));
  ok("a buy", Boolean(traded(bought.logs, V1)) && (await balance(h.token, account)) > held - held / 10n);
}

if (failed) throw new Error(`${failed} check${failed === 1 ? "" : "s"} failed`);
console.log("\nThe checks passed.");
