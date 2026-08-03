#!/usr/bin/env bash
# End-to-end demo: call get_me seven times through agentgateway.
# With manifests/mcp-tool-ratelimit.yaml applied, the first five tools/call
# succeed; the sixth and seventh should hit the 5/min limit.
set -u

GATEWAY_URL="${GATEWAY_URL:-http://localhost:8080/mcp-github}"
TOOL_NAME="${TOOL_NAME:-get_me}"
CALLS="${CALLS:-7}"
INSPECTOR="${INSPECTOR:-@modelcontextprotocol/inspector@0.21.2}"

echo "Gateway:  ${GATEWAY_URL}"
echo "Tool:     ${TOOL_NAME}"
echo "Calls:    ${CALLS}"
echo "Limit:    5 tools/call per minute per tool"
echo

ok=0
limited=0
failed=0

for i in $(seq 1 "${CALLS}"); do
  echo "=== call ${i}/${CALLS} ==="
  if out=$(npx "${INSPECTOR}" \
      --cli "${GATEWAY_URL}" \
      --transport http \
      --method tools/call \
      --tool-name "${TOOL_NAME}" 2>&1); then
    echo "${out}" | head -n 20
    ok=$((ok + 1))
  else
    echo "${out}" | tail -n 15
    if echo "${out}" | grep -qiE 'rate limit|429|OVER_LIMIT|ratelimit'; then
      limited=$((limited + 1))
    else
      failed=$((failed + 1))
    fi
  fi
  echo
done

echo "Summary: ${ok} ok, ${limited} rate-limited, ${failed} other failures"
if [[ "${ok}" -ge 5 && "${limited}" -ge 1 ]]; then
  echo "PASS: first five tools/call allowed; later calls blocked."
  exit 0
fi

echo "Unexpected result. Check that ratelimit + mcp-tool-ratelimit are applied,"
echo "the proxy port-forward is up, and the GitHub MCP route works."
exit 1
