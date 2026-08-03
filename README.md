# agentgateway on Kubernetes — demo

Companion code for the tutorial **"Controlling MCP Tools, LLM Costs, and Observability with agentgateway on Kubernetes."** Everything here is runnable: spin up a local `kind` cluster, put a Google ADK agent behind [agentgateway](https://agentgateway.dev/), and watch the gateway inject every credential, block tools by policy, and expose token-cost metrics.

The agent ends up holding **no secrets of its own**. Its model calls go through the gateway (which holds the LLM key), its tool calls go through the gateway (which holds the GitHub token), and it can only call tools you have explicitly allowed.

> The written walkthrough is published on the Kubesimplify blog as a two-part series:
> - Part 1 (setup, agent, tool access control): https://blog.kubesimplify.com/controlling-mcp-tools-with-agentgateway-on-kubernetes
> - Part 2 (cost and observability): coming soon

## What you'll build

![One ADK agent turn flowing through agentgateway to the GitHub MCP server and OpenAI](images/agent-request-flow.png)

- A `kind` cluster running the agentgateway control plane and proxy.
- An **LLM route** so the agent's model calls flow through the gateway; the provider key lives only in the gateway.
- An **MCP route** to the remote GitHub MCP server; the GitHub token is injected by the gateway.
- A **Google ADK agent** whose model and tools both go through the gateway.
- **Tool-level access control**: allow one tool, and watch the gateway hide another so calling it returns `Unknown tool`.
- A **Prometheus + Grafana cost dashboard** showing token throughput, per-tool calls, and an estimated dollar figure (Part 2).
- **Rate limit MCP `tools/call`**: after **5 calls to the same tool in one minute**, the gateway returns rate-limit exceeded (see [`RATE_LIMIT.md`](RATE_LIMIT.md)).

## Repository layout

```
.
├── manifests/
│   ├── gateway.yaml              # agentgateway proxy (Gateway API)
│   ├── openai-backend.yaml       # LLM provider backend (OpenAI by default)
│   ├── openai-route.yaml         # routes /v1 to the LLM backend
│   ├── github-mcp-backend.yaml   # remote GitHub MCP server backend
│   ├── mcp-github-route.yaml     # routes /mcp-github, injects ${GH_PAT}
│   ├── github-tool-rbac.yaml     # AgentgatewayPolicy: allow only get_me
│   ├── ratelimit-service.yaml    # Redis + Envoy ratelimit (5 tools/call per min)
│   ├── mcp-tool-ratelimit.yaml   # AgentgatewayPolicy: CEL on tools/call
│   ├── podmonitor.yaml           # Prometheus scrape of the proxy
│   └── cost-alerts.yaml          # PrometheusRule for daily LLM spend
├── github_agent/                 # Google ADK agent (model + tools via the gateway)
│   ├── __init__.py
│   └── agent.py
├── scripts/
│   └── demo-rate-limit.sh        # call get_me 7x; expect 5 OK then blocked
├── agentgateway-cost-dashboard.json   # Grafana dashboard (token cost + tool usage)
├── RATE_LIMIT.md                 # end-to-end MCP tools/call rate-limit demo
├── observe.md                    # extended observability notes
└── images/
    ├── agent-request-flow.png    # request-flow sequence diagram
    └── cost-dashboard.png         # Grafana dashboard screenshot
```

## Prerequisites

- [Docker](https://docs.docker.com/get-docker/) and [`kind`](https://kind.sigs.k8s.io/)
- [`kubectl`](https://kubernetes.io/docs/tasks/tools/) and [`helm`](https://helm.sh/docs/intro/install/) (v3.8+)
- `envsubst` (from the `gettext` package) to inject the GitHub token at apply time
- Node.js (for `npx`, used by the MCP Inspector)
- Python 3.10+ (required by Google ADK and the `mcp` SDK)
- An LLM API key. This demo uses OpenAI; an Anthropic key works with a one-line change. The OpenAI **API** is billed separately from a ChatGPT subscription, so the account needs its own credit.
- A [GitHub Personal Access Token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens)

> **Secrets are never committed.** You export your keys into the shell; the gateway holds them in a Kubernetes Secret and a header filter. The agent code ships with a deliberately fake key.

## Quickstart

Clone the repo and run everything from its root.

### 1. Cluster

```sh
kind create cluster --name agentgateway-demo
```

### 2. Install agentgateway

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

### 3. Create the proxy and port-forward

```sh
kubectl apply -f manifests/gateway.yaml
kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 8080:80
```

Leave the port-forward running in its own terminal.

### 4. Route LLM traffic

```sh
export OPENAI_API_KEY='<your-openai-api-key>'
kubectl create secret generic openai-secret -n agentgateway-system \
  --from-literal=Authorization="$OPENAI_API_KEY"

kubectl apply -f manifests/openai-backend.yaml
kubectl apply -f manifests/openai-route.yaml

# verify (no Authorization header here; the gateway adds it)
curl -sS localhost:8080/v1/chat/completions -H content-type:application/json \
  -d '{"model":"gpt-4o-mini","messages":[{"role":"user","content":"hi"}]}' | jq ".choices[0].message.content"
```

### 5. Route MCP (GitHub) traffic

```sh
export GH_PAT='<your-github-personal-access-token>'
kubectl apply -f manifests/github-mcp-backend.yaml
envsubst < manifests/mcp-github-route.yaml | kubectl apply -f -

# verify a tool call through the gateway
npx @modelcontextprotocol/inspector@0.21.2 \
  --cli http://localhost:8080/mcp-github --transport http \
  --method tools/call --tool-name get_me
```

### 6. Run the agent

```sh
python3 -m venv .venv
source .venv/bin/activate
pip install -U pip
pip install google-adk litellm mcp     # the mcp SDK is required and not pulled in by default

adk run github_agent
```

Ask it "what's my GitHub username?" (uses `get_me`) and "search GitHub for kubernetes repos" (uses `search_repositories`). Both work, for now.

### 7. Block a tool

```sh
kubectl apply -f manifests/github-tool-rbac.yaml   # allow only get_me
```

Now `search_repositories` is hidden. Calling it returns an `Unknown tool` error, enforced entirely at the gateway:

```sh
npx @modelcontextprotocol/inspector@0.21.2 \
  --cli http://localhost:8080/mcp-github --transport http \
  --method tools/call --tool-name search_repositories --tool-arg query="kubernetes"
# -> {"error":{"code":-32602,"message":"Unknown tool: search_repositories"}}
```

## Rate-limit MCP tools/call (5 per minute)

Cap each tool at **5 `tools/call` requests per minute** using global rate limiting (CEL on the JSON-RPC body). Handshake methods stay unlimited.

If you already finished steps 1–5 above (cluster, agentgateway install, proxy, GitHub MCP route), apply the rate-limit pieces:

```sh
kubectl apply -f manifests/ratelimit-service.yaml
kubectl apply -f manifests/mcp-tool-ratelimit.yaml
./scripts/demo-rate-limit.sh
# calls 1–5: get_me OK; calls 6–7: rate limit exceeded
```

For a **standalone** walkthrough that installs agentgateway from scratch, see [`RATE_LIMIT.md`](RATE_LIMIT.md). The blog-style write-up is [`blog/rate-limiting-mcp-tools-with-agentgateway-on-kubernetes.md`](blog/rate-limiting-mcp-tools-with-agentgateway-on-kubernetes.md).

## Observability (Part 2)

Add Prometheus and Grafana to the same cluster and import the dashboard.

```sh
helm upgrade --install kube-prometheus-stack kube-prometheus-stack \
  --repo https://prometheus-community.github.io/helm-charts \
  --namespace telemetry --create-namespace \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false --wait

# confirm the proxy pod label, then apply the scrape config
kubectl get pods -n agentgateway-system --show-labels | grep proxy
kubectl apply -f manifests/podmonitor.yaml

# import the Grafana dashboard
kubectl -n telemetry create configmap agentgateway-cost-dashboard \
  --from-file=agentgateway-cost-dashboard.json
kubectl -n telemetry label configmap agentgateway-cost-dashboard grafana_dashboard=1

# optional: alert on daily spend
kubectl apply -f manifests/cost-alerts.yaml
```

See [`observe.md`](observe.md) for the panel-by-panel walkthrough, the PromQL behind each one, and how blocked tool calls show up.

Once traffic is flowing, the dashboard looks like this:

![agentgateway cost and tool-usage dashboard in Grafana](images/cost-dashboard.png)

Top row: MCP tool calls over time, and totals per tool. Middle: MCP transport HTTP by method and status, where the `GET 405/406` lines are normal Streamable HTTP and SSE transport negotiation, not blocked tools. Bottom: blocked tool-call attempts, every `tools/call` to a tool outside the allow-list (here, everything except `get_me`).

## Cleanup

```sh
kind delete cluster --name agentgateway-demo
```

## Notes

- **Versions.** agentgateway moves fast (a Linux Foundation / Agentic AI Foundation project). These manifests target the `v1.2.x` charts and the `agentgateway.dev/v1alpha1` API. Pin versions and expect fields to evolve.
- **Provider swap.** To use Anthropic instead of OpenAI, change `provider.openai` to `provider.anthropic` in `manifests/openai-backend.yaml` and put an Anthropic key in the secret. The agent code does not change, because it only speaks the OpenAI-compatible API to the gateway.
- **Local artifacts.** `.venv/` and `github_agent/.adk/` are created at runtime and should not be committed.

## Follow along

By Shubham Katara. More cloud-native and platform-engineering content at [kubesimplify](https://www.youtube.com/@kubesimplify).

- LinkedIn: https://linkedin.com/in/shubhamkatara
- GitHub: https://github.com/shkatara

## License

MIT. Use it, fork it, ship it. Attribution is appreciated.
