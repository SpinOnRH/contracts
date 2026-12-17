#!/usr/bin/env bash
# A rehearsal of script/deploy-books.ts on a local fork of Robinhood Chain. The fork keeps chain
# id 4663, so the rehearsal never uses a real key: it makes a deployer key of its own, and acts as
# the guard's admin on the fork by impersonation. The deployment files it reads and writes are a
# copy. Nothing is sent to a real chain.
#
#   forge build && bash script/deploy-books-rehearse.sh
#
# It runs the dry run, the deployment, the deployment again (nothing may be sent a second time),
# then the admin's addVenue, and checks the adapter's settings.
set -euo pipefail
cd "$(dirname "$0")/.."

UPSTREAM="${RPC_URL:-$(grep -E '^RPC_URL=' .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')}"
[ -n "$UPSTREAM" ] || { echo "set RPC_URL"; exit 1; }
PORT=18549
if lsof -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then echo "port $PORT is in use"; exit 1; fi
TMP=$(mktemp -d)
anvil --fork-url "$UPSTREAM" --port $PORT --silent &
ANVIL=$!
trap 'kill $ANVIL 2>/dev/null || true; rm -rf "$TMP"' EXIT
export RPC_URL=http://127.0.0.1:$PORT
for _ in $(seq 1 60); do cast chain-id --rpc-url $RPC_URL >/dev/null 2>&1 && break; sleep 0.5; done
[ "$(cast chain-id --rpc-url $RPC_URL)" = 4663 ] || { echo "the fork did not start"; exit 1; }
# A block of the fork's own: a call at the forked block itself fails on a chain with no blob fields.
cast rpc evm_mine --rpc-url $RPC_URL >/dev/null

cp -R deployments "$TMP/deployments"
export DEPLOYMENTS_DIR="$TMP/deployments"
read -r DEPLOYER_KEY DEPLOYER <<<"$(node --import tsx -e 'import("viem/accounts").then(({generatePrivateKey,privateKeyToAccount})=>{const k=generatePrivateKey();console.log(k+" "+privateKeyToAccount(k).address)})')"
export DEPLOYER_KEY DEPLOYER_PRIVATE_KEY="$DEPLOYER_KEY"
cast rpc anvil_setBalance "$DEPLOYER" 0xde0b6b3a7640000 --rpc-url $RPC_URL >/dev/null

step() { printf '\n=== %s\n' "$*"; }
field() { node -e 'const d=require(process.argv[1]);console.log(d.contracts[process.argv[2]]??"")' "$DEPLOYMENTS_DIR/4663.json" "$1"; }
same() { [ "$(echo "$1" | tr 'A-F' 'a-f')" = "$(echo "$2" | tr 'A-F' 'a-f')" ] || { echo "FAILED: $3: $1 is not $2"; exit 1; }; }

step "the dry run"
node --import tsx script/deploy-books.ts
[ -z "$(field BooksAdapter)" ] || { echo "FAILED: the dry run wrote the file"; exit 1; }

step "the deployment"
node --import tsx script/deploy-books.ts --send
ADAPTER=$(field BooksAdapter)
GUARD=$(field SpinBotGuardV2)
[ -n "$ADAPTER" ] || { echo "FAILED: no BooksAdapter in the file"; exit 1; }
GUARD_ADMIN=$(cast call "$GUARD" 'admin()(address)' --rpc-url $RPC_URL)

step "again: nothing is sent a second time"
BEFORE=$(cast nonce "$DEPLOYER" --rpc-url $RPC_URL)
node --import tsx script/deploy-books.ts --send
[ "$(cast nonce "$DEPLOYER" --rpc-url $RPC_URL)" = "$BEFORE" ] || { echo "FAILED: the second run sent a transaction"; exit 1; }
same "$(field BooksAdapter)" "$ADAPTER" "the kept adapter"

step "the adapter's settings"
same "$(cast call "$ADAPTER" 'admin()(address)' --rpc-url $RPC_URL)" "$GUARD_ADMIN" "its admin"
same "$(cast call "$ADAPTER" 'treasury()(address)' --rpc-url $RPC_URL)" 0x6d5dc628dAf2C6608D9DE1C9Af19564D36f46Fbf "its treasury"
same "$(cast call "$ADAPTER" 'factory()(address)' --rpc-url $RPC_URL)" 0xa2f8a664ff3cB5c6117fD7005Ac243DB86B4c01f "its factory"
same "$(cast call "$ADAPTER" 'weth()(address)' --rpc-url $RPC_URL)" 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73 "its wrapped ETH"
same "$(cast call "$ADAPTER" 'uniswap()(address)' --rpc-url $RPC_URL)" "$(field UniswapAdapter)" "its UniswapAdapter"
[ "$(cast call "$GUARD" 'isVenue(address)(bool)' "$ADAPTER" --rpc-url $RPC_URL)" = false ] || { echo "FAILED: a venue before the admin's call"; exit 1; }
[ "$(cast call "$(field SpinBotGuard)" 'isVenue(address)(bool)' "$ADAPTER" --rpc-url $RPC_URL)" = false ] || { echo "FAILED: a venue of the first guard"; exit 1; }

step "the guard's admin adds the venue (by impersonation on the fork)"
cast rpc anvil_impersonateAccount "$GUARD_ADMIN" --rpc-url $RPC_URL >/dev/null
cast rpc anvil_setBalance "$GUARD_ADMIN" 0xde0b6b3a7640000 --rpc-url $RPC_URL >/dev/null
cast send "$GUARD" 'addVenue(address)' "$ADAPTER" --from "$GUARD_ADMIN" --unlocked --rpc-url $RPC_URL >/dev/null
[ "$(cast call "$GUARD" 'isVenue(address)(bool)' "$ADAPTER" --rpc-url $RPC_URL)" = true ] || { echo "FAILED: not a venue after the admin's call"; exit 1; }
node --import tsx script/deploy-books.ts --send | tail -1

step "an adapter the file names that is not this build, and a venue: a new one is deployed, and the old one's removal is proposed"
node -e 'const f=process.argv[1];const d=require(f);d.contracts.BooksAdapter=d.contracts.UniswapAdapter;require("fs").writeFileSync(f,JSON.stringify(d,null,2)+"\n")' "$DEPLOYMENTS_DIR/4663.json"
OUT=$(node --import tsx script/deploy-books.ts --send)
echo "$OUT" | grep -q "is replaced" || { echo "FAILED: the replaced adapter was not named"; exit 1; }
echo "$OUT" | grep -q "removeVenue(address)\" $(field UniswapAdapter | tr 'A-F' 'a-f')\|removeVenue(address)\" $(field UniswapAdapter)" || echo "$OUT" | grep -qi "removeVenue" || { echo "FAILED: no removeVenue proposal"; exit 1; }
NEW=$(field BooksAdapter)
[ "$(echo "$NEW" | tr 'A-F' 'a-f')" != "$(field UniswapAdapter | tr 'A-F' 'a-f')" ] || { echo "FAILED: no new adapter in the file"; exit 1; }
echo "$OUT" | grep -E "replaced|removeVenue|BooksAdapter 0x" | cut -c1-160

printf '\nthe rehearsal passed\n'
