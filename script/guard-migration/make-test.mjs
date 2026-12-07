import { readFileSync, writeFileSync } from "node:fs";
const d = JSON.parse(readFileSync(process.argv[2], "utf8"));
const held = d.credits.filter((c) => BigInt(c.balance) > 0n);
const ids = d.permitted.map((p) => p.id).join(", ");
const rows = held.map((c) => `        holdings.push(Holding(${c.id}, ${c.token}, ${c.route}, ${c.venue}, hex"${c.params.slice(2)}"));`).join("\n");
const enabled = d.permitted.filter((p) => p.active && p.expiresAt > d.time).length;
let src = readFileSync(process.argv[3], "utf8");
src = src.replace("__BLOCK__", String(d.block)).replace("__ENABLED__", String(enabled)).replace("__IDS__", ids).replace("__ROWS__", rows);
writeFileSync(process.argv[4], src);
