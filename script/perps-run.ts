/**
 * A first run of the perps contracts with one Spinner and a few dollars, a step at a time. Each
 * step prints what it sent and then the state of everything (`status` alone prints only that).
 *
 *   npm run perps:run -- <step> [amount]
 *
 * Set-up (no money moves): create, operator, setup, ping.
 * Money, in order: fund-core [usdc], activate [usdc], buy [eth], out, to-core, from-core [usdc],
 * home, claim, sell.
 *
 * Settings: RPC_URL, DEPLOYER_KEY (else DEPLOYER_PRIVATE_KEY): the guard's admin and the operator
 * on both chains; TOKEN_ID (default 11); for fund-core, HYPERLIQUID_BUILDER_PRIVATE_KEY.
 */
import { readFileSync } from "node:fs";
import { join } from "node:path";

import {
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeAbiParameters,
  erc20Abi,
  formatEther,
  formatUnits,
  http,
  parseAbiParameters,
  parseEther,
  type Abi,
  type Address,
  type Hex,
} from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";

import { ROOT, deployerKey, setting } from "./env";

const hex = (k: string) => (k.startsWith("0x") ? k : `0x${k}`) as Hex;
const ZERO: Address = "0x0000000000000000000000000000000000000000";
const WETH: Address = "0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73";
const USDG: Address = "0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168";
const USDC: Address = "0xb88339CB7199b77E23DB6E890353E22632Ba630f";
const V3_QUOTER: Address = "0x33e885ed0ec9bf04ecfb19341582aadcb4c8a9e7";
const BUILDER: Address = "0x01cDf3f5E76E72EAC2b634535c281Ae680696B26";
const HL = "https://api.hyperliquid.xyz";

/** PERPS_FILE names another deployment (deployments/perps-v1.json: the first one, with no gas fee). */
const perpsFile = JSON.parse(readFileSync(join(ROOT, "deployments", setting("PERPS_FILE", "perps.json")), "utf8")) as Record<string, Address>;
const mainFile = JSON.parse(readFileSync(join(ROOT, "deployments", "4663.json"), "utf8")) as { contracts: Record<string, Address> };
const GUARD = mainFile.contracts.SpinBotGuard!;
const SENDERS = (mainFile as unknown as { operators: Address[] }).operators;
const UNISWAP = mainFile.contracts.UniswapAdapter!;
const INBOX = perpsFile.SpinPerpsInbox!;
const FACTORY = perpsFile.SpinPerpsFactory!;
// The adapter was named PerpsAdapter until its second version.
const ADAPTER = (perpsFile.HyperliquidAdapter ?? perpsFile.PerpsAdapter)!;
const ROUTE = perpsFile.route!;
const abi = (file: string) => (JSON.parse(readFileSync(join(ROOT, "out", `${file}.sol`, `${file}.json`), "utf8")) as { abi: Abi }).abi;
const ABI = { guard: abi("SpinBotGuard"), factory: abi("SpinPerpsFactory"), account: abi("SpinPerpsAccount"), inbox: abi("SpinPerpsInbox") };

const deployer = privateKeyToAccount(hex(deployerKey()));
const net = (id: number, name: string, symbol: string, rpc: string) => {
  const chain = defineChain({ id, name, nativeCurrency: { name: symbol, symbol, decimals: 18 }, rpcUrls: { default: { http: [rpc] } } });
  return { chain, pub: createPublicClient({ chain, transport: http(rpc) }), wallet: createWalletClient({ account: deployer, chain, transport: http(rpc) }) };
};
const home = net(4663, "Robinhood Chain", "ETH", setting("RPC_URL"));
const perps = net(999, "HyperEVM", "HYPE", setting("HYPEREVM_RPC_URL", "https://rpc.hyperliquid.xyz/evm"));
type Net = typeof home;

const TOKEN_ID = BigInt(setting("TOKEN_ID", "11"));
const tba = (await home.pub.readContract({ address: INBOX, abi: ABI.inbox, functionName: "accountOf", args: [TOKEN_ID] })) as Address;
const account = (await perps.pub.readContract({ address: FACTORY, abi: ABI.factory, functionName: "accountOf", args: [TOKEN_ID] })) as Address;

const info = async (body: object) => (await fetch(`${HL}/info`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) }).then((r) => r.json())) as any;
const usd = (n: bigint) => formatUnits(n, 6);
const balance = (n: Net, token: Address, of: Address) => n.pub.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [of] });

const status = async () => {
  const core = async (a: Address) => {
    const [p, s, role] = await Promise.all([info({ type: "clearinghouseState", user: a }), info({ type: "spotClearinghouseState", user: a }), info({ type: "userRole", user: a })]);
    return `perps ${p?.marginSummary?.accountValue} (withdrawable ${p?.withdrawable}), spot ${JSON.stringify((s?.balances ?? []).map((b: any) => `${b.coin} ${b.total}`))}, ${role?.role}`;
  };
  const created = Boolean(await perps.pub.getCode({ address: account }));
  const [eth, usdg, credit, owed, isOp, limits, usdc, idle, agents, fee] = await Promise.all([
    home.pub.getBalance({ address: tba }),
    balance(home, USDG, tba),
    home.pub.readContract({ address: GUARD, abi: ABI.guard, functionName: "credit", args: [tba, USDG, ROUTE] }) as Promise<bigint>,
    home.pub.readContract({ address: INBOX, abi: ABI.inbox, functionName: "owed", args: [TOKEN_ID] }) as Promise<bigint>,
    home.pub.readContract({ address: GUARD, abi: ABI.guard, functionName: "isOperator", args: [deployer.address] }),
    home.pub.readContract({ address: GUARD, abi: ABI.guard, functionName: "isVenue", args: [ADAPTER] }),
    balance(perps, USDC, account),
    created ? perps.pub.readContract({ address: account, abi: ABI.account, functionName: "idle" }) : "not created",
    info({ type: "extraAgents", user: account }),
    info({ type: "maxBuilderFee", user: account, builder: BUILDER }),
  ]);
  console.log(`\nSpinner ${TOKEN_ID}`);
  console.log(`  wallet ${tba} (Robinhood Chain): ${formatEther(eth)} ETH, ${usd(usdg)} USDG, of which the bot's (route credit) ${usd(credit)}; in the inbox ${usd(owed)} USDG`);
  console.log(`  perps account ${account} (HyperEVM, ${created ? "created" : "NOT created"}): ${usd(usdc)} USDC; idle ${String(idle)}`);
  console.log(`  perps account on HyperCore: ${await core(account)}; API wallets ${JSON.stringify(agents)}; builder fee approved ${JSON.stringify(fee)}`);
  console.log(`  deployer ${deployer.address}: ${formatEther(await home.pub.getBalance({ address: deployer.address }))} ETH, ${formatEther(await perps.pub.getBalance({ address: deployer.address }))} HYPE; guard operator ${String(isOp)}; adapter a venue ${String(limits)}; on HyperCore: ${await core(deployer.address)}`);
  console.log(`  builder ${BUILDER} on HyperCore: ${await core(BUILDER)}`);
  for (const lane of SENDERS)
    console.log(`  sender ${lane}: ${formatEther(await perps.pub.getBalance({ address: lane }))} HYPE; operator of the perps factory ${String(await perps.pub.readContract({ address: FACTORY, abi: ABI.factory, functionName: "isOperator", args: [lane] }).catch(() => "?"))}`);
};

const send = async (n: Net, label: string, address: Address, a: Abi, functionName: string, args: unknown[]) => {
  const hash = await n.wallet.writeContract({ address, abi: a, functionName, args, account: deployer, chain: n.chain });
  const r = await n.pub.waitForTransactionReceipt({ hash });
  console.log(`${label}: ${r.status}, gas ${r.gasUsed}, ${hash}`);
  if (r.status !== "success") throw new Error(`${label} reverted`);
};
const trade = (label: string, venue: Address, params: Hex) => send(home, label, GUARD, ABI.guard, "trade", [tba, venue, params]);

/** Across's quote for `amount` from one chain to the other, with the deposit's fields. */
const quote = async (from: number, to: number, input: Address, output: Address, amount: bigint, recipient: Address, message: Hex = "0x") => {
  const q = new URLSearchParams({ originChainId: String(from), destinationChainId: String(to), inputToken: input, outputToken: output, amount: String(amount), recipient, message });
  const r = (await fetch(`https://app.across.to/api/suggested-fees?${q}`).then((x) => x.json())) as any;
  if (!r.outputAmount) throw new Error(`Across gave no quote: ${JSON.stringify(r).slice(0, 300)}`);
  console.log(`Across: ${usd(amount)} in, ${usd(BigInt(r.outputAmount))} out, about ${r.estimatedFillTimeSec} s`);
  return { outputAmount: BigInt(r.outputAmount), exclusiveRelayer: r.exclusiveRelayer as Address, quoteTimestamp: Number(r.timestamp), fillDeadline: Number(r.fillDeadline), exclusivity: Number(r.exclusivityDeadline) };
};
const uniswapParams = (buy: boolean, amountIn: bigint, minOut: bigint) =>
  encodeAbiParameters(parseAbiParameters("(bool v4, bool buy, address token, uint24 fee, int24 tickSpacing, address hooks, address via, uint24 viaFee, int24 viaTickSpacing, address viaHooks, uint256 amountIn, uint256 minOut)"), [
    { v4: false, buy, token: USDG, fee: 100, tickSpacing: 0, hooks: ZERO, via: ZERO, viaFee: 0, viaTickSpacing: 0, viaHooks: ZERO, amountIn, minOut },
  ]);
const perpsParams = (p: { home: boolean; amount?: bigint; q?: Awaited<ReturnType<typeof quote>> }) =>
  encodeAbiParameters(parseAbiParameters("(bool home, uint256 amount, uint256 outputAmount, address exclusiveRelayer, uint32 quoteTimestamp, uint32 fillDeadline, uint32 exclusivityParameter)"), [
    { home: p.home, amount: p.amount ?? 0n, outputAmount: p.q?.outputAmount ?? 0n, exclusiveRelayer: p.q?.exclusiveRelayer ?? ZERO, quoteTimestamp: p.q?.quoteTimestamp ?? 0, fillDeadline: p.q?.fillDeadline ?? 0, exclusivityParameter: p.q?.exclusivity ?? 0 },
  ]);
/** The V3 pool's quote of `amountIn`, less 1%. */
const minOut = async (tokenIn: Address, tokenOut: Address, amountIn: bigint) => {
  const { result } = await home.pub.simulateContract({
    address: V3_QUOTER,
    abi: [{ type: "function", name: "quoteExactInputSingle", stateMutability: "nonpayable", inputs: [{ type: "tuple", name: "p", components: [{ name: "tokenIn", type: "address" }, { name: "tokenOut", type: "address" }, { name: "amountIn", type: "uint256" }, { name: "fee", type: "uint24" }, { name: "sqrtPriceLimitX96", type: "uint160" }] }], outputs: [{ type: "uint256" }, { type: "uint160" }, { type: "uint32" }, { type: "uint256" }] }],
    functionName: "quoteExactInputSingle",
    args: [{ tokenIn, tokenOut, amountIn, fee: 100, sqrtPriceLimitX96: 0n }],
  });
  return ((result as readonly bigint[])[0]! * 99n) / 100n;
};
/** A USDC transfer between HyperCore accounts (usdSend), signed by `key`. */
const usdSend = async (key: Hex, destination: Address, amount: string) => {
  const from = privateKeyToAccount(key);
  const time = Date.now();
  const action = { type: "usdSend", hyperliquidChain: "Mainnet", signatureChainId: "0xa4b1", destination, amount, time };
  const signature = await from.signTypedData({
    domain: { name: "HyperliquidSignTransaction", version: "1", chainId: 42161, verifyingContract: ZERO },
    types: { "HyperliquidTransaction:UsdSend": [{ name: "hyperliquidChain", type: "string" }, { name: "destination", type: "string" }, { name: "amount", type: "string" }, { name: "time", type: "uint64" }] },
    primaryType: "HyperliquidTransaction:UsdSend",
    message: { hyperliquidChain: "Mainnet", destination, amount, time: BigInt(time) },
  });
  const r = `0x${signature.slice(2, 66)}`, s = `0x${signature.slice(66, 130)}`, v = parseInt(signature.slice(130, 132), 16);
  const res = await fetch(`${HL}/exchange`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ action, nonce: time, signature: { r, s, v } }) }).then((x) => x.json());
  console.log(`usdSend ${amount} USDC from ${from.address} to ${destination}: ${JSON.stringify(res)}`);
  if ((res as any)?.status !== "ok") throw new Error("HyperCore refused the transfer");
};

const step = process.argv[2] ?? "status";
const arg = process.argv[3];
if (step === "create") await send(perps, `create Spinner ${TOKEN_ID}'s perps account`, FACTORY, ABI.factory, "create", [TOKEN_ID]);
else if (step === "operator") await send(home, "the deployer as a guard operator", GUARD, ABI.guard, "setOperator", [deployer.address, arg !== "off"]);
else if (step === "ping") await send(perps, "ping", FACTORY, ABI.factory, "ping", []);
else if (step === "senders") {
  // The production senders (deployments/4663.json) as operators of the perps factory: a setting, no money.
  for (const lane of SENDERS)
    if (!(await perps.pub.readContract({ address: FACTORY, abi: ABI.factory, functionName: "isOperator", args: [lane] })))
      await send(perps, `sender ${lane} as an operator of the perps factory`, FACTORY, ABI.factory, "setOperator", [lane, true]);
} else if (step === "fund-senders") {
  // HYPE from the deployer to each sender, for their HyperEVM calls (money: for the holder of the deployer to run).
  const each = parseEther(arg ?? "0.01");
  for (const lane of SENDERS) {
    const hash = await perps.wallet.sendTransaction({ to: lane, value: each, account: deployer, chain: perps.chain });
    const r = await perps.pub.waitForTransactionReceipt({ hash });
    console.log(`${formatEther(each)} HYPE to ${lane}: ${r.status}, ${hash}`);
  }
}
else if (step === "setup") await send(perps, "setUp (the API wallet, the builder fee)", account, ABI.account, "setUp", [(arg as Address | undefined) ?? privateKeyToAccount(generatePrivateKey()).address]);
else if (step === "fund-core") await usdSend(hex(setting("HYPERLIQUID_BUILDER_PRIVATE_KEY")), deployer.address, arg ?? "3");
else if (step === "activate") await usdSend(hex(deployerKey()), account, arg ?? "1.5");
else if (step === "buy") {
  const eth = parseEther(arg ?? "0.006");
  await trade(`buy USDG with ${formatEther(eth)} ETH`, UNISWAP, uniswapParams(true, eth, await minOut(WETH, USDG, eth)));
} else if (step === "out") {
  const amount = (await home.pub.readContract({ address: GUARD, abi: ABI.guard, functionName: "credit", args: [tba, USDG, ROUTE] })) as bigint;
  await trade(`send ${usd(amount)} USDG to the perps account`, ADAPTER, perpsParams({ home: false, amount, q: await quote(4663, 999, USDG, USDC, amount, account) }));
} else if (step === "to-core") {
  const amount = await balance(perps, USDC, account);
  await send(perps, `toCore ${usd(amount)} USDC`, account, ABI.account, "toCore", [amount, 0]);
} else if (step === "from-core") {
  const amount = BigInt(Math.round(Number(arg ?? "5") * 1e6));
  // HyperCore drops a transfer over the balance without an error: refuse it here.
  const free = Number((await info({ type: "clearinghouseState", user: account }))?.withdrawable ?? 0);
  if (Number(usd(amount)) > free) throw new Error(`the account can withdraw ${free} USDC from perps: ask for that or less (leave a few cents for HyperCore's own fee)`);
  await send(perps, `fromCore ${usd(amount)} USDC`, account, ABI.account, "fromCore", [amount, amount]);
} else if (step === "from-spot") {
  // Only the second half of from-core: USDC already in the account's spot balance on HyperCore, on to HyperEVM.
  // Hyperliquid takes 1 USDC from an account's first transfer out: ask for less than the spot balance by that and a little more.
  const amount = BigInt(Math.round(Number(arg ?? "5") * 1e6));
  await send(perps, `fromCore, from spot only: ${usd(amount)} USDC`, account, ABI.account, "fromCore", [0n, amount]);
} else if (step === "to-perps") {
  // USDC from the account's spot balance on HyperCore back to its perps balance (HyperCore's units: 8 decimals).
  const amount = BigInt(Math.round(Number(arg ?? "1") * 1e8));
  await send(perps, `sendToSelf spot to perps: ${Number(amount) / 1e8} USDC`, account, ABI.account, "sendToSelf", [4294967295, 0, amount]);
} else if (step === "home") {
  // All of it, less the gas fee that goes to the operator (none on the first deployment).
  const fee = (await perps.pub.readContract({ address: FACTORY, abi: ABI.factory, functionName: "gasFee" }).catch(() => 0n)) as bigint;
  const amount = (await balance(perps, USDC, account)) - fee;
  const least = (await perps.pub.readContract({ address: FACTORY, abi: ABI.factory, functionName: "minTransfer" }).catch(() => 5_000_000n)) as bigint;
  if (amount < least) throw new Error(`the account holds ${usd(amount + fee)} USDC on HyperEVM, under the least a transfer home sends (${usd(least)}): run from-core first, and wait a few seconds for it`);
  const q = await quote(999, 4663, USDC, USDG, amount, INBOX, encodeAbiParameters(parseAbiParameters("uint256"), [TOKEN_ID]));
  await send(perps, `sendHome ${usd(amount)} USDC`, account, ABI.account, "sendHome", [amount, q.outputAmount, q.exclusiveRelayer, q.quoteTimestamp, q.fillDeadline, q.exclusivity]);
} else if (step === "claim") await trade("claim from the inbox", ADAPTER, perpsParams({ home: true }));
else if (step === "sell") {
  const amount = (await home.pub.readContract({ address: GUARD, abi: ABI.guard, functionName: "credit", args: [tba, USDG, ROUTE] })) as bigint;
  await trade(`sell ${usd(amount)} USDG for ETH`, UNISWAP, uniswapParams(false, amount, await minOut(USDG, WETH, amount)));
} else if (step !== "status") throw new Error(`no such step: ${step}`);
await status();
