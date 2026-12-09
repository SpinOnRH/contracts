#!/usr/bin/env bash
# A rehearsal of script/deploy-review.ts on a local fork of Robinhood Chain. The fork keeps chain
# id 4663 (a Spinner's account answers only on its own chain), so the rehearsal never uses a real
# key: it makes keys of its own, and gives its deployer the admin roles on the fork by
# impersonation. The deployment files it reads and writes are a copy. Nothing is sent to a real
# chain.
#
#   forge build && bash script/deploy-review-rehearse.sh
#
# It runs the dry run, the deployment, the deployment again (nothing may be sent a second time),
# script/deploy-review-check.ts (settings, a holder's move, trades through both guards), the path
# where the admin is another address (the proposals are printed), --retire, and the dry run of
# script/safe.ts move, which must name each new contract's role.
set -euo pipefail
cd "$(dirname "$0")/.."

UPSTREAM="${RPC_URL:-$(grep -E '^RPC_URL=' .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')}"
[ -n "$UPSTREAM" ] || { echo "set RPC_URL"; exit 1; }
PORT=18548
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
key() { node --import tsx -e 'import("viem/accounts").then(({generatePrivateKey,privateKeyToAccount})=>{const k=generatePrivateKey();console.log(k+" "+privateKeyToAccount(k).address)})'; }
read -r DEPLOYER_KEY DEPLOYER <<<"$(key)"
read -r COSIGNER_KEY COSIGNER_ADDRESS <<<"$(key)"
read -r _ GUARDIAN_ADDRESS <<<"$(key)"
read -r _ OTHER_ADMIN <<<"$(key)"
export DEPLOYER_KEY DEPLOYER_PRIVATE_KEY="$DEPLOYER_KEY" COSIGNER_KEY COSIGNER_ADDRESS GUARDIAN_ADDRESS

step() { printf '\n=== %s\n' "$*"; }
fail() { echo "FAILED: $*"; exit 1; }
addr() { node -e 'const j=require(process.argv[1]);console.log(process.argv[2].split(".").reduce((o,k)=>o?.[k],j)??"")' "$DEPLOYMENTS_DIR/$1" "$2"; }
GUARD=$(addr 4663.json contracts.SpinBotGuard)
VAULTS=$(addr 4663.json contracts.SpinnerCreatorVaults)
REAL_ADMIN=$(cast call "$GUARD" 'admin()(address)' --rpc-url $RPC_URL)
as_admin() { # from, contract, new admin
  cast rpc anvil_setBalance "$1" 0x8AC7230489E80000 --rpc-url $RPC_URL >/dev/null
  cast rpc anvil_impersonateAccount "$1" --rpc-url $RPC_URL >/dev/null
  cast send "$2" 'setAdmin(address)' "$3" --from "$1" --unlocked --rpc-url $RPC_URL >/dev/null
  cast rpc anvil_stopImpersonatingAccount "$1" --rpc-url $RPC_URL >/dev/null
}
cast rpc anvil_setBalance "$DEPLOYER" 0x8AC7230489E80000 --rpc-url $RPC_URL >/dev/null
as_admin "$REAL_ADMIN" "$GUARD" "$DEPLOYER"
as_admin "$REAL_ADMIN" "$VAULTS" "$DEPLOYER"
deploy() { node --import tsx script/deploy-review.ts "$@"; }

step "1. The dry run"
deploy | tee "$TMP/dry.txt" | grep -E "^[0-9A-Za-z]|to deploy|to send" | cut -c1-150
grep -q "nothing sent" "$TMP/dry.txt" || fail "the dry run sent"
[ "$(addr 4663.json contracts.SpinBotGuardV2)" = "" ] || fail "the dry run wrote a file"

step "2. The deployment"
deploy --send | tee "$TMP/send.txt" | cut -c1-170
OLD_UNISWAP=$(addr 4663.json replaced.UniswapAdapter.2)
[ -n "$OLD_UNISWAP" ] || OLD_UNISWAP=$(node -e 'const j=require(process.argv[1]);console.log(j.replaced.UniswapAdapter.at(-1))' "$DEPLOYMENTS_DIR/4663.json")

step "3. The deployment again: nothing to send"
deploy --send > "$TMP/again.txt"
if grep -E ": deployed 0x|: sent$" "$TMP/again.txt"; then fail "the second run sent"; fi
echo "  ok: $(grep -c ": kept 0x" "$TMP/again.txt") contracts kept, $(grep -c "already so" "$TMP/again.txt") settings already so"

step "4. The checks"
node --import tsx script/deploy-review-check.ts

step "5. With another admin on the deployed guard: the proposals are printed, nothing is sent there"
as_admin "$DEPLOYER" "$GUARD" "$OTHER_ADMIN"
deploy --send --retire > "$TMP/other.txt"
grep -A3 "For the admin" "$TMP/other.txt" | cut -c1-170 || fail "no proposals printed"
[ "$(cast call "$GUARD" 'isVenue(address)(bool)' "$OLD_UNISWAP" --rpc-url $RPC_URL)" = true ] || fail "the earlier adapter was removed by another address than the admin"
as_admin "$OTHER_ADMIN" "$GUARD" "$DEPLOYER"

step "6. --retire: the earlier adapters are venues of the deployed guard no longer"
deploy --send --retire | grep -E "removeVenue" | cut -c1-150
[ "$(cast call "$GUARD" 'isVenue(address)(bool)' "$OLD_UNISWAP" --rpc-url $RPC_URL)" = false ] || fail "the earlier UniswapAdapter is still a venue"
[ "$(cast call "$GUARD" 'isVenue(address)(bool)' "$(addr 4663.json contracts.UniswapAdapter)" --rpc-url $RPC_URL)" = true ] || fail "the new UniswapAdapter is not a venue"
deploy --send --retire > "$TMP/retired.txt"
if grep -E ": deployed 0x|: sent$" "$TMP/retired.txt"; then fail "a run after --retire sent"; fi
echo "  ok: a run after --retire sends nothing"

step "7. script/safe.ts finds each new contract's role (its dry run of the move)"
SAFE_SIGNER_KEY="$COSIGNER_KEY" node --import tsx script/safe.ts move --chain robinhood > "$TMP/move.txt"
for name in SpinBotGuardV2 UniswapAdapter UpAdapter FoboAdapter LongAdapter PairLaunchAdapter CallputAdapter HyperliquidAdapter AtlasAdapter SpinPositions \
  positions.steakhouse positions.spark positions.uniswap-v3 positions.fables positions.up-weth positions.nvda positions.gld positions.coin positions.ausd; do
  grep -qE "^    $name\.setAdmin\(Safe\): to send" "$TMP/move.txt" || { cat "$TMP/move.txt"; fail "the move does not name $name"; }
done
if grep -q "NOT MOVED" "$TMP/move.txt"; then cat "$TMP/move.txt"; fail "a role cannot move"; fi
echo "  ok: the move names the new guard, the 8 adapters, SpinPositions and its 9 venues ($(grep -c 'to send' "$TMP/move.txt") calls in all)"

printf '\nThe rehearsal passed.\n'
