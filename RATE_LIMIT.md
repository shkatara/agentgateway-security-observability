# Rate-limit MCP `tools/call` (5 per minute per tool)

End-to-end demo: install agentgateway on a local `kind` cluster, route GitHub MCP through it, then stop a tool after **5 `tools/call` requests in the last minute**. MCP session setup (`initialize`, `tools/list`) stays unlimited.

Written walkthrough (same style as the series): [`blog/rate-limiting-mcp-tools-with-agentgateway-on-kubernetes.md`](blog/rate-limiting-mcp-tools-with-agentgateway-on-kubernetes.md).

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

- [Docker](https://docs.docker.com/get-docker/) and [`kind`](https://kind.sigs.k8s.io/)
- [`kubectl`](https://kubernetes.io/docs/tasks/tools/) and [`helm`](https://helm.sh/docs/intro/install/) (v3.8+)
- `envsubst` (from the `gettext` package) to inject the GitHub token at apply time
- Node.js (for `npx`, used by the MCP Inspector)
- A [GitHub Personal Access Token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens)

Clone this repo and run every command from its root. Secrets are never committed — export `GH_PAT` in your shell.

Do **not** apply `manifests/github-tool-rbac.yaml` for this demo if you want to rate-limit tools other than `get_me`. The default demo uses `get_me`, which is fine with or without that allow-list.

## 1. Create a cluster

```sh
kind create cluster --name agentgateway-demo
```

## 2. Install agentgateway

```sh
# Gateway API CRDs (experimental channel, needed for the CORS filter)
kubectl apply --server-side --force-conflicts \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.5.0/experimental-install.yaml

# agentgateway CRDs + control plane
helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds \
  --create-namespace --namespace agentgateway-system --version v1.2.1 \
  --set controller.image.pullPolicy=Always

helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway \
  --namespace agentgateway-system --version v1.2.1 \
  --set controller.image.pullPolicy=Always \
  --set controller.extraEnv.KGW_ENABLE_GATEWAY_API_EXPERIMENTAL_FEATURES=true \
  --wait
```

## 3. Create the proxy and port-forward

```sh
kubectl apply -f manifests/gateway.yaml
kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 8080:80
```

Leave the port-forward running in its own terminal.

## 4. Route MCP (GitHub) traffic

```sh
export GH_PAT='<your-github-personal-access-token>'
kubectl apply -f manifests/github-mcp-backend.yaml
envsubst < manifests/mcp-github-route.yaml | kubectl apply -f -

# verify a tool call through the gateway (no rate limit yet)
npx @modelcontextprotocol/inspector@0.21.2 \
  --cli http://localhost:8080/mcp-github --transport http \
  --method tools/call --tool-name get_me
```

## 5. Deploy Redis + Envoy Rate Limit

```sh
kubectl apply -f manifests/ratelimit-service.yaml
kubectl -n agentgateway-system rollout status deploy/redis
kubectl -n agentgateway-system rollout status deploy/ratelimit
```

Confirm pods are ready:

```sh
kubectl get pods -n agentgateway-system -l 'app in (redis,ratelimit)'
```

## 6. Attach the policy to the MCP route

```sh
kubectl apply -f manifests/mcp-tool-ratelimit.yaml
```

Both conditions should be `True`:

```sh
kubectl get AgentgatewayPolicy mcp-tool-ratelimit -n agentgateway-system \
  -o jsonpath='{.status.ancestors[0].conditions}' | jq .
```

## 7. Prove the limit (MCP Inspector)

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

## 8. Optional: watch remaining budget

```sh
# After a few successful calls, inspect response headers from a raw tools/call.
# (Requires an active MCP session cookie/header flow; the inspector path above
# is enough for the demo. Rate-limit headers include:)
#   x-ratelimit-limit
#   x-ratelimit-remaining
#   x-ratelimit-reset
#   x-envoy-ratelimited   (only on 429 with global rate limiting)
```

## 9. Try another tool (independent bucket)

If RBAC is not restricting tools, `search_repositories` has its **own** 5/min counter. Exhausting `get_me` does not block `search_repositories`.

```sh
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
| `manifests/gateway.yaml` | agentgateway proxy (`Gateway`) |
| `manifests/github-mcp-backend.yaml` | remote GitHub MCP backend |
| `manifests/mcp-github-route.yaml` | `/mcp-github` route (injects `${GH_PAT}`) |
| `manifests/ratelimit-service.yaml` | Redis, Envoy `ratelimit`, ConfigMap (`5` / minute / tool for `tools/call`) |
| `manifests/mcp-tool-ratelimit.yaml` | `AgentgatewayPolicy` with CEL descriptors on `mcp-github` |
| `scripts/demo-rate-limit.sh` | Seven `get_me` calls; expects five OK then rate-limited |
