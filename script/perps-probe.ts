/**
 * What HyperCore does with a contract's own account, on HyperEVM testnet (998), with the exact
 * actions SpinPerpsAccount sends: a deposit through Circle's CoreDepositWallet, an API wallet and a
 * builder fee approval through CoreWriter, and USDC back to the contract on HyperEVM.
 *
 *   forge build
 *   DEPLOYER_KEY=… node --import tsx script/perps-probe.ts <step>
 *
 * Steps, in order (each reads the state the last one left in deployments/perps-probe-998.json):
 * deploy, deposit, setup, home, sweep, state.
 */
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";

import {
  concatHex,
  createPublicClient,
  createWalletClient,
  defineChain,
  encodeAbiParameters,
  erc20Abi,
  formatEther,
  formatUnits,
  http,
  parseAbiParameters,
  type Abi,
  type Address,
  type Hex,
} from "viem";
import { generatePrivateKey, privateKeyToAccount } from "viem/accounts";

import { ROOT, setting } from "./env";

const RPC = "https://rpc.hyperliquid-testnet.xyz/evm";
const INFO = "https://api.hyperliquid-testnet.xyz/info";
const USDC: Address = "0x2B3370eE501B4a559b57D449569354196457D8Ab";
const CORE_DEPOSIT_WALLET: Address = "0x0b80659a4076e9e93c7dbe0f10675a16a3e5c206";
const USDC_SYSTEM: Address = "0x2000000000000000000000000000000000000000";
const BUILDER: Address = "0x01cDf3f5E76E72EAC2b634535c281Ae680696B26";
const STATE = join(ROOT, "deployments", "perps-probe-998.json");

const hex = (k: string) => (k.startsWith("0x") ? k : `0x${k}`) as Hex;
const chain = defineChain({
  id: 998,
  name: "HyperEVM testnet",
  nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: { default: { http: [RPC] } },
});
const deployer = privateKeyToAccount(hex(setting("DEPLOYER_KEY")));
const pub = createPublicClient({ chain, transport: http(RPC) });
const wallet = createWalletClient({ account: deployer, chain, transport: http(RPC) });
const artifact = JSON.parse(
  readFileSync(join(ROOT, "out", "CoreProbe.sol", "CoreProbe.json"), "utf8"),
) as { abi: Abi; bytecode: { object: Hex } };

const state: { probe?: Address; agent?: Address } = existsSync(STATE)
  ? JSON.parse(readFileSync(STATE, "utf8"))
  : {};
const save = () => writeFileSync(STATE, JSON.stringify(state, null, 2) + "\n");

/** A HyperCore action as SpinPerpsAccount encodes it: version 1, the id in three bytes, the fields. */
const action = (id: number, types: string, values: readonly unknown[]): Hex =>
  concatHex([
    "0x01",
    `0x${id.toString(16).padStart(6, "0")}`,
    encodeAbiParameters(parseAbiParameters(types), values as never),
  ]);

const info = async (body: object) =>
  (await fetch(INFO, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  }).then((r) => r.json())) as any;

const show = async () => {
  const p = state.probe;
  console.log(
    `deployer ${deployer.address}: ${formatEther(await pub.getBalance({ address: deployer.address }))} HYPE, ${formatUnits(await pub.readContract({ address: USDC, abi: erc20Abi, functionName: "balanceOf", args: [deployer.address] }), 6)} USDC`,
  );
  if (!p) return;
  const [evm, perps, spot, agents, builderFee] = await Promise.all([
    pub.readContract({ address: USDC, abi: erc20Abi, functionName: "balanceOf", args: [p] }),
    info({ type: "clearinghouseState", user: p }),
    info({ type: "spotClearinghouseState", user: p }),
    info({ type: "extraAgents", user: p }),
    info({ type: "maxBuilderFee", user: p, builder: BUILDER }),
  ]);
  console.log(
    `probe ${p}: HyperEVM ${formatUnits(evm, 6)} USDC; HyperCore perps value ${perps?.marginSummary?.accountValue} (withdrawable ${perps?.withdrawable}), spot ${JSON.stringify((spot?.balances ?? []).map((b: any) => `${b.coin} ${b.total}`))}; agents ${JSON.stringify(agents)}; builder fee approved ${JSON.stringify(builderFee)}`,
  );
};

const send = async (label: string, request: Parameters<typeof wallet.writeContract>[0]) => {
  const hash = await wallet.writeContract(request);
  const r = await pub.waitForTransactionReceipt({ hash });
  console.log(`${label}: ${r.status}, gas ${r.gasUsed}, ${hash}`);
  if (r.status !== "success") throw new Error(`${label} reverted`);
};
const probeCall = (functionName: string, args: unknown[]) =>
  ({ address: state.probe!, abi: artifact.abi, functionName, args, account: deployer, chain }) as never;

const step = process.argv[2] ?? "state";
if (step === "deploy") {
  if (state.probe) throw new Error(`already deployed: ${state.probe}`);
  const hash = await wallet.deployContract({ abi: artifact.abi, bytecode: artifact.bytecode.object });
  const r = await pub.waitForTransactionReceipt({ hash });
  console.log(`deploy: ${r.status}, gas ${r.gasUsed}, ${hash}`);
  state.probe = r.contractAddress!;
  save();
} else if (step === "deposit") {
  // 12 USDC to the probe, then into its HyperCore perps balance (dex 0), as SpinPerpsAccount.toCore.
  await send("USDC to the probe", { address: USDC, abi: erc20Abi, functionName: "transfer", args: [state.probe!, 12_000_000n], account: deployer, chain });
  await send("deposit to HyperCore perps", probeCall("deposit", [USDC, CORE_DEPOSIT_WALLET, 12_000_000n, 0]));
} else if (step === "fund") {
  // The rest of the deployer's USDC to the probe, for the deposits below.
  const all = await pub.readContract({ address: USDC, abi: erc20Abi, functionName: "balanceOf", args: [deployer.address] });
  await send("USDC to the probe", { address: USDC, abi: erc20Abi, functionName: "transfer", args: [state.probe!, all], account: deployer, chain });
} else if (step === "spot" || step === "perps") {
  // A deposit of the amount given (USDC) to the spot balance, or to the main perps dex.
  const amount = BigInt(Math.round(Number(process.argv[3] ?? "3") * 1e6));
  await send(`deposit ${process.argv[3] ?? "3"} USDC to HyperCore ${step}`, probeCall("deposit", [USDC, CORE_DEPOSIT_WALLET, amount, step === "spot" ? 4294967295 : 0]));
} else if (step === "eoa") {
  // The same deposit to spot from the deployer itself (not a contract), to compare.
  const amount = BigInt(Math.round(Number(process.argv[3] ?? "2") * 1e6));
  await send("approve", { address: USDC, abi: erc20Abi, functionName: "approve", args: [CORE_DEPOSIT_WALLET, amount], account: deployer, chain });
  await send(`the deployer deposits ${process.argv[3] ?? "2"} USDC to HyperCore spot`, {
    address: CORE_DEPOSIT_WALLET,
    abi: [{ type: "function", name: "deposit", stateMutability: "nonpayable", inputs: [{ name: "amount", type: "uint256" }, { name: "destinationDex", type: "uint32" }], outputs: [] }],
    functionName: "deposit",
    args: [amount, 4294967295],
    account: deployer,
    chain,
  });
} else if (step === "setup") {
  // As SpinPerpsAccount.setUp: the API wallet (9), then the builder's fee (12).
  state.agent ??= privateKeyToAccount(generatePrivateKey()).address;
  save();
  await send("add the API wallet and approve the builder fee", probeCall("cores", [[
    action(9, "address, string", [state.agent, ""]),
    action(12, "uint64, address", [100n, BUILDER]),
  ]]));
} else if (step === "home") {
  // As SpinPerpsAccount.fromCore(5e6, 5e6): perps to spot (7), then spot to HyperEVM (6), in one transaction.
  await send("perps to spot, then spot to HyperEVM", probeCall("cores", [[
    action(7, "uint64, bool", [5_000_000n, false]),
    action(6, "address, uint64, uint64", [USDC_SYSTEM, 0n, 500_000_000n]),
  ]]));
} else if (step === "sweep") {
  await send("USDC back to the deployer", probeCall("sweep", [USDC]));
}
await show();
