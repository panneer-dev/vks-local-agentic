# Use cases and how to run each one on its own

Every row runs on its own with the command shown, from the repo root. They assume the
platform is installed (`./agentpocctl install`, row P1) unless the row says otherwise. Every
command takes `--help`. The **Needs** column lists anything beyond the base install. The
**On its own?** column says when a use case depends on something else.

## Platform (installer)

| # | Use case | Command | Needs | On its own? |
|---|---|---|---|---|
| P1 | Install kagent + Agent Substrate + Agent Gateway on the current cluster | `./agentpocctl install` | Kubernetes 1.37+ | yes |
| P2 | Create a new Apple `container` cluster and install | `./agentpocctl install --create-cluster` | macOS, `container` ≥ 1.7.1 | yes |
| P3 | Agent Gateway without kagent/Substrate | `./agentpocctl install --skip-kagent` | | yes |
| P4 | Check whether a cluster can run Substrate | `./agentpocctl preflight` | none (read-only) | yes |
| P5 | Prove agents reach models only through the gateway | `./agentpocctl verify` | | yes |
| P6 | Local LLM through the gateway (Ollama on the Mac / in cluster / external) | `./agentpocctl install --llm host\|cluster\|external` | | yes |
| P7 | Add Claude/OpenAI next to the main model | `./agentpocctl install --add-provider anthropic` | API key, or `--anthropic-auth wif\|file` | yes |
| P8 | Claude without a stored key (Workload Identity Federation) | `./install.sh wif-info`, then `install --add-provider anthropic --anthropic-auth wif` | Claude Console setup | yes |
| P9 | End-to-end tracing (agent → Substrate → gateway → LLM) | `./agentpocctl install --tracing [--tracing-backend jaeger\|tempo\|otlp]` | | yes |
| P10 | Egress lockdown (models only via gateway) | `./agentpocctl install --egress-lockdown on` (default) | | yes |
| P11 | PKI: cert-manager / trust-manager / intermediate CAs | `./agentpocctl install --pki cert-manager` (or `step-ca`) | | yes |
| P12 | Issue a leaf cert from the intermediate CA | `kubectl apply -f examples/leaf-cert-from-intermediate.yaml` | P11 | needs P11 |
| P13 | Pod certificates / ClusterTrustBundle smoke test | `kubectl apply -f examples/pod-certificate-demo.yaml` | | yes |
| P14 | Local storage (EBS-style block, NFS file) | `./agentpocctl install --storage block,file`; check: `./agentpocctl verify-storage` | Mac cluster | yes |
| P15 | arm64 image check / push to the local registry | `./agentpocctl check-images [IMG]`, `./agentpocctl push-image IMG` | | yes |
| P16 | Add-ons (gateway HPA, your own manifests/scripts) | `./agentpocctl install --addon addons/examples/10-agentgateway-hpa.yaml` | | yes |
| P17 | Status of every component | `./agentpocctl status` | | yes |

## Agent Substrate (agents in gVisor sandboxes)

| # | Use case | Command | Needs | On its own? |
|---|---|---|---|---|
| S1 | Smallest agent on Substrate, one question end to end | `./agentpocctl example hello up`, then `... hello ask "..."` | | yes |
| S2 | Same agent on Claude | `./agentpocctl example hello up --claude`, then `... ask --claude "..."` | P7 | needs P7 |
| S3 | Sandboxed Kubernetes assistant in the kagent UI | `kubectl apply -f examples/sandbox-agent.yaml` | | yes |
| S4 | Agent on your own Harness / WorkerPool | `... hello up --harness NAME` (also `pod-security up --harness`, showcase `--harness`, agent-savings `--harness`) | your Harness | yes |
| S5 | Trace of one agent call | `./agentpocctl example hello trace` (after `ask`) | P9 | needs a call first |
| S6 | Live pod-security scanning (privileged, host namespaces, hostPath, ...) | `./agentpocctl example pod-security up` | | yes |
| S7 | Harmless offender to catch | `./agentpocctl example pod-security offender` | S6 | needs S6 |
| S8 | Scan on demand | `./agentpocctl example pod-security scan ["task"]` | S6 | needs S6 |
| S9 | Scheduled scans | `./agentpocctl example pod-security up --scan-mode live,scheduled --scan-schedule '*/30 * * * *'` | | yes |
| S10 | Admission policy from findings | `./agentpocctl example pod-security up --admission warn\|audit\|deny` | | yes |
| S11 | Read reports / compare with raw pod fields | `... pod-security report`, `... pod-security truth` | S6 | needs S6 |

## Agent Substrate savings (cost, scale, cold start)

| # | Use case | Command | Needs | On its own? |
|---|---|---|---|---|
| C1 | Monitoring stack (Prometheus, OpenCost, Grafana + dashboards) | `./agentpocctl example agent-savings monitoring [--no-opencost] [--no-grafana]` | Helm | yes |
| C2 | OpenCost only, at your prices | `... agent-savings opencost --price-cpu 0.031 --price-mem 0.004` | C1's Prometheus | needs C1 |
| C3 | Same agents as Deployments and on Substrate (10/50/100/N) | `... agent-savings up --preset fleet50` or `--agents N` | | yes |
| C4 | Full benchmark with report | `... agent-savings run [--phases idle,load,cooldown,wake]` | C1, C3 | needs C1 + C3 |
| C5 | Load on one mode | `... agent-savings load pods\|substrate\|both 5 --active 8` | C3 | needs C3 |
| C6 | Cold start: waking an idle agent vs an always-on pod | `... agent-savings wake both --wait 15` | C3 | needs C3 |
| C7 | Nodes each approach needs | `... agent-savings nodes --node-cpu 8 --node-memory-gib 32` | C1 for measured values | yes (modelled without C1) |
| C8 | Report on the cluster now, without a run | `... agent-savings report --now --now-minutes 30` | C1, C3 | needs C1 + C3 |
| C9 | Cost projection, no cluster | `... agent-savings model --fleet 50,1000 --duty 0.02,0.1` | none | yes |
| C10 | Your running agent pods: cost today vs on Substrate | `... agent-savings assess -n NAMESPACE` (or `-l SELECTOR -A`) | C1 for busy-pod history | yes (assumed busy share without C1) |
| C11 | Grafana | `... agent-savings dashboard --port 3001` | C1 | needs C1 |

## Agent Gateway

Each demo uses its own gateway route and agent, then cleans up (`--keep` keeps them).
Add `--mode curl` to call the gateway directly without agents (faster, no Substrate), and
`--pause` to present.

| # | Use case | Command | Needs | On its own? |
|---|---|---|---|---|
| G1 | gen_ai access log and token metrics | `./agentpocctl example agentgateway-showcase run --only observe` | | yes |
| G2 | Model aliases (`fast` / `smart`) | `... run --only alias` | | yes |
| G3 | Prompt guards: block PII, mask card numbers | `... run --only guardrails` | | yes |
| G4 | Request rate limit (429) | `... run --only ratelimit --rate-requests 3` | | yes |
| G5 | LLM token budget per minute | `... run --only tokens --token-budget 400` | | yes |
| G6 | Priority-group failover | `... run --only failover` | | yes |
| G7 | JWT auth + CEL authorization per agent | `... run --only jwt` | openssl | yes |
| G8 | MCP gateway: federate tool servers, hide risky tools | `... run --only mcp` | | yes |
| G9 | A2A: publish a Substrate agent on a gateway route | `... run --only a2a` | | yes, but not with `--mode curl` (needs an agent) |
| G10 | Several providers behind one gateway, header routing | `... run --only multi-provider` | P7 | needs P7 |
| G11 | Traces across kagent, Substrate and the gateway | `... run --only observe,tracing` | P9 | needs a recent call: pair it with another demo (or `hello ask`) |
| G12 | Models only through the gateway (direct paths blocked) | `./agentpocctl verify` | | yes (same as P5) |

## What can't run on its own

- **Substrate without Agent Gateway.** The gateway is always installed, because agents may
  reach models only through it. This is a project rule, so there is no switch to turn it off.
- **Tracing (G11, S5)** shows existing traces and makes no call itself. Run it with or after
  something that calls a model.
- **A2A (G9)** needs an agent, so `--mode curl` skips it.
- **Rows marked "needs X"** depend on the row named. For example, the savings benchmark needs
  `monitoring` and `up` first.
