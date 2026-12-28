#!/bin/bash
# Sends real requests to a running stack. Needs OWNER_API_KEY and AGENT_API_KEY.
set -euo pipefail
address="${API_BIND:-127.0.0.1}"
[[ "$address" == "0.0.0.0" ]] && address="127.0.0.1"
base="http://$address:${API_PORT:-8080}"
id="smoke-$(date +%s)"
# A priority above normal tasks, so "next" returns this one.
curl -sSf --retry 30 --retry-delay 2 --retry-all-errors -X POST "$base/tasks" \
  -H "X-Api-Key: $OWNER_API_KEY" -H "Content-Type: application/json" \
  -d "{\"id\":\"$id\",\"priority\":1000000}" > /dev/null
next=$(curl -sSf -X POST "$base/tasks/next" \
  -H "X-Api-Key: $AGENT_API_KEY" -H "X-Station: smoke-test" -H "Content-Type: application/json" -d '{"leaseSeconds":60}')
[[ "$next" == *"$id"* ]] || { echo "Unexpected answer: $next" >&2; exit 1; }
token=$(sed -n 's/.*"claimToken":"\([^"]*\)".*/\1/p' <<< "$next")
curl -sSf -X POST "$base/tasks/$id/complete" -H "X-Api-Key: $AGENT_API_KEY" -H "X-Station: smoke-test" \
  -H "Content-Type: application/json" -d "{\"claimToken\":\"$token\"}"
echo "Smoke test passed."
