import { createPublicClient, http, parseAbi, parseAbiItem, decodeFunctionData } from "viem";
import { writeFileSync } from "node:fs";
const rpc = "https://rpc.mainnet.chain.robinhood.com";
const c = createPublicClient({ transport: http(rpc, { retryCount: 5, retryDelay: 1500 }) });
const GUARD = "0xc82694a63ccf7b65d911d2ad132159f8506d439b";
const SPINNERS = "0xcdbce79e9a7c6815e7e2926f410a92ab666fdfb5";
const MC = "0xcA11bde05977b3631167028862bE2a173976CA11";
const gAbi = parseAbi([
  "function registry() view returns (address)",
  "function accountImplementation() view returns (address)",
  "function limits(address,address) view returns (uint128 maxTradeWei, uint128 maxDailyWei, uint64 expiresAt)",
  "function spend(address) view returns (uint64 day, uint192 spentWei)",
  "function credit(address,address,bytes32) view returns (uint256)",
  "function trade(address account, address venue, bytes params) returns (int256)",
  "function tradeMany((address account, address venue, bytes params)[] trades) returns (bool[])",
]);
const sAbi = parseAbi(["function totalSupply() view returns (uint256)", "function ownerOf(uint256) view returns (address)", "function isActive(uint256) view returns (bool)"]);
const rAbi = parseAbi(["function account(address,bytes32,uint256,address,uint256) view returns (address)"]);
const aAbi = parseAbi(["function permissions(address,address) view returns (bool)", "function overrides(address,bytes4) view returns (address)", "function isLocked() view returns (bool)"]);
const vAbi = parseAbi(["function plan(address account, bytes params) view returns ((address target, uint256 value, bytes data)[] calls, (address token, bytes32 id, bool open) route)"]);
const eAbi = parseAbi(["function balanceOf(address) view returns (uint256)"]);
const registry = await c.readContract({ address: GUARD, abi: gAbi, functionName: "registry" });
const impl = await c.readContract({ address: GUARD, abi: gAbi, functionName: "accountImplementation" });
const total = Number(await c.readContract({ address: SPINNERS, abi: sAbi, functionName: "totalSupply" }));
const block = await c.getBlock();
const blockNumber = block.number;
const mc = (contracts) => c.multicall({ contracts, multicallAddress: MC, allowFailure: true, blockNumber });
const rows = [];
for (let i = 1; i <= total; i += 150) {
  const part = []; for (let k = i; k < i + 150 && k <= total; k++) part.push(BigInt(k));
  const r1 = await mc(part.flatMap((id) => [
    { address: SPINNERS, abi: sAbi, functionName: "ownerOf", args: [id] },
    { address: SPINNERS, abi: sAbi, functionName: "isActive", args: [id] },
    { address: registry, abi: rAbi, functionName: "account", args: [impl, "0x" + "00".repeat(32), 4663n, SPINNERS, id] },
  ]));
  const live = part.map((id, k) => ({ id, owner: r1[3 * k].result, active: r1[3 * k + 1].result, account: r1[3 * k + 2].result })).filter((x) => x.owner);
  const r2 = await mc(live.flatMap((x) => [
    { address: GUARD, abi: gAbi, functionName: "limits", args: [x.account, x.owner] },
    { address: x.account, abi: aAbi, functionName: "permissions", args: [x.owner, GUARD] },
    { address: GUARD, abi: gAbi, functionName: "spend", args: [x.account] },
    { address: x.account, abi: aAbi, functionName: "overrides", args: [x.owner, "0x00000000"] },
    { address: x.account, abi: aAbi, functionName: "isLocked" },
  ]));
  live.forEach((x, k) => {
    const l = r2[5 * k].result, p = r2[5 * k + 1], s = r2[5 * k + 2].result, o = r2[5 * k + 3], lk = r2[5 * k + 4];
    rows.push({ ...x, limits: l, permitted: p.status === "success" ? p.result : null, spend: s, override: o.status === "success" ? o.result : null, locked: lk.status === "success" ? lk.result : null });
  });
}
const permitted = rows.filter((r) => r.permitted === true);
const codeOwners = [];
for (const r of permitted) { const code = await c.getCode({ address: r.owner, blockNumber }); if (code && code !== "0x") codeOwners.push({ id: Number(r.id), bytes: (code.length - 2) / 2 }); }
console.log("block", Number(blockNumber), "permitted", permitted.length, "ids", permitted.map((r) => Number(r.id)).join(","));
console.log("receive override set (all wallets):", rows.filter((r) => r.override && r.override !== "0x0000000000000000000000000000000000000000").length, "| locked among permitted:", permitted.filter((r) => r.locked).length, "| holders with code among permitted:", JSON.stringify(codeOwners));
// Trades through the guard: the last blocks, in ranges.
const traded = parseAbiItem("event Traded(address indexed account, address indexed venue, int256 ethDelta, uint256 fee, uint256 gasRefund)");
const accounts = new Map(permitted.map((r) => [r.account.toLowerCase(), r]));
const seen = new Map();
let to = blockNumber, step = 200000n, done = 0n, span = blockNumber - 102619000n, logsN = 0;
while (done < span) {
  const from = to - step + 1n;
  let logs;
  try { logs = await c.getLogs({ address: GUARD, event: traded, fromBlock: from, toBlock: to }); }
  catch (e) { if (step > 2000n) { step /= 4n; continue; } throw e; }
  logsN += logs.length;
  for (const l of logs) { const a = l.args.account.toLowerCase(); if (!accounts.has(a)) continue; const k = a + l.args.venue.toLowerCase(); const cur = seen.get(k) ?? []; if (!cur.includes(l.transactionHash)) { cur.push(l.transactionHash); seen.set(k, cur); } }
  done += step; to = from - 1n;
}
console.log("Traded logs read:", logsN, "account+venue pairs:", seen.size, "range step", String(step));
const credits = new Map();
for (const [k, hashes] of seen) {
  for (const h of hashes) {
    const tx = await c.getTransaction({ hash: h });
    let d; try { d = decodeFunctionData({ abi: gAbi, data: tx.input }); } catch { continue; }
    const trades = d.functionName === "trade" ? [{ account: d.args[0], venue: d.args[1], params: d.args[2] }] : d.args[0];
    for (const t of trades) {
      if (!accounts.has(t.account.toLowerCase())) continue;
      try {
        const [, route] = await c.readContract({ address: t.venue, abi: vAbi, functionName: "plan", args: [t.account, t.params], blockNumber });
        if (route.token === "0x0000000000000000000000000000000000000000") continue;
        const key = [t.account, route.token, route.id].join("|").toLowerCase();
        if (credits.has(key)) continue;
        const [cr, bal] = await Promise.all([
          c.readContract({ address: GUARD, abi: gAbi, functionName: "credit", args: [t.account, route.token, route.id], blockNumber }),
          c.readContract({ address: route.token, abi: eAbi, functionName: "balanceOf", args: [t.account], blockNumber }),
        ]);
        credits.set(key, { id: Number(accounts.get(t.account.toLowerCase()).id), account: t.account, token: route.token, route: route.id, open: route.open, credit: cr, balance: bal, venue: t.venue, params: t.params });
      } catch {}
    }
  }
}
const withCredit = [...credits.values()].filter((x) => x.credit > 0n);
console.log("routes seen:", credits.size, "with credit > 0:", withCredit.length, "of which the wallet still holds the tokens:", withCredit.filter((x) => x.balance > 0n).length);
const out = { block: Number(blockNumber), time: Number(block.timestamp), permitted: permitted.map((r) => ({ id: Number(r.id), owner: r.owner, account: r.account, active: r.active, maxTradeWei: String(r.limits[0]), maxDailyWei: String(r.limits[1]), expiresAt: Number(r.limits[2]), spendDay: Number(r.spend[0]), spentWei: String(r.spend[1]) })), credits: withCredit.map((x) => ({ ...x, credit: String(x.credit), balance: String(x.balance) })) };
writeFileSync(process.argv[2], JSON.stringify(out, null, 1));
