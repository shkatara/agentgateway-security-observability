# Rate-limit MCP `tools/call` (5 per minute per tool)

Companion demo for this repo: stop a tool after **5 `tools/call` requests in the last minute**, while leaving MCP session setup (`initialize`, `tools/list`) unlimited.

This uses agentgateway **global rate limiting** with CEL descriptors that read the JSON-RPC body. Local rate limits cannot do that — they count every HTTP POST to `/mcp-github` the same way, including handshake traffic.

Official reference: [Rate limiting for MCP](https://agentgateway.dev/docs/kubernetes/latest/mcp/rate-limit/).

## What you get

```
agent / MCP Inspector
        │  POST /mcp-github  (JSON-RPC tools/call)
        ▼
┌──────────────────────┐     gRPC descriptors      ┌─────────────────┐
│  agentgateway proxy  │ ─────────────────────────► │ Envoy ratelimit │
│  mcp-github route    │     mcp_method=tools/call  │   + Redis       │
└──────────────────────┘     tool_name=<name>       └─────────────────┘
        │
        │  allow → GitHub MCP
        │  deny  → HTTP 429 / rate limit exceeded
        ▼
```

- **Counter:** each tool name has its own bucket.
- **Limit:** `5` `tools/call` per **minute** per tool.
- **Not limited:** `initialize`, `tools/list`, and other non-`tools/call` methods (no matching rule in the rate-limit ConfigMap).

## Prerequisites

Finish the main README quickstart through **step 5** (gateway up, OpenAI optional, GitHub MCP route working, port-forward on `8080`).

Do **not** apply `manifests/github-tool-rbac.yaml` for this demo if you want to rate-limit tools other than `get_me`. The default demo uses `get_me`, which is fine with or without that allow-list.

## 1. Deploy Redis + Envoy Rate Limit

```sh
kubectl apply -f manifests/ratelimit-service.yaml
kubectl -n agentgateway-system rollout status deploy/redis
kubectl -n agentgateway-system rollout status deploy/ratelimit
```

Confirm pods are ready:

```sh
kubectl get pods -n agentgateway-system -l 'app in (redis,ratelimit)'
```

## 2. Attach the policy to the MCP route

```sh
kubectl apply -f manifests/mcp-tool-ratelimit.yaml
```

Both conditions should be `True`:

```sh
kubectl get AgentgatewayPolicy mcp-tool-ratelimit -n agentgateway-system \
  -o jsonpath='{.status.ancestors[0].conditions}' | jq .
```

## 3. Prove the limit (MCP Inspector)

With the port-forward still running (`kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 8080:80`):

```sh
chmod +x scripts/demo-rate-limit.sh
./scripts/demo-rate-limit.sh
```

Or run the loop by hand:

```sh
for i in $(seq 1 7); do
  echo "=== call $i ==="
  npx @modelcontextprotocol/inspector@0.21.2 \
    --cli http://localhost:8080/mcp-github --transport http \
    --method tools/call --tool-name get_me || true
done
```

Expected behavior:

| Call | Result |
| --- | --- |
| 1–5 | `get_me` succeeds |
| 6–7 | rate limit exceeded (HTTP 429 / inspector error) |

Wait about a minute for the window to reset, then five more calls succeed again.

Each inspector CLI run still sends `initialize` → `tools/list` → `tools/call`. Only the `tools/call` increments the Redis counter, so the handshake never burns your budget.

## 4. Optional: watch remaining budget

```sh
# After a few successful calls, inspect response headers from a raw tools/call.
# (Requires an active MCP session cookie/header flow; the inspector path above
# is enough for the demo. Rate-limit headers include:)
#   x-ratelimit-limit
#   x-ratelimit-remaining
#   x-ratelimit-reset
#   x-envoy-ratelimited   (only on 429 with global rate limiting)
```

## 5. Try another tool (independent bucket)

If RBAC is not restricting tools, `search_repositories` has its **own** 5/min counter. Exhausting `get_me` does not block `search_repositories`.

```sh
TOOL_NAME=search_repositories CALLS=6 ./scripts/demo-rate-limit.sh
# For search_repositories the inspector also needs a query arg; use:
for i in $(seq 1 6); do
  npx @modelcontextprotocol/inspector@0.21.2 \
    --cli http://localhost:8080/mcp-github --transport http \
    --method tools/call --tool-name search_repositories \
    --tool-arg query=kubernetes || true
done
```

## Cleanup

```sh
kubectl delete -f manifests/mcp-tool-ratelimit.yaml --ignore-not-found
kubectl delete -f manifests/ratelimit-service.yaml --ignore-not-found
```

Or tear down the whole demo cluster:

```sh
kind delete cluster --name agentgateway-demo
```

## Files

| File | Purpose |
| --- | --- |
| `manifests/ratelimit-service.yaml` | Redis, Envoy `ratelimit`, ConfigMap (`5` / minute / tool for `tools/call`) |
| `manifests/mcp-tool-ratelimit.yaml` | `AgentgatewayPolicy` with CEL descriptors on `mcp-github` |
| `scripts/demo-rate-limit.sh` | Seven `get_me` calls; expects five OK then rate-limited |
