---
title: "Rate-Limit MCP Tool Calls with agentgateway on Kubernetes (Part 3)"
seoTitle: "agentgateway MCP Rate Limiting: Cap tools/call to 5 per Minute per Tool"
seoDescription: "Part 3: stop runaway MCP tools/call with global rate limiting, CEL descriptors, Redis, and Envoy ratelimit on agentgateway. Cap each tool at 5 calls per minute."
datePublished: 2026-08-03T10:00:00.000Z
slug: rate-limiting-mcp-tools-with-agentgateway-on-kubernetes
author: shubham-katara
cover: /img/blog/rate-limiting-mcp-tools-with-agentgateway-on-kubernetes/cover.png
tags: ["kubernetes", "ai-agents", "mcp", "rate-limiting", "agentgateway"]
draft: true
---

This is Part 3 of the series. In [Part 1](https://blog.kubesimplify.com/controlling-mcp-tools-with-agentgateway-on-kubernetes) you put agents behind **agentgateway** so they hold no secrets and can only call the tools you allow. In [Part 2](https://blog.kubesimplify.com/llm-costs-and-observability-with-agentgateway-on-kubernetes) you made that traffic visible: token cost, per-tool usage, blocked attempts on a Grafana dashboard.

Those two pieces feel complete until Friday afternoon, when an agent that is *allowed* to call a tool calls it three hundred times.

Allow-lists answer *who can call which tool*. Observability answers *what did it cost*. This part answers the question that shows up once both of those are in place: **how many times can it call that tool before we stop it?**

By the end you will have global rate limiting on MCP `tools/call` only: **5 calls per minute per tool**. Session handshake traffic (`initialize`, `tools/list`) stays unlimited. The sixth call in the same minute comes back as rate limit exceeded.

All the manifests and the demo script are in the companion repo: https://github.com/shkatara/agentgateway-security-observability

What you'll build in Part 3:

- Redis and the Envoy Rate Limit service on the same cluster as the gateway.
- An `AgentgatewayPolicy` that uses CEL to look inside the JSON-RPC body, count only `tools/call`, and bucket by tool name.
- A live proof with the MCP Inspector: five `get_me` calls succeed, the sixth is blocked.
- Independent counters so exhausting one tool does not starve another.

> **Note:** agentgateway is a fast-moving project. These commands target the `v1.2.x` charts and the `agentgateway.dev/v1alpha1` API. Pin versions and expect fields to evolve. Official reference: [Rate limiting for MCP](https://agentgateway.dev/docs/kubernetes/latest/mcp/rate-limit/).

## Table of Contents

- [Prerequisites](#prerequisites)
- [Why you'd rate-limit tool calls in the first place](#why-youd-rate-limit-tool-calls-in-the-first-place)
- [Why tool-call rate limits are not just "HTTP rate limits"](#why-tool-call-rate-limits-are-not-just-http-rate-limits)
- [Local vs global rate limiting](#local-vs-global-rate-limiting)
- [The architecture we'll build](#the-architecture-well-build)
- [Step 1: Cluster, agentgateway, and the MCP route](#step-1-cluster-agentgateway-and-the-mcp-route)
- [Step 2: Deploy Redis and the Envoy Rate Limit service](#step-2-deploy-redis-and-the-envoy-rate-limit-service)
- [Step 3: Attach the CEL policy to the MCP route](#step-3-attach-the-cel-policy-to-the-mcp-route)
- [Step 4: Prove the limit](#step-4-prove-the-limit)
- [Step 5: Confirm independent buckets per tool](#step-5-confirm-independent-buckets-per-tool)
- [How this fits with tool allow-lists](#how-this-fits-with-tool-allow-lists)
- [Common Issues and How to Solve Them](#common-issues-and-how-to-solve-them)
- [Conclusion](#conclusion)

## Prerequisites

You can start from Part 1's cluster, or follow this guide from a clean machine. You need:

- [Docker](https://docs.docker.com/get-docker/) and [`kind`](https://kind.sigs.k8s.io/)
- [`kubectl`](https://kubernetes.io/docs/tasks/tools/) and [`helm`](https://helm.sh/docs/intro/install/) (v3.8+)
- `envsubst` (from the `gettext` package)
- Node.js (for `npx` and the MCP Inspector)
- A [GitHub Personal Access Token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens)

Clone the companion repo and run every command from its root. Secrets stay in your shell; nothing sensitive is committed.

If you already finished Part 1 through the GitHub MCP route and still have the port-forward on `localhost:8080`, skip ahead to [Step 2](#step-2-deploy-redis-and-the-envoy-rate-limit-service).

## Why you'd rate-limit tool calls in the first place

Here's a scenario that is playing out the moment teams finish the allow-list work from Part 1.

You did the right thing. The agent can no longer call `delete_repository`. It can call `search_repositories`, `create_issue`, and `get_me`. The policy is clean. The dashboard from Part 2 is green. Then a user asks a slightly ambiguous question, the model gets stuck, and the agent enters a retry loop: call the tool, read a partial answer, call it again, call it again. Ten minutes later GitHub has rate-limited your org PAT, your MCP server is pegged, and the Grafana panel for that one tool looks like a skyscraper.

Nothing was "unauthorized." Every call was allowed. That is the gap rate limiting fills.

An allow-list is a boolean: yes or no. Production traffic needs a second dial: **how often**. Without it, these are the failure modes that keep showing up:

### 1. The agent retry loop

LLMs are not careful callers. When a tool returns something unexpected — empty results, a timeout, a soft error — many agents simply try again. Or they rephrase the query and try again. Or the planner decides the first result was incomplete and fires the same tool five more times in one turn.

That is fine for a cheap read. It is not fine for a tool that hits a metered API, opens a ticket, or kicks off a job. Rate limiting turns "the model got confused" into "the gateway said stop," instead of hoping the prompt says "don't retry too much."

### 2. Expensive tools that are still legitimate

Some tools are allowed *and* costly. Examples teams actually ship:

- A `search_*` tool that fans out to Elasticsearch or a paid search API.
- A `summarize_repo` / `analyze_codebase` tool that itself calls an LLM.
- A `trigger_pipeline` or `run_eval` tool that burns CI minutes.
- A long-running MCP tool that holds a worker for minutes per call.

You want the agent to have these. You do not want one chat session to invoke `trigger_pipeline` forty times because the model is "being thorough." A per-tool ceiling (say 5/min, or 2/min for the expensive ones) is the difference between a useful capability and an accidental denial-of-wallet.

### 3. Side-effecting tools

Read tools spam your backends. Write tools spam your *world*.

Think `create_issue`, `send_slack_message`, `open_pull_request`, `page_oncall`, `refund_customer`. Allowing them is a product decision. Leaving them unbounded is an incident waiting for a creative prompt. Rate limiting is a backstop when prompt instructions and tool descriptions are not enough — which, for agents, they often aren't.

### 4. Shared backends and noisy neighbors

One MCP server often sits behind many agents: a shared GitHub PAT, a shared database tool server, a shared internal API. Without a per-tool budget, the noisiest agent wins. It burns the provider's rate limit, exhausts connection pools, and the careful agents on the same backend start failing for reasons that look like "infrastructure is down."

A gateway-enforced cap makes fairness a policy, not a hope that every team wrote polite agents.

### 5. Allow-lists are not a substitute for budgets

Part 1 answered *which* tools. Part 2 showed you the damage after the fact. Neither stops a runaway session in the moment.

| Control | What it stops | What it does not stop |
| --- | --- | --- |
| Tool allow-list | Calling tools you never approved | Calling an *approved* tool 500 times |
| Cost dashboard / alerts | Nothing in real time (you *see* the spike) | The spike itself |
| Prompt instructions | Soft guidance | Anything, once the model ignores them |
| **Per-tool rate limit** | Unbounded `tools/call` volume | Tools you should have denied entirely (use the allow-list) |

You want both: deny what must never happen, and throttle what may happen only so often.

That is why this part exists. Next we have to be precise about *what* we are counting, because if you rate-limit the wrong thing you will throttle MCP handshakes and wonder why agents cannot even list their tools.

## Why tool-call rate limits are not just "HTTP rate limits"

Here is the trap. Every MCP operation is an HTTP `POST` to the same path. From the outside, `initialize`, `tools/list`, and `tools/call` look identical: one request to `/mcp-github`. A typical MCP Inspector CLI run does all three before you have called a tool once.

| Client action | HTTP requests |
| --- | --- |
| Connect / handshake | `initialize` → 1 POST |
| Discover tools | `tools/list` → 1 POST |
| Call a tool once | `tools/call` → 1 POST |
| **One inspector invocation** | **~3 POSTs** |

If you slap a naive "5 requests per minute" limit on the MCP route, you are not capping tool calls. You are capping *sessions*, and the handshake burns most of the budget before any real work happens. An agent that lists tools frequently, or reconnects often, gets throttled for reasons that have nothing to do with tool abuse.

What you actually want is narrower:

- Count **`tools/call` only**.
- Give **each tool its own counter**.
- Leave `initialize` and `tools/list` alone.

That is protocol-aware rate limiting. A traditional API gateway cannot do it without parsing the JSON-RPC body. agentgateway can, because it already speaks MCP.

## Local vs global rate limiting

agentgateway supports two styles:

| Style | Where it runs | What it can see | Good for |
| --- | --- | --- | --- |
| **Local** | In-process on each proxy replica | HTTP request attributes | Coarse ceilings, simple burst control |
| **Global** | External Envoy Rate Limit service + Redis | CEL expressions over headers, path, **and request body** | Per-tool `tools/call` budgets across replicas |

Local rate limiting is fine when "slow down this route" is enough. It is the wrong tool for this demo. Local limits treat every POST the same, so handshake traffic and tool calls share one bucket.

Global rate limiting is what we use here. The gateway extracts descriptors with CEL, sends them to the rate limit service over gRPC, and Redis holds the shared counters. The ConfigMap on the rate limit side defines the actual numbers: **5 `tools/call` per minute per tool name**.

## The architecture we'll build

```
  MCP Inspector / agent
          │  POST /mcp-github
          │  (JSON-RPC: tools/call, name=get_me)
          ▼
  ┌──────────────────────────┐     gRPC descriptors      ┌─────────────────┐
  │     agentgateway proxy   │ ─────────────────────────► │ Envoy ratelimit │
  │     HTTPRoute mcp-github │   mcp_method=tools/call    │     + Redis     │
  │  AgentgatewayPolicy      │   tool_name=get_me         └─────────────────┘
  └──────────────────────────┘
          │
          ├── allow (under 5/min) ──► GitHub MCP ──► api.githubcopilot.com
          └── deny  ──► HTTP 429 / rate limit exceeded
```

Two CEL expressions do the interesting work:

1. **`mcp_method`** returns `"tools/call"` only when the JSON-RPC `method` matches. Everything else becomes `"other"`, and `"other"` has no rule in the rate-limit ConfigMap, so it is never throttled.
2. **`tool_name`** pulls `params.name` so `get_me` and `search_repositories` get separate Redis keys.

Allow-list policy from Part 1 and rate limiting are complementary. The allow-list decides *whether* a tool exists for the caller. The rate limit decides *how often* an allowed tool may run.

## Step 1: Cluster, agentgateway, and the MCP route

If Part 1 is already running, skip to Step 2. Otherwise, stand up the base path.

### Create the cluster

```sh
kind create cluster --name agentgateway-demo
```

### Install agentgateway

```sh
# Gateway API CRDs (experimental channel, needed for the CORS filter)
kubectl apply --server-side --force-conflicts \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.5.0/experimental-install.yaml

helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds \
  --create-namespace --namespace agentgateway-system --version v1.2.1 \
  --set controller.image.pullPolicy=Always

helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway \
  --namespace agentgateway-system --version v1.2.1 \
  --set controller.image.pullPolicy=Always \
  --set controller.extraEnv.KGW_ENABLE_GATEWAY_API_EXPERIMENTAL_FEATURES=true \
  --wait
```

### Create the proxy and port-forward

```sh
kubectl apply -f manifests/gateway.yaml
kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 8080:80
```

Leave the port-forward running in its own terminal.

### Route GitHub MCP traffic

```sh
export GH_PAT='<your-github-personal-access-token>'
kubectl apply -f manifests/github-mcp-backend.yaml
envsubst < manifests/mcp-github-route.yaml | kubectl apply -f -

# verify before any rate limit exists
npx @modelcontextprotocol/inspector@0.21.2 \
  --cli http://localhost:8080/mcp-github --transport http \
  --method tools/call --tool-name get_me
```

You should get your GitHub identity back. The gateway holds the PAT; the client never sees it.

> **Optional OpenAI route.** This part only needs the MCP path. If you also want the LLM route from Part 1, apply `manifests/openai-secret.yaml` (ships with a dummy key), replace the secret value with your real key, then apply `openai-backend.yaml` and `openai-route.yaml`.

## Step 2: Deploy Redis and the Envoy Rate Limit service

This is the shared counter store. The ConfigMap is the source of truth for *how many* calls are allowed:

```yaml
domain: mcp-tools
descriptors:
  - key: mcp_method
    value: tools/call
    descriptors:
      - key: tool_name
        rate_limit:
          unit: minute
          requests_per_unit: 5
```

No `value` under `tool_name` means every tool name matches that rule and gets its own bucket. Apply the full stack from the repo:

```sh
kubectl apply -f manifests/ratelimit-service.yaml
kubectl -n agentgateway-system rollout status deploy/redis
kubectl -n agentgateway-system rollout status deploy/ratelimit
```

Confirm both pods are ready:

```sh
kubectl get pods -n agentgateway-system -l 'app in (redis,ratelimit)'
```

## Step 3: Attach the CEL policy to the MCP route

The policy tells the gateway *what* to extract and *where* to send it. The numbers still live in the ConfigMap from Step 2. Domain names must match (`mcp-tools` on both sides).

```sh
kubectl apply -f manifests/mcp-tool-ratelimit.yaml
```

The important part of that policy:

```yaml
traffic:
  rateLimit:
    global:
      backendRef:
        kind: Service
        name: ratelimit
        namespace: agentgateway-system
        port: 8081
      domain: mcp-tools
      descriptors:
        - entries:
            - name: mcp_method
              expression: |
                json(request.body).with(body,
                  body.method == "tools/call" ? "tools/call" : "other"
                )
            - name: tool_name
              expression: |
                json(request.body).with(body,
                  body.method == "tools/call" ? string(body.params.name) : "none"
                )
```

Both conditions on the policy should be `True`:

```sh
kubectl get AgentgatewayPolicy mcp-tool-ratelimit -n agentgateway-system \
  -o jsonpath='{.status.ancestors[0].conditions}' | jq .
```

```json
[
  { "type": "Accepted", "status": "True", "message": "Policy accepted" },
  { "type": "Attached", "status": "True", "message": "Attached to all targets" }
]
```

## Step 4: Prove the limit

Call `get_me` seven times through the gateway. The demo script does that and summarizes the result:

```sh
chmod +x scripts/demo-rate-limit.sh
./scripts/demo-rate-limit.sh
```

Or run the loop yourself:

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
| 6–7 | rate limit exceeded |

Each inspector run still sends `initialize` → `tools/list` → `tools/call`. Only the `tools/call` increments Redis. That is the whole point of the CEL descriptors: the handshake never burns your budget.

Wait about a minute for the window to reset, then five more calls succeed again. On 429 responses from global rate limiting you may also see `x-envoy-ratelimited`, plus the usual `x-ratelimit-limit`, `x-ratelimit-remaining`, and `x-ratelimit-reset` headers.

## Step 5: Confirm independent buckets per tool

If you are not running the Part 1 allow-list that hides everything except `get_me`, try another tool. Exhausting `get_me` must not block `search_repositories`. They are different Redis keys.

```sh
for i in $(seq 1 6); do
  npx @modelcontextprotocol/inspector@0.21.2 \
    --cli http://localhost:8080/mcp-github --transport http \
    --method tools/call --tool-name search_repositories \
    --tool-arg query=kubernetes || true
done
```

You should see five successes and then a rate-limit failure for `search_repositories`, even if `get_me` is already exhausted (or freshly reset).

To tighten one expensive tool without touching the rest, add a named entry above the catch-all in the ConfigMap, for example 2/min for a long-running tool and keep 5/min for everything else. Redeploy the ConfigMap and restart the `ratelimit` pods so they reload the rules.

## How this fits with tool allow-lists

Part 1's `AgentgatewayPolicy` that allows only `get_me` and Part 3's rate-limit policy solve different problems:

| Control | Question it answers | Failure mode |
| --- | --- | --- |
| Tool allow-list (Part 1) | May this caller use this tool at all? | Tool hidden; call returns `Unknown tool` |
| `tools/call` rate limit (Part 3) | How often may an allowed tool run? | HTTP 429 / rate limit exceeded |
| Cost dashboard (Part 2) | What did the fleet spend, and which tools fired? | Alert when spend crosses a budget |

Use them together. Deny tools you never want. Rate-limit tools you do want but that are expensive, side-effecting, or easy for an agent to hammer in a loop. Watch both on the dashboard from Part 2: rate-limited attempts still show up as MCP traffic you can graph.

## Common Issues and How to Solve Them

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Limit never trips after many inspector runs | Policy not attached, or rate-limit pods not ready | Check `AgentgatewayPolicy` conditions; `kubectl get pods -n agentgateway-system -l 'app in (redis,ratelimit)'` |
| Handshake / `tools/list` gets 429 | You applied a **local** rate limit on the route instead of global CEL | Use `manifests/mcp-tool-ratelimit.yaml` (global + body descriptors), not a local `requests` ceiling on every POST |
| Every tool is already `Unknown tool` | Part 1 allow-list is hiding tools other than `get_me` | Demo with `get_me`, or delete `github-tool-rbac` if you need other tools |
| Policy `Accepted` but not `Attached` | Wrong `targetRefs` (route name / namespace) | Target `HTTPRoute` `mcp-github` in `agentgateway-system` |
| Domain mismatch / always allow | ConfigMap `domain` and policy `domain` differ | Both must be `mcp-tools` |
| Limit feels "sticky" after you change the ConfigMap | Rate limit service cached the old rules | Restart the `ratelimit` deployment after ConfigMap edits |
| Works on one replica, over-limit on another | You used local rate limiting with multiple proxy replicas | Global + Redis is the shared counter; local is per-replica |

## Cleanup

```sh
kubectl delete -f manifests/mcp-tool-ratelimit.yaml --ignore-not-found
kubectl delete -f manifests/ratelimit-service.yaml --ignore-not-found
```

Or tear down the whole demo cluster:

```sh
kind delete cluster --name agentgateway-demo
```

## Conclusion

The problem was never only "unauthorized tools." It was also authorized tools with no ceiling: retry loops, expensive searches, side-effecting writes, and noisy neighbors sharing one backend. Allow-lists stop the wrong tool. Observability shows the bill. Rate limits stop a *right* tool from running away.

Here's what you accomplished in Part 3:

1. Saw why naive HTTP rate limits fail on MCP: handshake and tool calls share one path.
2. Deployed Redis and the Envoy Rate Limit service beside agentgateway.
3. Attached an `AgentgatewayPolicy` with CEL descriptors that count only `tools/call`, per tool name.
4. Proved a hard ceiling: five `get_me` calls per minute, then rate limit exceeded.
5. Confirmed independent buckets so one tool's budget does not steal another's.

Put together with Parts 1 and 2, you now have a single control point for agent traffic: credentials stay in the gateway, tools are allow-listed, spend is visible, and expensive tool calls have a hard ceiling before an agent loop can empty your wallet or hammer a backend.

All the manifests and the demo script are in the repo: https://github.com/shkatara/agentgateway-security-observability. The agentgateway project lives at [agentgateway.dev](https://agentgateway.dev/).
