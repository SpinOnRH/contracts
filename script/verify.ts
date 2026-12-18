/**
 * Source verification on Sourcify, which Blockscout (Robinhood Chain's explorer) and other explorers
 * read: every contract the deployment files name, on each chain where it has its code.
 *
 *   forge build                                   # once: the artifacts say each contract's source and settings
 *   npm run verify                                # every contract in deployments/ not verified yet
 *   npm run verify -- --check                     # each one's state; verifies nothing
 *   npm run verify -- deployments/perps.json      # only these files (or folders)
 *
 * A contract is verified from the source in this checkout, with the optimizer settings its artifact
 * in out/ was built with (foundry.toml's compilation_restrictions), on each chain where its code has
 * the length of that build. Code of another length is an older version (or another contract the
 * deployer made at the same address on another chain): it is listed, not verified. Verify an older
 * version from a checkout of the commit it was deployed from (`git worktree add`, then
 * `forge verify-contract … --verifier sourcify` there). Sourcify reads the constructor arguments
 * from the creation transaction.
 *
 * The deploy scripts call verifyAfterDeploy() after a deploy that sends. A failure there is printed
 * and does not stop the script. NO_VERIFY=1 turns it off, and a file outside deployments/ (a
 * rehearsal's) is never verified.
 *
 * Settings: RPC_URL (Robinhood Chain), ARBITRUM_RPC_URL and HYPEREVM_RPC_URL, each else the public
 * one. The test network is read through its public RPC.
 */
import { spawnSync } from "node:child_process";
import {
  existsSync,
  readFileSync,
  readdirSync,
  realpathSync,
  statSync,
} from "node:fs";
import { basename, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createPublicClient, http, isAddress, type Hex } from "viem";

import { ROOT, setting } from "./env";

const SOURCIFY = "https://sourcify.dev/server/v2/contract";
const DEPLOYMENTS = join(ROOT, "deployments");

const rpcs = (): Record<number, string> => ({
  4663: setting("RPC_URL", "https://rpc.mainnet.chain.robinhood.com"),
  46630: "https://rpc.testnet.chain.robinhood.com",
  42161: setting("ARBITRUM_RPC_URL", "https://arb1.arbitrum.io/rpc"),
  999: setting("HYPEREVM_RPC_URL", "https://rpc.hyperliquid.xyz/evm"),
});

/** A contract's artifact in out/: its source path, its name and the optimizer runs it was built with. */
interface Built {
  source: string;
  name: string;
  runs: number;
  /** The length in bytes of its deployed code (immutables change no length). */
  size: number;
}

const builtByName = (() => {
  let index: Map<string, Built> | undefined;
  return () => {
    if (index) return index;
    index = new Map();
    const out = join(ROOT, "out");
    if (!existsSync(out))
      throw new Error(`missing ${out}: run "forge build" at the repo root`);
    for (const dir of readdirSync(out)) {
      if (!dir.endsWith(".sol")) continue;
      for (const file of readdirSync(join(out, dir))) {
        if (!file.endsWith(".json")) continue;
        const a = JSON.parse(readFileSync(join(out, dir, file), "utf8"));
        const target = a.metadata?.settings?.compilationTarget as
          Record<string, string> | undefined;
        const [source, name] = Object.entries(target ?? {})[0] ?? [];
        if (!source?.startsWith("src/") || !name) continue;
        const code = a.deployedBytecode?.object as string | undefined;
        if (!code || code === "0x") continue;
        index.set(name.toLowerCase(), {
          source,
          name,
          runs: a.metadata.settings.optimizer?.runs ?? 0,
          size: (code.length - 2) / 2,
        });
      }
    }
    return index;
  };
})();

/** foundry.toml's profiles by their optimizer runs: "default" and each additional one. */
const profileOf = (() => {
  let profiles: Map<number, string> | undefined;
  return (runs: number) => {
    if (!profiles) {
      const toml = readFileSync(join(ROOT, "foundry.toml"), "utf8");
      profiles = new Map();
      const base = toml.match(/^optimizer_runs\s*=\s*(\d+)/m);
      if (base) profiles.set(Number(base[1]), "default");
      for (const m of toml.matchAll(
        /\{\s*name\s*=\s*"([^"]+)"\s*,\s*optimizer_runs\s*=\s*(\d+)\s*\}/g,
      ))
        profiles.set(Number(m[2]), m[1]!);
    }
    return profiles.get(runs) ?? "default";
  };
})();

/** The USDG position venues are named by venue, not by contract (script/positions.ts). */
const venueContracts = (): Map<string, string> => {
  const text = readFileSync(join(ROOT, "script", "positions.ts"), "utf8");
  return new Map(
    [...text.matchAll(/name:\s*"([^"]+)"[^}]*?file:\s*"([^"]+)\.sol"/g)].map(
      (m) => [m[1]!.toLowerCase(), m[2]!],
    ),
  );
};

export interface Entry {
  file: string;
  /** Where in the file: "contracts.UniswapAdapter", "replaced.LongAdapter[0]"… */
  path: string;
  address: Hex;
  /** The contract the path names, if this checkout has its source. */
  built?: Built;
}

/** Every address in a deployment file, with the contract its key names. */
const entriesOf = (file: string): Entry[] => {
  const venues = venueContracts();
  const named = (segments: string[]) => {
    for (const s of [...segments].reverse()) {
      const key = s.replace(/\[\d+\]$/, "").toLowerCase();
      const built =
        builtByName().get(key) ??
        builtByName().get(venues.get(key)?.toLowerCase() ?? "");
      if (built) return built;
    }
    return undefined;
  };
  const found: Entry[] = [];
  const walk = (v: unknown, segments: string[]) => {
    if (typeof v === "string" && isAddress(v, { strict: false }))
      found.push({
        file,
        path: segments.join("."),
        address: v.toLowerCase() as Hex,
        built: named(segments),
      });
    else if (Array.isArray(v))
      v.forEach((x, i) =>
        walk(x, [...segments.slice(0, -1), `${segments.at(-1) ?? ""}[${i}]`]),
      );
    else if (v && typeof v === "object")
      for (const [k, x] of Object.entries(v)) walk(x, [...segments, k]);
  };
  walk(JSON.parse(readFileSync(file, "utf8")), []);
  return found;
};

/** The chains a file's contracts are on: a number that ends its name, else each chain is asked. */
const chainsOf = (file: string): number[] => {
  const m = basename(file).match(/(?:^|-)(\d+)\.json$/);
  return m ? [Number(m[1])] : [4663, 42161, 999];
};

const codeSize = async (chainId: number, address: Hex) => {
  const url = rpcs()[chainId];
  if (!url) return 0;
  try {
    const code = await createPublicClient({ transport: http(url) }).getCode({
      address,
    });
    // An account's EIP-7702 delegation (0xef0100 and an address) is not a contract of ours.
    if (!code || code.startsWith("0xef0100")) return 0;
    return (code.length - 2) / 2;
  } catch {
    return 0;
  }
};

/** Sourcify's match for the address: "exact_match", "match" (the metadata hash differs) or null. */
export const sourcifyMatch = async (chainId: number, address: Hex) => {
  const r = await fetch(`${SOURCIFY}/${chainId}/${address}`);
  if (r.status === 404) return null;
  if (!r.ok) throw new Error(`Sourcify answered ${r.status}`);
  return ((await r.json()) as { match: string | null }).match;
};

/** `forge verify-contract` on Sourcify; its last status or error line. */
const forgeVerify = (chainId: number, address: Hex, built: Built) => {
  const r = spawnSync(
    "forge",
    [
      "verify-contract",
      address,
      `${built.source}:${built.name}`,
      "--chain",
      String(chainId),
      "--verifier",
      "sourcify",
      "--compilation-profile",
      profileOf(built.runs),
      "--watch",
    ],
    { cwd: ROOT, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] },
  );
  const lines = `${r.stdout}\n${r.stderr}`
    .split("\n")
    .filter((l) => /status:|error|already/i.test(l));
  const status = lines.join(" ").match(/Status: `(\w+)`/)?.[1];
  return status
    ? { ok: true, note: status }
    : {
        ok: false,
        note: (lines.at(-1) ?? `forge exited ${r.status}`).trim(),
      };
};

const filesIn = (paths: string[]) =>
  paths.flatMap((p) =>
    statSync(p).isDirectory()
      ? readdirSync(p)
          .filter((f) => f.endsWith(".json"))
          .map((f) => join(p, f))
      : [p],
  );

/**
 * Verifies each contract of the files (or folders) on Sourcify where it is not yet, on each chain
 * where its code is the length of this checkout's build. Prints a line for each; never throws.
 */
export const verifyDeployments = async (
  paths: string[],
  { check = false, quiet = false } = {},
) => {
  // "other": a contract this checkout has no source for (a Safe, a registry, a retired version).
  const results: { state: "verified" | "failed" | "other"; line: string }[] =
    [];
  const say = (state: "verified" | "failed" | "other", line: string) => {
    results.push({ state, line });
    if (!quiet || state === "failed") console.log(`  ${line}`);
  };
  try {
    const seen = new Set<string>();
    for (const file of filesIn(paths)) {
      for (const e of entriesOf(file)) {
        const chains: { id: number; size: number }[] = [];
        for (const id of chainsOf(file)) {
          const size = await codeSize(id, e.address);
          if (size) chains.push({ id, size });
        }
        for (const { id, size } of chains) {
          const key = `${id}:${e.address}`;
          if (seen.has(key)) continue;
          seen.add(key);
          const label = `${id} ${e.address} ${e.built?.name ?? e.path} (${relative(ROOT, file)} ${e.path})`;
          const match = await sourcifyMatch(id, e.address);
          if (match) {
            say("verified", `${label}: verified (${match})`);
            continue;
          }
          if (!e.built) {
            say("other", `${label}: not verified; no source for it here`);
            continue;
          }
          // An older version, or another contract the same deployer made at this address on
          // another chain: this checkout's build cannot match it.
          if (size !== e.built.size) {
            say(
              "other",
              `${label}: not verified; its code is not this checkout's build`,
            );
            continue;
          }
          if (check) {
            say("failed", `${label}: not verified`);
            continue;
          }
          const r = forgeVerify(id, e.address, e.built);
          say(
            r.ok ? "verified" : "failed",
            `${label}: ${r.ok ? `verified now (${r.note})` : `not verified: ${r.note}`}`,
          );
        }
      }
    }
  } catch (err) {
    say("failed", `verification stopped: ${(err as Error).message}`);
  }
  return results;
};

/** After a deploy that sent: verify what the files name, unless NO_VERIFY or a rehearsal's files. */
export const verifyAfterDeploy = async (paths: string[]) => {
  if (setting("NO_VERIFY", "")) return;
  const real = paths.filter(
    (p) =>
      existsSync(p) &&
      !relative(realpathSync(DEPLOYMENTS), realpathSync(resolve(p))).startsWith(
        "..",
      ),
  );
  if (!real.length) return;
  console.log("\nSource verification (Sourcify):");
  const results = await verifyDeployments(real, { quiet: true });
  const failed = results.filter((r) => r.state === "failed").length;
  const verified = results.filter((r) => r.state === "verified").length;
  console.log(
    failed
      ? `  ${failed} not verified (above): npm run verify after a fix`
      : `  ${verified} verified`,
  );
};

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  const check = args.includes("--check");
  const files = args.filter((a) => !a.startsWith("--"));
  const results = await verifyDeployments(
    files.length ? files : [DEPLOYMENTS],
    {
      check,
    },
  );
  const count = (state: string) =>
    results.filter((r) => r.state === state).length;
  console.log(
    `${count("verified")} verified, ${count("failed")} not, ${count("other")} with no source here`,
  );
  if (count("failed")) process.exitCode = 1;
}
