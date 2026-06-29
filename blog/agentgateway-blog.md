# How to Put Your AI Agents Behind a Gateway - Controlling MCP Tools, LLM Costs, and Observability with agentgateway on Kubernetes

In this article, you'll learn how, but more importantly, why to put AI agents behind **agentgateway**: an open source, AI-native proxy running on Kubernetes. By the end, your agents will talk to their tools (over MCP) and their models (over an OpenAI-compatible API) *through* the gateway, hold zero secrets of their own, emit token-cost metrics you can actually graph, and have a specific tool call blocked by policy that you can watch fail in real time.

Who this is for:

- Platform engineers, SREs, and backend engineers who are starting to run AI agents in production and are realizing that "the agent has every API key and can call every tool" is not a strategy.
- Anyone who has shipped one agent, watched three more appear, and now needs a single place to enforce security, cost controls, and observability across all of them.

What you'll get from this guide:

- A clear explanation of *why* a normal API gateway can't govern agent traffic, and what agentgateway does differently.
- The top three reasons teams actually adopt it, and how it touches the three things your finance and platform teams care about: cost, time, and developer experience.
- A complete, reproducible, end-to-end demo on a local `kind` cluster, install the gateway, route an LLM, route an MCP tool server, build an agent with Google's Agent Development Kit (ADK), and get observability.
- A live demonstration of **tool-level access control**: you'll allow one MCP tool and watch the gateway hide another, so calling it comes back as an `Unknown tool` error.

**Note:** agentgateway is a fast-moving project (it's a Linux Foundation / Agentic AI Foundation project, currently around the v1.2–v1.3 line). Pin the versions shown here, and expect custom resource fields to evolve. Every command below was written against the `v1.2.x` charts and the `agentgateway.dev/v1alpha1` API.

## Table of Contents

- [Prerequisites](#prerequisites)
- [The Repo Layout](#the-repo-layout)
- [Why AI Agents Need Their Own Gateway](#why-ai-agents-need-their-own-gateway)
- [What agentgateway Actually Is](#what-agentgateway-actually-is)
- [The Three Reasons You'd Actually Reach for It](#the-three-reasons-youd-actually-reach-for-it)
- [How agentgateway Touches Cost, Time, and Developer Experience](#how-agentgateway-touches-cost-time-and-developer-experience)
- [The Architecture We'll Build](#the-architecture-well-build)
- [How to Spin Up a kind Cluster](#how-to-spin-up-a-kind-cluster)
- [How to Install agentgateway](#how-to-install-agentgateway)
- [How to Route LLM Traffic Through the Gateway](#how-to-route-llm-traffic-through-the-gateway)
- [How to Connect an MCP Tool Server Through the Gateway](#how-to-connect-an-mcp-tool-server-through-the-gateway)
- [How to Build the Agent with Google ADK](#how-to-build-the-agent-with-google-adk)
- [How to Control Which MCP Tools the Agent Can Use](#how-to-control-which-mcp-tools-the-agent-can-use)
- [How to Get Observability](#how-to-get-observability)
- [How to Build a Live Cost Dashboard with Prometheus and Grafana](#how-to-build-a-live-cost-dashboard-with-prometheus-and-grafana)
- [The Security and Cost Properties Compared](#the-security-and-cost-properties-compared)
- [Common Issues and How to Solve Them](#common-issues-and-how-to-solve-them)
- [Conclusion](#conclusion)

## Prerequisites

For this tutorial, you'll need:

- A machine with [Docker](https://docs.docker.com/get-docker/) and [`kind`](https://kind.sigs.k8s.io/) installed.
- [`kubectl`](https://kubernetes.io/docs/tasks/tools/) and [`helm`](https://helm.sh/docs/intro/install/) (v3+).
- `envsubst` (from the `gettext` package) to inject the GitHub token into a manifest at apply time.
- Node.js (for `npx`, used to run the MCP Inspector verification tool).
- Python 3.10+ (required by the Google ADK agent and the `mcp` SDK it uses).
- An API key for an LLM provider. This guide uses OpenAI; an Anthropic key works too.
- A [GitHub Personal Access Token](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/managing-your-personal-access-tokens) (classic or fine-grained): the agent's tools will be the remote GitHub MCP server, which is perfect for a tool-access demo because it exposes many tools.

## The Repo Layout

Every Kubernetes resource and the agent code live in their own files, so you can clone the repo and run the commands as-is. Run everything below from the repo root.

```
.
├── agentgateway-blog.md
├── agentgateway-cost-dashboard.json
├── github_agent/
│   ├── __init__.py
│   └── agent.py
└── manifests/
    ├── gateway.yaml
    ├── openai-backend.yaml
    ├── openai-route.yaml
    ├── github-mcp-backend.yaml
    ├── mcp-github-route.yaml
    ├── github-tool-rbac.yaml
    ├── podmonitor.yaml
    └── cost-alerts.yaml
```

## Why AI Agents Need Their Own Gateway

Here's a scenario that is playing out in a lot of companies right now.

A team ships their first agent. It needs an LLM, so they paste an OpenAI key into a Kubernetes Secret and mount it. It needs tools, so they wire it directly to a couple of MCP servers: one for GitHub, one for an internal database, one for filesystem access. It works. Everyone's happy.

Then it scales. Now there are eight agents across four teams. Each one holds its own copy of the LLM key. Each one connects directly to whatever MCP servers it likes. Nobody can answer three questions that suddenly matter a lot:

- **Who spent the $14,000 on OpenAI last month, and on which model?**
- **Which agents can call the `delete_repository` tool, and who approved that?**
- **When an agent does something dumb, where's the trace?**

The first instinct is to put the existing API gateway in front of it all. That instinct is wrong, and it's worth understanding *why*, because it explains the entire reason agentgateway exists.

Traditional API gateways are built for one shape of traffic: stateless, REST-style, one request in, pick a backend, one response out. Agent protocols like the **Model Context Protocol (MCP)** and **Agent-to-Agent (A2A)** are a completely different beast:

| Traditional API Gateway       | Agent traffic (MCP / A2A)                                         |
| ----------------------------- | ----------------------------------------------------------------- |
| Stateless request/response    | **Stateful JSON-RPC sessions** with long-lived connections        |
| One request → one backend     | **Session fan-out** across multiple MCP servers at once           |
| Client-initiated only         | **Bidirectional**: servers push events to clients over SSE       |
| Routing by path/header        | **Protocol-aware routing** that parses JSON-RPC message bodies    |
| Static backend mapping        | **Dynamic tool virtualization**: different clients see different tools |

A normal gateway can't filter a `tools/list` response to hide a tool from one caller, because it has no idea what a `tools/list` response *is*. It can't authorize an individual tool call, because the tool name lives inside a JSON-RPC body it never parses. It can't track token usage per model, because it doesn't understand the chat-completions schema. You'd be bolting agent-awareness onto something that was never designed for it.

That's the gap. Agent traffic needs a data plane that speaks these protocols natively.

## What agentgateway Actually Is

[agentgateway](https://agentgateway.dev/) is an open source proxy and control plane, written in Rust, that unifies **HTTP, gRPC, LLM, MCP, and A2A** traffic in a single data plane. It's a project under the Linux Foundation (and the Agentic AI Foundation), not a single vendor's closed product.

The important framing is that it is a *full* HTTP and gRPC proxy with the things you'd expect, such as load balancing, retries, timeouts, TLS, rate limiting, and authorization. On top of that, it implements the pieces that traditional gateways are missing for agents. So you don't run a "normal gateway" and a separate "AI gateway." It's one data plane.

It does three jobs:

1. **LLM Gateway.** It exposes a single, **OpenAI-compatible API** and routes to OpenAI, Anthropic, Gemini, Bedrock, Azure, Ollama, and many more. Your application code stops caring which provider is behind it. You get token metering, cost tracking, budgets, failover, and guardrails for free.

2. **MCP Gateway.** It connects agents to tools over MCP, with **tool federation** (aggregate many MCP servers behind one endpoint), OpenAPI-to-MCP conversion, and **per-tool authentication and authorization**.

3. **A2A Gateway.** It secures agent-to-agent communication so agents can discover and collaborate without exposing their internal tools and state.

It runs anywhere: bare metal, VMs, Docker, or Kubernetes. And on Kubernetes it's built on the standard [Gateway API](https://gateway-api.sigs.k8s.io/), so `Gateway` and `HTTPRoute` resources work exactly as you'd expect, extended with a couple of custom resources (`AgentgatewayBackend`, `AgentgatewayPolicy`) for the agent-specific parts.

## The Three Reasons You'd Actually Reach for It

There are a lot of features. But in practice, teams adopt agentgateway for three reasons:

### Reason 1: Security and governance you can enforce centrally

This is the big one. With agentgateway in the path, you can:

- **No need to give out LLM Keys and tokens to Agents.** The LLM provider key stays with the gateway. The GitHub token stays with the gateway. The agent communicates with the gateway, and the gateway forwards the request to the LLM provider or MCP server with the real credentials. A compromised agent leaks nothing useful.
- **Control which tools an agent can call** with fine-grained, CEL-based RBAC rules, down to the individual tool name, optionally keyed on JWT claims. If a tool isn't allowed, the gateway *hides it from the tool list entirely* and rejects any attempt to call it. This is your defense against over-permissioned agents and against [tool poisoning](https://agentgateway.dev/docs/standalone/latest/) attacks.
- **Apply guardrails and prompt protection** on LLM and MCP traffic in one place.

You'll see this enforced live later in the guide.

### Reason 2: Cost and token visibility

Agent traffic is expensive and, by default, invisible. agentgateway tracks token consumption for every single request and exposes it as a Prometheus metric (`agentgateway_gen_ai_client_token_usage`) with labels for the model, provider, and whether the tokens were input or output. From there you can:

- Calculate cost per request, per model, per user.
- Graph spend in Grafana and alert when a daily budget is crossed.
- Enforce hard token budgets and rate limits per user with the gateway itself.

When finance asks "what did we spend on GPT-4 last week, broken down by team," you have a PromQL query instead of a shrug.

### Reason 3: One data plane for any framework and any provider

agentgateway sits at the network layer, so it is **framework-agnostic**. LangGraph, CrewAI, the OpenAI Agents SDK, and Google ADK all just point at a URL. And because the LLM side is OpenAI-compatible, **you can swap providers without touching agent code**. Change the backend from OpenAI to Anthropic in the gateway, and every agent follows, with no redeploys. One proxy, written in Rust for the throughput and memory profile that long-lived, fanned-out agent sessions demand.

## How agentgateway Touches Cost, Time, and Developer Experience

Here's how those capabilities map to the three things people actually budget for:

| Concern                  | Without a gateway                                                      | With agentgateway                                                                 |
| ------------------------ | --------------------------------------------------------------------- | -------------------------------------------------------------------------------- |
| **Cost**                 | Token spend is opaque; no per-model or per-team breakdown; no budgets  | Per-request token metrics, cost dashboards, PromQL queries, budget alerts, model failover to cheaper models |
| **Time**                 | Each team re-implements auth, secret handling, retries, and logging per agent | Implement it once at the gateway; new agents inherit it by pointing at a URL       |
| **Developer experience** | Devs juggle provider keys and tool tokens, and rewrite code to switch providers | Agents hold no secrets; one OpenAI-compatible endpoint; swap providers with zero code change |

The developer-experience point is the one engineers feel immediately. In the demo below, the agent's code contains a fake API key (`sk-not-a-real-key`) and *no* GitHub token at all, and it still works, because the gateway owns the real credentials.

## The Architecture We'll Build

Everything runs on one `kind` cluster. The agent runs on your laptop and reaches the gateway through a port-forward. The gateway is the only component that holds real secrets.

```
                         ┌──────────────────────────────────────────────┐
                         │                  kind cluster                 │
                         │                                               │
                         │   ┌───────────────────────────────────────┐  │
   ┌─────────────┐       │   │            agentgateway proxy          │  │
   │  Google ADK │       │   │                                        │  │
   │    agent    │       │   │  Route /v1         ──► OpenAI backend   │──┼──► OpenAI API
   │ (your laptop)│ ─────┼──►│   (LLM, OpenAI-compatible)   [secret]  │  │   (real key here)
   │             │       │   │                                        │  │
   │  holds NO   │       │   │  Route /mcp-github ──► GitHub MCP       │──┼──► api.githubcopilot.com
   │   secrets   │       │   │   backend  [+ AgentgatewayPolicy]      │  │   (real PAT here)
   └─────────────┘       │   │                                        │  │
                         │   └───────────────────────────────────────┘  │
                         │            │ metrics :15020  UI :15000        │
                         └────────────┼──────────────────────────────────┘
                                      ▼
                            Prometheus + Grafana (optional OTel stack)
```

The flow when the agent answers a question:

```
1. Agent calls its LLM  ──►  gateway /v1  ──►  injects OpenAI key  ──►  OpenAI
2. LLM decides to use a tool, agent calls it  ──►  gateway /mcp-github
3. Gateway checks the AgentgatewayPolicy:
        tool allowed?  ── yes ─►  inject GitHub PAT  ──►  GitHub MCP server
                       ── no  ─►  hide tool, return "Unknown tool"
4. Every hop emits metrics, logs, and traces.
```

Let's build it.

## How to Spin Up a kind Cluster

If you don't already have a cluster, `kind` gives you a real Kubernetes API in a Docker container in about thirty seconds:

```sh
kind create cluster --name agentgateway-demo
```

Confirm it's up:

```sh
kubectl cluster-info --context kind-agentgateway-demo
```

## How to Install agentgateway

agentgateway on Kubernetes has two parts: a **control plane** (it watches Gateway API and agentgateway custom resources and translates them into proxy config) and the **data plane** proxies it spins up for you.

**Step 1: Install the Kubernetes Gateway API CRDs.** We install the *experimental* channel because it enables a few features (like CORS filters) that make local verification with the MCP Inspector easier.

```sh
kubectl apply --server-side --force-conflicts \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.5.0/experimental-install.yaml
```

**Step 2: Install the agentgateway CRDs with Helm.**

```sh
helm upgrade -i agentgateway-crds oci://cr.agentgateway.dev/charts/agentgateway-crds \
  --create-namespace --namespace agentgateway-system \
  --version v1.2.1 \
  --set controller.image.pullPolicy=Always
```

**Step 3: Install the agentgateway control plane.** The experimental feature gate matches the experimental CRDs from Step 1.

```sh
helm upgrade -i agentgateway oci://cr.agentgateway.dev/charts/agentgateway \
  --namespace agentgateway-system \
  --version v1.2.1 \
  --set controller.image.pullPolicy=Always \
  --set controller.extraEnv.KGW_ENABLE_GATEWAY_API_EXPERIMENTAL_FEATURES=true \
  --wait
```

Verify the control plane is running:

```sh
kubectl get pods -n agentgateway-system
```

```console
NAME                            READY   STATUS    RESTARTS   AGE
agentgateway-5495d98459-46dpk   1/1     Running   0          19s
```

**Step 4: Create the gateway proxy.** This `Gateway` resource ([`manifests/gateway.yaml`](./manifests/gateway.yaml)) uses the `agentgateway` GatewayClass; the control plane sees it and deploys an actual proxy for you.

```sh
kubectl apply -f manifests/gateway.yaml
```

Confirm the proxy deployment came up:

```sh
kubectl get deployment agentgateway-proxy -n agentgateway-system
```

**Step 5: Port-forward the proxy** so your laptop can reach it on `localhost:8080`. Leave this running in its own terminal, because every request from the agent and from `curl` goes here.

```sh
kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 8080:80
```

You now have a working agent-native data plane. It just doesn't route anything yet.

## How to Route LLM Traffic Through the Gateway

We'll give the gateway your LLM provider key once, and never put it anywhere near the agent.

**Step 1: Store the provider key as a Secret.** We create it imperatively rather than from a file, so your key never lands in a YAML you might commit.

```sh
export OPENAI_API_KEY='<your-openai-api-key>'

kubectl create secret generic openai-secret \
  -n agentgateway-system \
  --from-literal=Authorization="$OPENAI_API_KEY"
```

**Step 2: Define the LLM backend.** The `AgentgatewayBackend` ([`manifests/openai-backend.yaml`](./manifests/openai-backend.yaml)) describes the provider and points at the secret for auth.

```sh
kubectl apply -f manifests/openai-backend.yaml
```

> **Want Anthropic instead?** Swap `provider.openai` for `provider.anthropic` and use an Anthropic key in the secret. The agent code does not change at all, because the agent only ever speaks the OpenAI-compatible API to the gateway.

**Step 3: Route `/v1` to the LLM backend.** We use the `/v1` path prefix so that the standard OpenAI path `/v1/chat/completions` lands here, and so it never collides with the `/mcp-github` route we add next ([`manifests/openai-route.yaml`](./manifests/openai-route.yaml)).

```sh
kubectl apply -f manifests/openai-route.yaml
```

**Step 4: Prove it works.** Notice there is no `Authorization` header in this `curl`. The gateway adds it.

```sh
curl "localhost:8080/v1/chat/completions" -H content-type:application/json -d '{
   "model": "gpt-4o-mini",
   "messages": [{"role": "user", "content": "Say hello in one short sentence."}]
 }' | jq .choices[0].message.content
```

If you get a sentence back, your gateway is now a credential-free LLM endpoint.

## How to Connect an MCP Tool Server Through the Gateway

For tools, we'll front the **remote GitHub MCP server**. It's a great choice for this demo because it exposes many tools (`get_me`, `search_repositories`, `list_issues`, and more), which lets us allow one and block another in the next section.

**Step 1: Store your GitHub token.**

```sh
export GH_PAT='<your-github-personal-access-token>'
```

**Step 2: Define the MCP backend.** This is a `static` target pointing at GitHub's MCP endpoint over HTTPS ([`manifests/github-mcp-backend.yaml`](./manifests/github-mcp-backend.yaml)).

```sh
kubectl apply -f manifests/github-mcp-backend.yaml
```

**Step 3: Route `/mcp-github` to it, and inject the GitHub token.** The `RequestHeaderModifier` filter is where the gateway attaches your PAT, so the agent never sees it. The CORS filter lets the browser-based MCP Inspector connect during verification. The manifest ([`manifests/mcp-github-route.yaml`](./manifests/mcp-github-route.yaml)) keeps a `${GH_PAT}` placeholder, and `envsubst` fills it in at apply time so the token stays out of git.

```sh
envsubst < manifests/mcp-github-route.yaml | kubectl apply -f -
```

**Step 4: Verify with the MCP Inspector.** This confirms the tool path works before we put an agent on top of it.

```sh
npx @modelcontextprotocol/inspector@0.21.2 \
  --cli http://localhost:8080/mcp-github \
  --transport http \
  --method tools/call \
  --tool-name get_me
```

You should get back a JSON blob describing your GitHub profile. The gateway is now a credential-free tool endpoint, too.

## How to Build the Agent with Google ADK

Now the fun part. We'll build a small agent with [Google's Agent Development Kit](https://google.github.io/adk-docs/) that points *both* its model and its tools at the gateway.

**Step 1: Set up a clean Python environment.** Use a virtualenv on Python 3.10+ so that `adk` and `python` resolve to the same interpreter, and install the `mcp` SDK explicitly. ADK needs `mcp` for MCP tools but does not install it by default, and a stray system Python without it is the most common reason `adk run` later fails with an import error.

```sh
python3 -m venv .venv
source .venv/bin/activate
pip install -U pip
pip install google-adk litellm mcp
```

Confirm the venv's `adk` is the one on your PATH and that the MCP import resolves before going further:

```sh
which adk    # expect .../.venv/bin/adk   (if not, run: hash -r)
python -c "from google.adk.tools.mcp_tool import McpToolset; print('imports OK')"
```

**Step 2: Create the agent.** The agent is a small two-file package, [`github_agent/__init__.py`](./github_agent/__init__.py) and [`github_agent/agent.py`](./github_agent/agent.py). The whole thing is one `Agent(...)` definition. The lines that matter both point at the gateway, and neither carries a real secret:

```python
# github_agent/agent.py (excerpt)
model=LiteLlm(
    model="openai/gpt-4o-mini",
    api_base="http://localhost:8080/v1",   # LLM through the gateway
    api_key="sk-not-a-real-key",           # gateway holds the real key
),
tools=[
    McpToolset(
        connection_params=StreamableHTTPConnectionParams(
            url="http://localhost:8080/mcp-github",   # tools through the gateway
        )
    )
],
```

Look at what this agent does *not* contain: a real model key, and a GitHub token. Both live in the gateway. That is the entire developer-experience and security story.

**Step 3: Run it.** From the directory *above* `github_agent/`:

```sh
adk run github_agent
```

Ask it two things:

- *"What's my GitHub username and profile?"* → it calls the `get_me` tool and answers.
- *"Search GitHub for popular kubernetes repositories."* → it calls the `search_repositories` tool and answers.

Both work right now, because we haven't restricted anything yet. That's exactly the problem we're about to fix.

### How a single turn flows through the gateway

Now that it works, here is what actually happens on the wire. The agent is the orchestrator. It makes a series of separate calls, and every one passes through agentgateway, which injects the right credential and applies the tool policy on each hop.

![Sequence diagram of one ADK agent turn flowing through agentgateway to the GitHub MCP server and OpenAI](./images/agent-request-flow.png)

Walk through a question like "what is my GitHub username":

1. **Tool discovery.** The agent calls `proxy/mcp-github`. The `mcp-github` HTTPRoute adds the `Authorization: Bearer <PAT>` header and forwards to `api.githubcopilot.com` through the `github-mcp-backend`. This is the MCP `tools/list` call.
2. **A filtered tool list comes back.** GitHub returns its tools through the gateway. If an `AgentgatewayPolicy` is attached, the gateway removes any tool the caller is not allowed to use before the list reaches the agent. The agent now knows which tools it can offer.
3. **First model call.** The agent calls `proxy/v1/chat/completions`. The `openai` HTTPRoute adds the OpenAI key and forwards to the provider defined in the `openai` AgentgatewayBackend. The request body carries the system instruction, the user question, and the tool schemas from step 2. The model never sees GitHub directly. It only sees the schemas the agent forwarded, so a tool hidden by policy is not even an option it can pick.
4. **The model picks a tool.** It reads the prompt and replies, not with an answer, but with a request to call `get_me`.
5. **Tool execution.** The agent calls `proxy/mcp-github` again, this time the MCP `tools/call` method for `get_me`. The gateway injects the PAT, checks the policy, forwards to GitHub, and the result comes back to the agent.
6. **Second model call.** The agent calls `proxy/v1/chat/completions` again. This is the "LLM, again" step. The model turns the tool result into a written answer, and the agent returns it to you.

The detail that trips people up is what that second model call actually sends. Each `/v1` call carries the entire conversation so far, because the gateway is stateless per request and the agent rebuilds the message list every time:

- First call: `[system, user]` plus the tool schemas.
- Second call: `[system, user, assistant(tool_call: get_me), tool(get_me result)]` plus the same schemas.

So the second prompt is the first one with two messages appended, the model's own tool-call request and the tool's result. That growing, largely repeated history is why the input token count is high and why provider prompt caching covers most of it on the second call.

Two things to hold onto. Both hops are credential-injected by the gateway, the OpenAI key on `/v1` and the GitHub PAT on `/mcp-github`, so the agent holds neither secret. And every step above is a line in the proxy logs, which is why those few log entries tell the whole story of a turn.

## How to Control Which MCP Tools the Agent Can Use

This is the centerpiece. We're going to tell the gateway that this backend may only use the `get_me` tool, and that everything else is denied. Then we'll watch `search_repositories`, which worked a moment ago, get rejected.

The mechanism is an `AgentgatewayPolicy` attached to the MCP backend. Its authorization rules are [CEL expressions](https://cel.dev/); rules are OR-ed together, and if a tool matches none of them, it is denied. Critically, the agent isn't asked to behave. The **gateway** refuses to forward the call.

**Step 1: Apply the allow-list policy** ([`manifests/github-tool-rbac.yaml`](./manifests/github-tool-rbac.yaml)).

```sh
kubectl apply -f manifests/github-tool-rbac.yaml
```

**Step 2: Watch the blocked call (the deterministic proof).** Run the Inspector CLI again, this time against the now-forbidden `search_repositories` tool:

```sh
npx @modelcontextprotocol/inspector@0.21.2 \
  --cli http://localhost:8080/mcp-github \
  --transport http \
  --method tools/call \
  --tool-name search_repositories \
  --tool-arg query="kubernetes"
```

The gateway does not just deny the call, it behaves as if the tool does not exist, because the allow-list filtered `search_repositories` out of this caller's view:

```console
Failed to call tool search_repositories: Streamable HTTP error: Error POSTing to endpoint: {"jsonrpc":"2.0","id":2,"error":{"code":-32602,"message":"Unknown tool: search_repositories"}}
```

Now confirm the allowed tool still works:

```sh
npx @modelcontextprotocol/inspector@0.21.2 \
  --cli http://localhost:8080/mcp-github \
  --transport http \
  --method tools/call \
  --tool-name get_me
```

That one returns your profile as before. One tool allowed, one tool blocked, enforced entirely at the gateway.

**Step 3: See it from the agent's side.** Re-run the agent:

```sh
adk run github_agent
```

- *"What's my GitHub username?"* → still works (`get_me` is allowed).
- *"Search GitHub for popular kubernetes repositories."* → `search_repositories` is no longer in the agent's tool list at all, so the model cannot pick it. If it does try a cached name, the gateway returns `Unknown tool`, and the agent tells you plainly that it cannot search.

There's a subtle, important detail here. When the gateway lists tools for a caller, it **filters out** the ones they can't use. So a well-behaved agent won't even be tempted to call a blocked tool, because it never sees it in the first place, and a misbehaving one that calls the name anyway gets the `Unknown tool` rejection above. That's defense in depth, where the tool is both hidden and refused.

If you want per-identity rules instead of a blanket allow-list, you combine this with MCP authentication and reference JWT claims in the CEL, for example `'jwt.sub == "alice" && mcp.tool.name == "get_me"'`. The variables available include `mcp.tool.name`, `mcp.tool.target`, `mcp.prompt.name`, `mcp.resource.name`, and any JWT claim via `jwt.<claim>`.

## How to Get Observability

You can't govern what you can't see. The gateway emits Prometheus metrics, structured logs, and OpenTelemetry traces out of the box.

### The quick look: the metrics endpoint

Port-forward the proxy's metrics port and read it directly:

```sh
kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 15020 &
curl -s localhost:15020/metrics | grep gen_ai_client_token_usage
```

You'll see the token-usage histogram that powers all cost tracking:

```console
agentgateway_gen_ai_client_token_usage_sum{gen_ai_operation_name="chat",gen_ai_request_model="gpt-4o-mini",gen_ai_system="openai",gen_ai_token_type="input"} 342
agentgateway_gen_ai_client_token_usage_count{gen_ai_operation_name="chat",gen_ai_request_model="gpt-4o-mini",gen_ai_system="openai",gen_ai_token_type="input"} 5
```

The labels (`gen_ai_request_model`, `gen_ai_system`, `gen_ai_token_type`) are what let you slice spend by model, provider, and direction. On the MCP side, look for the tool-call metrics to see which tools are being used and how often.

The labels are what let you compute cost, which we do with a real dashboard in the next section.

### The Admin UI

For a fast visual sanity check of what the proxy is actually running, port-forward the UI:

```sh
kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 15000
```

Then open `http://localhost:15000/ui/` and browse to **Traffic → Routes** to inspect your routes and backends.

## How to Build a Live Cost Dashboard with Prometheus and Grafana

The metrics endpoint is fine for a peek, but the real payoff is a live dashboard that shows token throughput and an estimated dollar figure as your agents run. Everything in this section stays inside the same `kind` cluster. The proxy already exposes metrics on port `15020`, so we add Prometheus to scrape it and Grafana to draw it.

```
   agent / curl traffic
           │
           ▼
   ┌──────────────────────┐     scrape :15020/metrics
   │  agentgateway proxy   │◄──────────────────────────┐
   │  (LLM + MCP traffic)  │                            │
   └──────────────────────┘                            │
           │ exposes                          ┌──────────────────┐
           ▼                                  │    Prometheus     │
   token usage metric ──────────────────────►│  (scrapes + TSDB) │
                                              └──────────────────┘
                                                       │ query
                                                       ▼
                                              ┌──────────────────┐
                                              │      Grafana      │
                                              │  cost dashboard   │
                                              └──────────────────┘
```

### Step 1: Install Prometheus and Grafana

The `kube-prometheus-stack` Helm chart bundles Prometheus, Grafana, the Prometheus Operator, and a Grafana sidecar that auto-loads dashboards from labeled ConfigMaps. The two `NilUsesHelmValues=false` flags matter. Without them, the operator only picks up `PodMonitor` resources that carry its own release label, and the monitor we create next would be silently ignored.

```sh
helm upgrade --install kube-prometheus-stack kube-prometheus-stack \
  --repo https://prometheus-community.github.io/helm-charts \
  --namespace telemetry --create-namespace \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false \
  --wait
```

Confirm the stack is up. It pulls a few images, so give it a minute on first run.

```sh
kubectl get pods -n telemetry
```

### Step 2: Make Prometheus scrape the gateway

First, confirm the label on the proxy pod so the monitor selects it. This one step saves the most debugging time.

```sh
kubectl get pods -n agentgateway-system --show-labels | grep proxy
```

agentgateway's own scrape configuration keys on the label `kgateway=kube-gateway` for data plane proxies, which is what the `PodMonitor` below uses. If your output shows a different label that uniquely identifies the proxy pod, for example `gateway.networking.k8s.io/gateway-name=agentgateway-proxy`, edit the `selector` in [`manifests/podmonitor.yaml`](./manifests/podmonitor.yaml) before applying it.

```sh
kubectl apply -f manifests/podmonitor.yaml
```

Confirm Prometheus picked up the target. Port-forward Prometheus, open `http://localhost:9090/targets`, and look for `podMonitor/agentgateway-system/agentgateway-proxy` in the `UP` state.

```sh
kubectl port-forward -n telemetry svc/kube-prometheus-stack-prometheus 9090
```

### Step 3: Generate some agent traffic

A dashboard with no traffic is a flat line. Keep the port-forward on `8080` from earlier running, then in a new terminal send a burst of LLM calls through the gateway:

```sh
for i in $(seq 1 50); do
  curl -s "localhost:8080/v1/chat/completions" \
    -H content-type:application/json \
    -d '{"model":"gpt-4o-mini","messages":[{"role":"user","content":"Give me one random fact in a single sentence."}]}' \
    > /dev/null
  echo "request $i sent"
  sleep 2
done
```

You can also just chat with the ADK agent a few more times. Either way, every call increments the token metric.

### Step 4: Confirm the metric in Prometheus

Before touching Grafana, confirm the data landed. With the port-forward on `9090` running, open `http://localhost:9090/graph` and run:

```promql
agentgateway_gen_ai_client_token_usage_sum
```

You should see series with labels like `gen_ai_request_model="gpt-4o-mini"` and `gen_ai_token_type="input"`. If they are here, Grafana is just drawing what Prometheus already has.

### Step 5: Import the cost dashboard

The dashboard is the file [`agentgateway-cost-dashboard.json`](./agentgateway-cost-dashboard.json) that ships alongside this guide. The Grafana sidecar auto-imports any ConfigMap in the `telemetry` namespace labeled `grafana_dashboard=1`, so from the directory that holds the file:

```sh
kubectl -n telemetry create configmap agentgateway-cost-dashboard \
  --from-file=agentgateway-cost-dashboard.json

kubectl -n telemetry label configmap agentgateway-cost-dashboard grafana_dashboard=1
```

Then port-forward Grafana, log in with `admin` / `prom-operator`, and open the **agentgateway: Agent LLM Cost and Usage** dashboard under **Dashboards**.

```sh
kubectl port-forward -n telemetry deployment/kube-prometheus-stack-grafana 3000
```

With the traffic loop still running, the panels fill in within a scrape interval or two. If you would rather not use the file, build the same panels by hand from the queries in the next section.

### The panels and the PromQL behind them

Here is every query in the dashboard, which doubles as a cheat sheet for ad hoc exploration in the Prometheus graph view.

| Panel | What it shows | PromQL |
| --- | --- | --- |
| Token throughput (input vs output) | Tokens per second, split by direction | `sum by (gen_ai_token_type) (rate(agentgateway_gen_ai_client_token_usage_sum[5m]))` |
| Token throughput by model | Which models are burning tokens | `sum by (gen_ai_request_model) (rate(agentgateway_gen_ai_client_token_usage_sum[5m]))` |
| Estimated spend (last 1h) | A live dollar figure | `(sum(increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type="input"}[1h])) / 1000000) * 0.15 + (sum(increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type="output"}[1h])) / 1000000) * 0.60` |
| LLM requests per second by status | HTTP status of LLM-route traffic only | `sum by (status) (rate(agentgateway_requests_total{route="agentgateway-system/openai"}[5m]))` |
| MCP transport requests (by method and status) | Raw HTTP on the MCP route, where the 405s live | `sum by (method, status) (rate(agentgateway_requests_total{route="agentgateway-system/mcp-github"}[5m]))` |
| Blocked tool-call attempts (total) | Count of calls to tools outside the allow-list | `sum(agentgateway_mcp_requests_total{method="tools/call", resource!="get_me"})` |
| Blocked tool-call attempts over time (by tool) | When and which blocked tools were attempted | `sum by (resource) (rate(agentgateway_mcp_requests_total{method="tools/call", resource!="get_me"}[5m]))` |
| MCP tool calls over time (by tool) | Which tools are being called, over time | `sum by (resource) (rate(agentgateway_mcp_requests_total{method="tools/call"}[5m]))` |
| Total MCP tool calls (by tool) | How many times each tool was called | `sum by (resource) (agentgateway_mcp_requests_total{method="tools/call"})` |

A note on the MCP metric. Tool activity is exposed as `agentgateway_mcp_requests_total`, with a `method` label (`tools/list`, `tools/call`, `initialize`) and, for tool calls, a `resource` label that holds the tool name. So `agentgateway_mcp_requests_total{method="tools/call", resource="get_me"}` is the per-tool call count. One subtlety worth knowing: the gateway counts the attempt even when a tool is blocked, so a tool you have hidden by policy can still show a rising count here. The metric records that a call was attempted, not whether it was allowed, so check the proxy logs to confirm the verdict. If the names differ on your build, run `curl -s localhost:15020/metrics | grep mcp` to see what is exposed.

A word on HTTP status codes, because this trips people up. Scope the LLM status panel to the OpenAI route, otherwise MCP traffic leaks into it and you will see a lot of `405`s. Those `405`s are not blocked tools. They are MCP Streamable HTTP transport: the client issues a `GET` to open an SSE stream, or a `DELETE` to end a session, and that method is not allowed on the endpoint. A blocked tool is the opposite. It returns HTTP `200` with the `-32602 Unknown tool` body, so it never appears as an HTTP error. To see blocked attempts, watch the per-tool MCP panels instead: a tool that is not in your allow-list but still shows a call count is being attempted and rejected.

The dashboard turns that into two dedicated panels by counting `tools/call` for any tool outside the allow-list, using `resource!="get_me"` because `get_me` is the only allowed tool here. Adjust that filter to match your own allow-list. Two caveats. The query assumes denied calls still record the real tool name, which this build does, and it infers "blocked" from "not allowed" rather than reading a verdict, because the metric carries no allowed-versus-denied label. If you want the literal `-32602 Unknown tool` text on a dashboard rather than a count, that lives only in the logs, not the metrics: ship the proxy logs to Loki and build a logs panel on the `Unknown tool` entries.

### How to turn tokens into dollars

There is no magic in the spend panel. It multiplies token counts by your provider's price:

```
cost = (input_tokens / 1,000,000 × input_price) + (output_tokens / 1,000,000 × output_price)
```

The dashboard keeps the two prices in hidden variables, `price_in` and `price_out`, defaulting to example values for a small model (0.15 and 0.60 USD per million tokens). Prices change often and vary by model, so treat those as placeholders. To set your real rates, open the dashboard settings, go to **Variables**, and edit `price_in` and `price_out`. The `increase(...[1h])` function gives the tokens consumed in the last hour, so the stat reads as spend over that window.

### See the blocked tool call on the dashboard

The last panel ties back to the access-control section. If you applied the `AgentgatewayPolicy` that allows only `get_me`, every attempt to call another tool is rejected, and those rejections show up as tool-call errors. With the dashboard open, run a handful of blocked calls:

```sh
for i in $(seq 1 5); do
  npx @modelcontextprotocol/inspector@0.21.2 \
    --cli http://localhost:8080/mcp-github \
    --transport http \
    --method tools/call \
    --tool-name search_repositories \
    --tool-arg query="kubernetes"
  sleep 1
done
```

Each one comes back as `Unknown tool`, because the policy hides `search_repositories`. Even so, the gateway records the attempt, so `search_repositories` still appears on the per-tool panels with its own count. A blocked tool showing a rising call count is itself a useful signal that something is trying to reach it. The metric counts the attempt, not the verdict, so check the proxy logs to confirm each one was rejected.

### How to alert on spend

You do not want to watch a dashboard all day. A `PrometheusRule` ([`manifests/cost-alerts.yaml`](./manifests/cost-alerts.yaml)) alerts when estimated daily spend crosses a threshold. The `release: kube-prometheus-stack` label is what makes the operator pick the rule up.

```sh
kubectl apply -f manifests/cost-alerts.yaml
```

Adjust the prices and the `> 50` threshold to your budget by editing the file.

## The Security and Cost Properties Compared

Here's the before-and-after, the way your security and platform teams will evaluate it:

| Property                     | Agents wired directly                              | Agents behind agentgateway                                  |
| ---------------------------- | ------------------------------------------------- | ----------------------------------------------------------- |
| LLM provider key location    | Copied into every agent                            | One secret in the gateway; agents hold a fake key           |
| Tool credential location     | Copied into every agent                            | Injected by the gateway; agents hold none                   |
| Tool permissions             | Agent can call any tool the server exposes         | Allow-listed per backend (and per identity) with CEL RBAC   |
| Blocking a dangerous tool    | Hope the prompt says "don't"                        | Tool hidden by policy; calling it returns `Unknown tool` |
| Cost visibility              | Provider invoice, after the fact                   | Per-request token metrics, live PromQL, budget alerts       |
| Switching LLM providers      | Code change in every agent                          | One backend change; zero agent changes                      |
| Observability                | Per-agent, if anyone built it                       | Metrics, logs, and traces for all agents, centrally         |

## Common Issues and How to Solve Them

| Symptom                                                       | Likely cause                                                              | Fix                                                                                          |
| ------------------------------------------------------------ | ------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------- |
| `404` on `/v1/chat/completions`                              | LLM `HTTPRoute` path prefix doesn't match, or port-forward is down       | Confirm the route uses `PathPrefix: /v1` and that `kubectl port-forward ...8080:80` is live |
| Agent's tool calls hang or fail to connect                  | MCP route or backend misconfigured, or wrong transport                   | Verify with the MCP Inspector CLI first; ensure the agent uses `StreamableHTTPConnectionParams` against `/mcp-github` |
| Every tool returns `Unknown tool`                  | An `AgentgatewayPolicy` allow-list matched nothing, so every tool is hidden                       | Widen the CEL or delete the policy to reset           |
| Gateway proxy `Gateway` has no address for a while           | The control plane is still reconciling                                    | Give it a minute; on `kind` you'll use the port-forward, not an external IP, anyway          |
| `helm` install fails on the OCI chart                        | Older Helm without OCI support                                            | Use Helm v3.8+; OCI registries are enabled by default there                                 |
| CORS filter rejected by the API server                      | Standard Gateway API CRDs installed, not experimental                    | Re-apply the `experimental-install.yaml` CRDs and the experimental feature-gate Helm flag    |
| LiteLLM error about a missing/invalid key                   | LiteLLM still wants *a* key even though the gateway supplies the real one | Keep the placeholder `api_key="sk-not-a-real-key"`; it just needs to be non-empty            |
| Proxy target missing or `DOWN` in Prometheus | The `PodMonitor` selector does not match the proxy pod, or the operator ignores the monitor | Run `kubectl get pods -n agentgateway-system --show-labels` and fix the `selector`; confirm the `podMonitorSelectorNilUsesHelmValues=false` flag |
| Target `UP` but no `agentgateway_gen_ai_*` series | No LLM traffic yet, or the wrong port | Run the traffic loop and confirm metrics on `:15020/metrics` |
| Grafana panels say "datasource not found" | The dashboard datasource variable did not auto-select | Pick Prometheus from the datasource dropdown at the top of the dashboard |
| Dashboard never appears in Grafana | The ConfigMap is unlabeled or in the wrong namespace | It must be in the `telemetry` namespace and labeled `grafana_dashboard=1` |
| Estimated spend shows 0 | `increase()` needs at least two samples in the window | Send traffic and wait a couple of scrape intervals |
| `curl: Failed writing body` (zsh on macOS) | You piped an error response into `jq .choices[0].message.content`, which has no such field, so `jq` closes the pipe before curl finishes | Read the raw body with bare `jq` or `curl -i`; it shows the real error |
| LLM call returns `429 insufficient_quota` | The OpenAI API account has no credit. A ChatGPT Plus or Pro subscription does not fund the API, which is billed separately | Add a payment method and credit at platform.openai.com under Billing, or point the backend at another provider |
| `adk run` fails with `No module named 'mcp'` or `cannot import name 'McpToolset'` | The `mcp` SDK is missing, or `adk` runs under a different Python than your venv | In an activated venv on Python 3.10+, run `pip install google-adk litellm mcp`, then verify `which adk` points into `.venv` |

## Conclusion

You started with the problem every team hits the moment their second agent ships: secrets scattered across agents, no control over which tools they can call, and no idea what any of it costs. Then you put a single, agent-native data plane in front of all of it.

Here's what you accomplished in this tutorial:

1. Understood why a traditional API gateway can't govern MCP and A2A traffic, and what agentgateway does instead.
2. Stood up agentgateway on a `kind` cluster with Helm and the Kubernetes Gateway API.
3. Routed LLM traffic through the gateway's OpenAI-compatible endpoint, with the provider key held only by the gateway.
4. Fronted a multi-tool MCP server through the gateway, with the tool credential injected by the gateway.
5. Built a Google ADK agent whose model *and* tools both flow through the gateway, while the agent itself holds no real secrets at all.
6. Enforced tool-level access control with an `AgentgatewayPolicy`, and watched the gateway hide a forbidden tool so the call returns `Unknown tool`.
7. Pulled token-usage metrics straight from the gateway's metrics endpoint.
8. Installed Prometheus and Grafana on the cluster and scraped the proxy with a `PodMonitor`.
9. Built a live Grafana cost dashboard with token throughput, per-model usage, and an estimated dollar figure, made blocked tool calls visible on it, and added an alert when spend crosses a budget.

None of these pieces are exotic. MCP, the Gateway API, Prometheus, and OpenTelemetry are all mature. What agentgateway does is assemble them into one place where you can finally answer the three questions from the start of this article: who spent what, who can call which tool, and where's the trace. As your fleet of agents grows from one to fifty, that single control point is the difference between a platform and a pile of duct tape.

---

*If this was useful, the agentgateway project lives at [agentgateway.dev](https://agentgateway.dev/) and on [GitHub](https://github.com/agentgateway/agentgateway).*
