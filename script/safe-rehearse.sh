#!/usr/bin/env bash
# A rehearsal of the move to the admin Safe, on local forks of the three chains. Each fork has a
# chain id of its own, so no signature made here is good on a real chain. Nothing is sent to a
# real chain and nothing is written to deployments/.
#
#   forge build && bash script/safe-rehearse.sh
#
# It reads the roles, deploys the Safe, moves each role, and then checks: the deployer holds no
# role and cannot call an admin function; the guard's settings are as before; an admin call goes
# through with the two signatures (propose, execute) on each chain; and a changed, repeated or
# out-of-turn proposal is refused. Settings as script/safe.ts.
set -euo pipefail
cd "$(dirname "$0")/.."

from_env() { # NAME [fallback]: the environment, else .env, else the fallback
  local v="${!1:-}"
  [ -n "$v" ] || v=$(grep -E "^$1=" .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' || true)
  echo "${v:-${2:-}}"
}
HOME_RPC=$(from_env RPC_URL)
ARB_RPC=$(from_env ARBITRUM_RPC_URL https://arb1.arbitrum.io/rpc)
HYPER_RPC=$(from_env HYPEREVM_RPC_URL https://rpc.hyperliquid.xyz/evm)
[ -n "$HOME_RPC" ] || { echo "set RPC_URL"; exit 1; }

PIDS=()
TMP=$(mktemp -d)
trap 'for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null || true; done' EXIT
fork() { # url port chain-id
  if lsof -iTCP:"$2" -sTCP:LISTEN >/dev/null 2>&1; then echo "port $2 is in use"; exit 1; fi
  anvil --fork-url "$1" --port "$2" --chain-id "$3" --silent &
  PIDS+=($!)
  for _ in $(seq 1 60); do
    if cast chain-id --rpc-url "http://127.0.0.1:$2" >/dev/null 2>&1; then
      # A block of the fork's own: a call at the forked block itself fails on a chain with no blob fields.
      cast rpc evm_mine --rpc-url "http://127.0.0.1:$2" >/dev/null
      return 0
    fi
    sleep 0.5
  done
  echo "the fork on port $2 did not start"; exit 1
}
fork "$HOME_RPC" 18545 314663
fork "$ARB_RPC" 18546 3142161
fork "$HYPER_RPC" 18547 314999
export RPC_URL=http://127.0.0.1:18545 ARBITRUM_RPC_URL=http://127.0.0.1:18546 HYPEREVM_RPC_URL=http://127.0.0.1:18547

safe() { node --import tsx script/safe.ts "$@" --fork; }
step() { printf '\n=== %s\n' "$*"; }
ok() { echo "  ok: $*"; }
fail() { echo "  FAILED: $*"; exit 1; }
refused() { # description, then a command that must fail
  local what=$1; shift
  if out=$("$@" 2>&1); then echo "$out"; fail "$what: was not refused"; fi
  ok "$what: refused ($(echo "$out" | grep -m1 -E '^[A-Za-z]*Error:' | cut -c1-120))"
}
addr() { node -e 'const j=require("./deployments/"+process.argv[1]);console.log(process.argv[2].split(".").reduce((o,k)=>o[k],j))' "$1" "$2"; }
r() { cast call "$@" 2>&1; }

GUARD=$(addr 4663.json contracts.SpinBotGuard)
SPINNERS=$(addr 4663.json contracts.Spinners)
DEPLOYER=$(addr 4663.json deployer)
OPERATOR=$(addr 4663.json operators.0)
ATLAS=$(addr atlas.json SpinAtlasFactory)
PERPS=$(addr perps.json SpinPerpsFactory)
guard_settings() {
  for f in "collection()(address)" "treasury()(address)" "feeBps()(uint16)" "gasOverhead()(uint32)" "batchGasOverhead()(uint32)" "maxGasPrice()(uint256)" "maxGasRefund()(uint256)" "paused()(bool)"; do
    echo "$f $(r "$GUARD" "$f" --rpc-url $RPC_URL)"
  done
  echo "operator $(r "$GUARD" 'isOperator(address)(bool)' "$OPERATOR" --rpc-url $RPC_URL)"
  for v in UniswapAdapter PonsAdapter FoboAdapter CallputAdapter; do
    echo "venue $v $(r "$GUARD" 'isVenue(address)(bool)' "$(addr 4663.json contracts.$v)" --rpc-url $RPC_URL)"
  done
  echo "supply $(r "$SPINNERS" 'totalSupply()(uint256)' --rpc-url $RPC_URL)"
}

step "1. The roles before"
safe roles | tee "$TMP/before.txt" | tail -1
BEFORE=$(guard_settings)

step "2. The plan (nothing sent)"
safe create
safe move | tail -3

step "3. A role cannot move before the Safe is ready"
refused "move before create" safe move --send

step "4. Create the Safe on each chain"
safe create --send
safe create --send | grep -c "both keys have executed" | grep -qx 3 && ok "create again: nothing to do on the 3 chains"

step "5. Move each role"
safe move --send | grep -vE "^    (0x|[A-Za-z.0-9-]+\.(setAdmin|transferOwnership)\(Safe\): 0x)" | grep -vE "^  [A-Za-z]" || true
safe move --send | grep -E "to move|done"

step "6. The roles after"
safe roles | tee "$TMP/after.txt" | grep -E "^[A-Z]|roles? with"
grep -q "^0 roles with the deployer" "$TMP/after.txt" && ok "the deployer holds no role" || fail "the deployer holds a role"
MOVED=$(grep -c "admin Safe\|owner Safe" "$TMP/after.txt")
HELD=$(grep -c "^  \* " "$TMP/before.txt")
[ "$MOVED" = "$HELD" ] && ok "$MOVED roles are the Safe's (the deployer held $HELD)" || fail "$MOVED moved of $HELD"
[ "$(guard_settings)" = "$BEFORE" ] && ok "the guard's settings, operator, venues and the supply are as before" || fail "a setting changed"

step "7. The deployer alone cannot act"
refused "guard.setPaused from the deployer" cast call "$GUARD" "setPaused(bool)" true --from "$DEPLOYER" --rpc-url $RPC_URL
refused "Spinners.setMintOpen from the deployer" cast call "$SPINNERS" "setMintOpen(bool)" false --from "$DEPLOYER" --rpc-url $RPC_URL
refused "SpinAtlasFactory.setOperator from the deployer" cast call "$ATLAS" "setOperator(address,bool)" "$DEPLOYER" true --from "$DEPLOYER" --rpc-url $ARBITRUM_RPC_URL
refused "SpinPerpsFactory.setOperator from the deployer" cast call "$PERPS" "setOperator(address,bool)" "$DEPLOYER" true --from "$DEPLOYER" --rpc-url $HYPEREVM_RPC_URL

step "8. An admin call with the two signatures, on each chain"
file_of() { grep -oE '/[^ ]*safe-tx\.local/[^ ]*\.json' | head -1; }
F=$(safe propose robinhood SpinBotGuard "setPaused(bool)" true | tee /dev/stderr | file_of)
[ "$(r "$GUARD" 'paused()(bool)' --rpc-url $RPC_URL)" = false ] && ok "one signature changes nothing" || fail "paused after one signature"
safe execute "$F" | tail -1
[ "$(r "$GUARD" 'paused()(bool)' --rpc-url $RPC_URL)" = false ] && ok "execute without --send sends nothing" || fail "paused after a dry run"
safe execute "$F" --send | tail -1
[ "$(r "$GUARD" 'paused()(bool)' --rpc-url $RPC_URL)" = true ] && ok "the guard is paused" || fail "not paused"
refused "the same file again" safe execute "$F" --send

F=$(safe propose robinhood SpinBotGuard "setPaused(bool)" false | file_of)
G=$(safe propose robinhood SpinBotGuard "setOperator(address,bool)" "$OPERATOR" false | file_of)
sed 's/"false"/"true"/' "$F" > "${F%.json}-changed.json"
refused "a file with a changed argument" safe execute "${F%.json}-changed.json" --send
safe execute "$F" --send | tail -1
[ "$(r "$GUARD" 'paused()(bool)' --rpc-url $RPC_URL)" = false ] && ok "the guard is open again" || fail "still paused"
refused "a proposal that is out of turn (an older Safe transaction number)" safe execute "$G" --send
[ "$(r "$GUARD" 'isOperator(address)(bool)' "$OPERATOR" --rpc-url $RPC_URL)" = true ] && ok "the operator is as before" || fail "the operator changed"

F=$(safe propose robinhood Spinners "setTreasury(address)" "$(r "$SPINNERS" 'treasury()(address)' --rpc-url $RPC_URL)" | file_of)
safe execute "$F" --send | tail -1 && ok "the Safe acts as the owner of Spinners"
F=$(safe propose arbitrum SpinAtlasFactory "setOperator(address,bool)" "$DEPLOYER" true | file_of)
safe execute "$F" --send | tail -1 && ok "the Safe acts as the admin on Arbitrum"
F=$(safe propose hyperevm SpinPerpsFactory "setOperator(address,bool)" "$DEPLOYER" true | file_of)
safe execute "$F" --send | tail -1 && ok "the Safe acts as the admin on HyperEVM"

step "9. A call that the contract refuses is not signed, and another key cannot propose"
refused "setFee above the contract's own bound" safe propose robinhood SpinBotGuard "setFee(uint16)" 20000
refused "a proposal with another key" env SAFE_SIGNER_KEY=0x$(openssl rand -hex 32) node --import tsx script/safe.ts propose robinhood SpinBotGuard "setPaused(bool)" true --fork

rm -f safe-tx.local/fork-*.json "$TMP"/*.txt 2>/dev/null || true
printf '\nThe rehearsal passed.\n'
