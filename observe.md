# How to See What Your AI Agents Cost: A Prometheus and Grafana Dashboard for agentgateway

In this article, you'll learn how to turn agentgateway's raw token metrics into a live Grafana dashboard that shows what your agents are spending on LLM calls in real time, broken down by model, with an estimated dollar figure on screen.

This is the companion to the main guide, [agentgateway-blog.md](./agentgateway-blog.md). That guide put a Google ADK agent behind agentgateway so its model and tools both flow through the gateway. Here we make the most valuable side effect of that setup visible: every token the agent burns is already being counted, and we just need to graph it.

Who this is for:

- Platform engineers and SREs who already have agentgateway running and now want a cost and usage dashboard for it.
- Anyone who finished part one and wants to actually watch the `agentgateway_gen_ai_client_token_usage` metric move.

What you'll build:

- Prometheus and Grafana running on the same `kind` cluster as the gateway.
- A `PodMonitor` that makes Prometheus scrape the gateway proxy's metrics.
- A ready-to-import Grafana dashboard with token throughput, per-model usage, an estimated-spend stat, request status, and tool-call panels.
- An optional alert that fires when estimated daily spend crosses a threshold.

## Table of Contents

- [Prerequisites](#prerequisites)
- [Why Token Metrics Beat the Provider Invoice](#why-token-metrics-beat-the-provider-invoice)
- [The Observability Architecture](#the-observability-architecture)
- [How to Install Prometheus and Grafana](#how-to-install-prometheus-and-grafana)
- [How to Make Prometheus Scrape the Gateway](#how-to-make-prometheus-scrape-the-gateway)
- [How to Generate Some Agent Traffic](#how-to-generate-some-agent-traffic)
- [How to Confirm the Metric in Prometheus](#how-to-confirm-the-metric-in-prometheus)
- [How to Import the Cost Dashboard](#how-to-import-the-cost-dashboard)
- [The Panels and the PromQL Behind Them](#the-panels-and-the-promql-behind-them)
- [How to Turn Tokens into Dollars](#how-to-turn-tokens-into-dollars)
- [Bonus: Watch a Blocked Tool Call on the Dashboard](#bonus-watch-a-blocked-tool-call-on-the-dashboard)
- [How to Alert on Spend](#how-to-alert-on-spend)
- [Common Issues and How to Solve Them](#common-issues-and-how-to-solve-them)
- [Conclusion](#conclusion)

## Prerequisites

This guide assumes you finished the main blog and still have it running. Specifically, you need:

- The `kind` cluster from part one, with the agentgateway control plane and the `agentgateway-proxy` gateway installed.
- The OpenAI (or Anthropic) `AgentgatewayBackend` and the `/v1` `HTTPRoute`, so the gateway is actually proxying LLM traffic and producing token metrics.
- The port-forward on `localhost:8080` still running (`kubectl port-forward deployment/agentgateway-proxy -n agentgateway-system 8080:80`), so you can send traffic.
- The dashboard file [`agentgateway-cost-dashboard.json`](./agentgateway-cost-dashboard.json) saved in your working directory.
- `helm` v3.8+ and `kubectl`.

If you do not have the gateway running yet, start with [agentgateway-blog.md](./agentgateway-blog.md) and come back here.

## Why Token Metrics Beat the Provider Invoice

The provider invoice tells you what you spent last month, in one number, after you can no longer do anything about it. It cannot tell you which agent, which model, or which team drove the cost.

agentgateway counts tokens for every request as it passes through, and exposes them as a Prometheus histogram named `agentgateway_gen_ai_client_token_usage`. The metric carries labels that turn that one invoice number into something you can actually act on:

- `gen_ai_token_type`, which is `input` or `output`.
- `gen_ai_request_model`, the model the agent asked for.
- `gen_ai_response_model`, the model that actually answered.
- `gen_ai_system`, the provider, such as `openai` or `anthropic`.
- `gen_ai_operation_name`, such as `chat`.

Once those land in Prometheus, cost is just arithmetic, and Grafana draws the picture. That is what the rest of this guide wires up.

## The Observability Architecture

Nothing leaves the cluster. The proxy already exposes metrics on port `15020`. We add Prometheus to scrape it and Grafana to draw it.

```
   agent / curl traffic
           │
           ▼
   ┌──────────────────────┐      scrape :15020/metrics
   │  agentgateway proxy   │◄──────────────────────────┐
   │  (LLM + MCP traffic)  │                            │
   └──────────────────────┘                            │
           │ exposes                          ┌──────────────────┐
           ▼                                  │    Prometheus     │
   agentgateway_gen_ai_client_token_usage ───►│  (scrapes + TSDB) │
                                              └──────────────────┘
                                                       │ query
                                                       ▼
                                              ┌──────────────────┐
                                              │      Grafana      │
                                              │  cost dashboard   │
                                              └──────────────────┘
```

## How to Install Prometheus and Grafana

The `kube-prometheus-stack` Helm chart bundles Prometheus, Grafana, the Prometheus Operator, and a Grafana sidecar that auto-loads dashboards from labeled ConfigMaps. That last part is what lets us ship a dashboard as a file.

Install it into a `telemetry` namespace. The two `NilUsesHelmValues=false` flags are important. Without them, the operator only picks up `PodMonitor` and `ServiceMonitor` resources that carry its own release label, and the monitor we create next would be silently ignored.

```sh
helm upgrade --install kube-prometheus-stack kube-prometheus-stack \
  --repo https://prometheus-community.github.io/helm-charts \
  --namespace telemetry --create-namespace \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.ruleSelectorNilUsesHelmValues=false \
  --wait
```

Verify the stack is up. This pulls a few images, so give it a minute on first run.

```sh
kubectl get pods -n telemetry
```

```console
NAME                                                     READY   STATUS    RESTARTS   AGE
kube-prometheus-stack-grafana-6c9d4c8f5b-abcde           3/3     Running   0          90s
kube-prometheus-stack-kube-state-metrics-7d9c...         1/1     Running   0          90s
kube-prometheus-stack-operator-5f7c...                   1/1     Running   0          90s
kube-prometheus-stack-prometheus-node-exporter-xyz       1/1     Running   0          90s
prometheus-kube-prometheus-stack-prometheus-0            2/2     Running   0          80s
```

## How to Make Prometheus Scrape the Gateway

We tell Prometheus to scrape the proxy with a `PodMonitor`. The proxy exposes its metrics on port `15020` at `/metrics`.

First, confirm the label on the proxy pod so the monitor selects it. This one step saves the most debugging time.

```sh
kubectl get pods -n agentgateway-system --show-labels | grep proxy
```

agentgateway's own scrape configuration keys on the label `kgateway=kube-gateway` for data plane proxies, which is what the `PodMonitor` below uses. If your output shows a different label that uniquely identifies the proxy pod, for example `gateway.networking.k8s.io/gateway-name=agentgateway-proxy`, use that in the `selector` instead.

Apply the `PodMonitor`:

```sh
kubectl apply -f- <<EOF
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: agentgateway-proxy
  namespace: agentgateway-system
  labels:
    release: kube-prometheus-stack
spec:
  namespaceSelector:
    matchNames:
      - agentgateway-system
  selector:
    matchLabels:
      kgateway: kube-gateway
  podMetricsEndpoints:
    - targetPort: 15020
      path: /metrics
      interval: 15s
EOF
```

Now confirm Prometheus actually picked up the target. Port-forward Prometheus:

```sh
kubectl port-forward -n telemetry svc/kube-prometheus-stack-prometheus 9090
```

Open `http://localhost:9090/targets` and look for a target under `podMonitor/agentgateway-system/agentgateway-proxy`. Its state should be `UP`. If it is missing, jump to [Common Issues](#common-issues-and-how-to-solve-them).

## How to Generate Some Agent Traffic

A dashboard with no traffic is a flat line. Generate some LLM calls through the gateway so the token metric grows. Keep the part-one port-forward on `8080` running, then in a new terminal run a short loop:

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

You can also just chat with the ADK agent from part one a few times. Either way, every call passes through the gateway and increments the token metric. Let it run while you set up the dashboard, so there is fresh data to look at.

## How to Confirm the Metric in Prometheus

Before touching Grafana, confirm the data is in Prometheus. With the port-forward on `9090` still running, open `http://localhost:9090/graph` and run:

```promql
agentgateway_gen_ai_client_token_usage_sum
```

You should see one or more series, with labels like `gen_ai_request_model="gpt-4o-mini"` and `gen_ai_token_type="input"`. If you see series here, the hard part is done. Grafana is just drawing what Prometheus already has.

## How to Import the Cost Dashboard

The dashboard is the file [`agentgateway-cost-dashboard.json`](./agentgateway-cost-dashboard.json). There are two ways to load it.

### Option A: Ship it as a ConfigMap (recommended)

The Grafana sidecar auto-imports any ConfigMap in the `telemetry` namespace labeled `grafana_dashboard=1`. From the directory that holds the JSON file:

```sh
kubectl -n telemetry create configmap agentgateway-cost-dashboard \
  --from-file=agentgateway-cost-dashboard.json

kubectl -n telemetry label configmap agentgateway-cost-dashboard grafana_dashboard=1
```

Within a minute the sidecar picks it up. This is the reproducible path, because the dashboard lives in version control as code.

### Option B: Import through the UI

Port-forward Grafana and import by hand:

```sh
kubectl port-forward -n telemetry deployment/kube-prometheus-stack-grafana 3000
```

Open `http://localhost:3000`, log in with `admin` / `prom-operator`, then go to **Dashboards > New > Import** and paste the contents of the JSON file.

### Open it

With Grafana port-forwarded on `3000`, open it and go to **Dashboards**. Open **agentgateway: Agent LLM Cost and Usage**. With the traffic loop still running, the panels start filling in within a scrape interval or two.

## The Panels and the PromQL Behind Them

If you would rather build the dashboard by hand, or you want to understand exactly what each panel asks Prometheus, here is every query. These are also handy for ad hoc exploration in the Prometheus graph view.

| Panel | What it shows | PromQL |
| --- | --- | --- |
| Token throughput (input vs output) | Tokens per second, split by direction | `sum by (gen_ai_token_type) (rate(agentgateway_gen_ai_client_token_usage_sum[5m]))` |
| Token throughput by model | Which models are burning tokens | `sum by (gen_ai_request_model) (rate(agentgateway_gen_ai_client_token_usage_sum[5m]))` |
| Estimated spend (last 1h) | A live dollar figure | `(sum(increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type="input"}[1h])) / 1000000) * 0.15 + (sum(increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type="output"}[1h])) / 1000000) * 0.60` |
| LLM requests per second by status | Traffic and error rate on the LLM route | `sum by (status) (rate(agentgateway_requests_total[5m]))` |
| MCP tool calls vs blocked calls | Tool usage, and blocked calls as errors | `sum(rate(tool_calls_total[5m]))` and `sum(rate(tool_call_errors_total[5m]))` |

A note on metric names. The LLM and HTTP metrics (`agentgateway_gen_ai_client_token_usage` and `agentgateway_requests_total`) are stable. The MCP tool-call counters can vary by version, so before relying on the last panel, confirm the exact names on your build:

```sh
curl -s localhost:15020/metrics | grep -E 'tool_call|list_call'
```

If your build names them differently, update the panel query to match.

## How to Turn Tokens into Dollars

There is no magic in the cost panel. It multiplies token counts by your provider's price:

```
cost = (input_tokens / 1,000,000 × input_price) + (output_tokens / 1,000,000 × output_price)
```

The dashboard keeps the two prices in hidden dashboard variables, `price_in` and `price_out`, defaulting to example values for a small model (0.15 and 0.60 USD per million tokens). Prices change often and vary by model, so treat those defaults as placeholders. To set your real rates, open the dashboard, go to its settings, then **Variables**, and edit `price_in` and `price_out`. If you loaded the dashboard from the ConfigMap, you can also edit the values in the JSON and re-apply.

The `increase(...[1h])` function gives the tokens consumed in the last hour, so the stat reads as spend over that window. Change the range in the query, or the dashboard time picker, to cost a different period.

## Bonus: Watch a Blocked Tool Call on the Dashboard

The last panel ties this guide back to the access-control demo in part one. If you applied the `AgentgatewayPolicy` that allows only the `get_me` tool, every attempt to call a different tool is rejected by the gateway. Those rejections show up as tool-call errors.

With the dashboard open, run a handful of blocked calls:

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

Each one comes back as `unauthorized tool call`, and the red "blocked / errored tool calls" series on the MCP panel rises. Now your governance policy is not just enforced, it is observable. You can alert on it the same way you alert on spend.

## How to Alert on Spend

You do not want to watch a dashboard all day. A `PrometheusRule` lets the operator alert when estimated daily spend crosses a threshold. The `release: kube-prometheus-stack` label is what makes the operator pick the rule up.

```sh
kubectl apply -f- <<EOF
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: agentgateway-cost-alerts
  namespace: telemetry
  labels:
    release: kube-prometheus-stack
spec:
  groups:
    - name: llm_cost
      rules:
        - alert: HighDailyLLMSpend
          expr: |
            (
              (sum(increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type="input"}[24h])) / 1000000) * 0.15 +
              (sum(increase(agentgateway_gen_ai_client_token_usage_sum{gen_ai_token_type="output"}[24h])) / 1000000) * 0.60
            ) > 50
          for: 5m
          labels:
            severity: warning
          annotations:
            summary: "Estimated LLM spend over the last 24h exceeded 50 USD"
            description: "Check the agentgateway cost dashboard and review which model and team is driving the spend."
EOF
```

Adjust the prices and the `> 50` threshold to your budget. The alert shows up in Prometheus under **Alerts**, and routes through AlertManager if you have wired up a receiver.

## Common Issues and How to Solve Them

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| Proxy target is missing or `DOWN` in Prometheus | The `PodMonitor` selector does not match the proxy pod, or the operator is ignoring the monitor | Run `kubectl get pods -n agentgateway-system --show-labels` and fix the `selector`. Confirm you set the `podMonitorSelectorNilUsesHelmValues=false` flag |
| Target is `UP` but no `agentgateway_gen_ai_*` series | No LLM traffic yet, or you are scraping the wrong port | Run the traffic loop, and confirm metrics exist with `curl -s localhost:15020/metrics | grep gen_ai` |
| Grafana panels say "datasource not found" | The dashboard datasource variable did not auto-select | Open the dashboard and pick Prometheus from the datasource dropdown at the top |
| Dashboard never appears in Grafana | The ConfigMap is unlabeled or in the wrong namespace | The ConfigMap must be in the `telemetry` namespace and labeled `grafana_dashboard=1` |
| The MCP tool-call panel stays empty | The tool-call metric is named differently on your build | Run `curl -s localhost:15020/metrics | grep -E 'tool_call|list_call'` and update the query |
| Estimated spend shows 0 | `increase()` needs at least two samples in the window | Send some traffic and wait a couple of scrape intervals |

## Conclusion

You took the token metric that agentgateway was already emitting and turned it into something a finance review can use.

Here's what you accomplished in this guide:

1. Installed Prometheus and Grafana on the same cluster as the gateway.
2. Pointed Prometheus at the proxy with a `PodMonitor`, and verified the target.
3. Generated real agent and LLM traffic and confirmed the token metric in Prometheus.
4. Imported a cost dashboard that shows token throughput, per-model usage, and a live spend estimate.
5. Made blocked tool calls visible on the same dashboard, tying cost and governance together.
6. Added an alert that fires when estimated daily spend crosses a budget.

The point of part one was that a single control plane lets you answer who spent what, who can call which tool, and where the trace is. This guide turned the first of those from a PromQL query into a screen anyone on the team can read at a glance.

---

*Back to the main guide: [agentgateway-blog.md](./agentgateway-blog.md). The agentgateway project lives at [agentgateway.dev](https://agentgateway.dev/) and on [GitHub](https://github.com/agentgateway/agentgateway).*
