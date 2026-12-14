#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export AERO_DEPLOYER=0x83681C14770b44361e21Faf91D8325423365eA5C
mode="${1:---dry-run}"
case "$mode" in
  --dry-run) args=() ;;
  --broadcast) args=(--broadcast --slow --account deployer --gas-estimate-multiplier 200) ;;
  --resume) args=(--resume --broadcast --slow --account deployer --gas-estimate-multiplier 200) ;;
  --verify) exec python3 script/verify-poolside-factory.py ;;
  --safe)
    out="${2:-handoff/poolside-factory}"
    exec python3 script/prepare-poolside-factory-safe.py broadcast/DeployPoolsideFactory.s.sol/8453/run-latest.json --out "$out"
    ;;
  *) echo 'Usage: bash script/deploy-poolside-factory.sh [--dry-run|--broadcast|--resume|--verify|--safe [out-dir]]' >&2; exit 2 ;;
esac
if [[ -z "${BASE_RPC_URL:-}" && -n "${ALCHEMY_API_KEY:-}" ]]; then
  export BASE_RPC_URL="https://base-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
fi
: "${BASE_RPC_URL:?Set BASE_RPC_URL or ALCHEMY_API_KEY}"
record=broadcast/DeployPoolsideFactory.s.sol/8453/run-latest.json
if [[ "$mode" == --broadcast && -f "$record" ]]; then
  echo 'Deployment record already exists. Inspect receipts before using --resume; do not redeploy blindly.' >&2
  exit 2
fi
if [[ "$mode" == --resume && ! -f "$record" ]]; then
  echo 'No saved deployment to resume.' >&2
  exit 2
fi
if [[ -n "${AERO_FORK_BLOCK:-}" ]]; then
  [[ "$mode" == --dry-run ]] || { echo 'Unset AERO_FORK_BLOCK before broadcasting.' >&2; exit 2; }
  args+=(--fork-block-number "$AERO_FORK_BLOCK")
fi
printf '%s\n' \
  'Base: deploy PoolsideFactory bound to custody-fixed Base Aero V3Utils (0x82e55aad...) against the 2026-11-05 Aero suite.' \
  'AutoExit is owned by Safe 0x45B22086...; after --broadcast and --verify, run --safe to generate AutoExit.setOperator(factory, true).' \
  'Keep Base bots using the deployer account paused throughout broadcast/resume to avoid nonce collisions.'
forge script script/DeployPoolsideFactory.s.sol:DeployPoolsideFactory \
  --rpc-url "$BASE_RPC_URL" --sender "$AERO_DEPLOYER" "${args[@]}" -vv
