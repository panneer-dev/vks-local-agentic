# Agent savings: one Deployment per agent vs Agent Substrate

Runs the **same agents two ways** on your cluster, measures both with Prometheus, shows them
side by side in Grafana, and turns the measurements into dollars:

| Mode | What runs | What you pay for |
|---|---|---|
| **Pods** (baseline) | one always-on Deployment + Service per agent ([`manifests/pods-agent.yaml`](manifests/pods-agent.yaml)) | every agent's pod requests, 24/7, busy or idle |
| **Substrate** | one kagent `Agent` per agent on Harness `kagent-default` ([`manifests/substrate-agent.yaml`](manifests/substrate-agent.yaml)); Substrate runs it as an Actor on a pre-warmed gVisor worker and checkpoints it when idle, freeing the worker | the WorkerPool (sized for agents active *at the same time*) + Substrate's control plane + snapshot storage |

Both modes get the same system prompt, no tools, and reach the model the same way
(ModelConfig / client → Agent Gateway → LLM), so the model cost is identical and left out.

```bash
./agentpocctl example agent-savings monitoring   # Prometheus + kube-state-metrics + Grafana with the dashboard
./agentpocctl example agent-savings up           # 10 agents per mode (AGENT_SAVINGS_AGENTS)
./agentpocctl example agent-savings run          # ~20 min: idle, load on pods, load on Substrate, cool-down, report
./agentpocctl example agent-savings dashboard    # Grafana on http://localhost:3001
./agentpocctl example agent-savings model --fleet 100,1000,10000 --duty 0.02   # projection only, no cluster
./agentpocctl example agent-savings down --all
```

(`./examples/agent-savings/deploy.sh ACTION` works the same without agentpocctl.)

## Do I need Kubecost?

No. Cost here is *resources reserved × price*, computed by Prometheus recording rules from
kube-state-metrics and cAdvisor, which is all the comparison needs. If you want per-namespace
cost allocation as well, `deploy.sh opencost` installs [OpenCost](https://opencost.io) (the
CNCF project that grew out of Kubecost) on the same Prometheus with the same prices. It splits cost
by namespace and workload, not by agent, so the dashboard stays the place to compare modes.

## What is measured, what is priced, what is modeled

This matters if you show the numbers to anyone, so the report tags every number.

| Kind | What | Where it comes from |
|---|---|---|
| **MEASURED** | running pods, CPU/memory **requests**, CPU/memory **usage** per mode and per phase; Substrate actors by state; WorkerPool size; request latency (first-after-idle vs warm) | kube-state-metrics, cAdvisor (kubelet), `savings-exporter`, the load generator's log |
| **PRICE** | $/vCPU-hour, $/GiB-hour, $/GB-month | preset `gke-autopilot` = GKE Autopilot on-demand list price ($0.0445 / vCPU-h, $0.0049225 / GiB-h, checked 2026-12-09); storage $0.023/GB-month (S3 Standard list, check your region). Or your own: `AGENT_SAVINGS_PRICE_CPU/MEM/STORAGE` |
| **ASSUMED** | for projections only: share of agents active at once (duty), peak factor, one active actor per worker, warm spare workers, snapshot size per agent, Substrate control plane fixed as the fleet grows | `cost_model.py` flags; change them and rerun `deploy.sh report` |

Why requests and not usage: nodes are sized by what pods reserve, and request-billed
platforms (GKE Autopilot, EKS Fargate) charge exactly that. Usage is shown next to it, and the
dashboard's *Idle cost* panel prices the gap (reserved but unused).

**On-prem / VKS:** there is no list price. Divide a node's fully loaded monthly cost (hardware
amortisation, vSphere licences, power, support) by its allocatable vCPU and GiB, divide by 730,
and pass those as `AGENT_SAVINGS_PRICE_CPU` / `_MEM` with `PRICE_PRESET=custom`.

## How a run works

`deploy.sh run` records each phase's start and end in `results/<time>/phases.csv`:

1. **idle** (`IDLE_MINUTES`, 5): both modes deployed, no traffic. Pods mode holds N pods;
   Substrate holds its WorkerPool and control plane and no actors (actors start on demand).
   Unit costs for the projection come from this phase.
2. **load-pods** then **load-substrate** (`LOAD_MINUTES`, 5 each): every `INTERVAL` (30 s)
   seconds, `ACTIVE` (2) agents picked at random get one A2A `SendMessage`. Same seed, so
   both modes get the same pattern by agent index. Most agents stay idle, like a real fleet.
3. **cooldown** (`COOLDOWN_MINUTES`, 5): no traffic; watch Substrate suspend actors in the
   dashboard while the pods mode keeps every pod.

Then `cost_model.py` reads phase averages from Prometheus and writes `report.md` / `report.json`:
measured table per phase and mode, latency (p50/p95, after-idle vs warm), unit costs, a
projection to `FLEET` sizes × `DUTY` cycles, and the break-even fleet size.

## What to expect (and what not to claim)

- **Small fleets: Substrate can cost more.** Its control plane (on a Mac: controller, atelet,
  Postgres, rustfs object store) and warm pool are fixed. With 10 agents the pods mode is
  usually cheaper. That is a real result, not a bug.
- **The saving is in idle agents.** Pods mode cost grows with *agents defined*; Substrate grows
  with *agents active at once*. The projection shows where the lines cross for your duty cycle.
  With the default ASSUMED inputs, break-even is a few dozen agents at 1-5 % active, and at 20 %
  active Substrate never wins, because a worker costs more than a small agent pod.
- **First request after idle is slower on Substrate** (actor restore from snapshot); the
  latency table separates it from warm requests. Pods mode pays for having no such delay.
- **The baseline is a stand-in.** kagent 1.x runs every Agent on Substrate, so there is no
  kagent switch back to pod-per-agent; [`runtime/mini_agent.py`](runtime/mini_agent.py) is a
  small A2A agent server. Its pod requests (`POD_CPU`, `POD_MEMORY`) are the main cost input:
  set them to what your real agent pods request. `BALLAST_MB` makes its measured memory match a
  heavier framework too.
- **Not priced:** the LLM (same in both), network, cluster fee, per-node overhead, bin-packing.
- **Density figures from vendors** (for example NVIDIA's "10x higher density than standard
  containers" for Agent Substrate) are not used anywhere in the math.

## Metrics and dashboard

`savings-exporter` ([`runtime/savings_exporter.py`](runtime/savings_exporter.py)) tells
Prometheus which pod belongs to which mode, because cAdvisor and kube-state-metrics don't know:

| Metric | Meaning |
|---|---|
| `agent_savings_pod_role{target_namespace,target_pod,role,mode}` | `agent-pod` (pods), `substrate-worker` / `substrate-control` (substrate), `kagent-control` (`substrate-shared`, shown, not counted) |
| `agent_savings_agents{mode}` | agents this benchmark defines per mode |
| `agent_savings_substrate_actors{state}` | ate.dev Actors by `.status.phase`/`.status.state` |
| `agent_savings_workerpool_replicas{namespace,workerpool}` | WorkerPool `spec.replicas` |
| `agent_savings_price_usd{resource}` | the prices the cost rules use |

[`monitoring/recording-rules.yaml`](monitoring/recording-rules.yaml) builds
`agent_savings:{pods_running,cpu_requests_cores,memory_requests_bytes,cpu_used_cores,memory_used_bytes}:by_{role,mode}`
and the cost series `agent_savings:cost_usd_per_{hour,month,agent_month}:by_mode` and
`agent_savings:idle_cost_usd_per_month:by_mode`. They have a promtool unit test:

```bash
promtool test rules monitoring/tests/rules_test.yaml
```

[`monitoring/dashboard.json`](monitoring/dashboard.json) (built by `build_dashboard.py`):
headline stats (monthly cost per mode, saving %, pods per mode), monthly run-rate and cost per
agent over time, idle cost, running pods, CPU and memory requested vs used, actors by state,
Substrate pods by role and WorkerPool size, baseline request rate. Substrate is blue, Pods
orange, in every panel.

**Bring your own Prometheus/Grafana:** `AGENT_SAVINGS_PROMETHEUS=<in-cluster URL>`,
`AGENT_SAVINGS_PROMETHEUS_LOCAL_URL=<URL reachable from your Mac>`, load the recording rules
there, make sure it scrapes kube-state-metrics, cAdvisor and pods annotated
`prometheus.io/scrape`, and import the dashboard (`AGENT_SAVINGS_GRAFANA=none`).

## Settings

`AGENT_SAVINGS_<KEY>` in the environment or the shared `config.env`; `deploy.sh config` prints
them all. The ones you'll touch:

| Key | Default | |
|---|---|---|
| `AGENTS` | 10 | agents per mode (the Mac node has room for ~10-20 baseline pods) |
| `POD_CPU` / `POD_MEMORY` | `100m` / `256Mi` | requests per baseline agent pod: **set to your real agents'** |
| `BALLAST_MB` | 0 | extra resident memory per baseline pod |
| `HARNESS` | `kagent-default` | Harness (and so WorkerPool) for the Substrate agents |
| `ACTIVE`, `INTERVAL` | 2, 30 | agents called per round, seconds between rounds |
| `IDLE_MINUTES`, `LOAD_MINUTES`, `COOLDOWN_MINUTES` | 5, 5, 5 | phase lengths |
| `PRICE_PRESET`, `PRICE_CPU`, `PRICE_MEM`, `PRICE_STORAGE` | `gke-autopilot` | prices |
| `FLEET`, `DUTY` | `10,100,1000,10000`, `0.01,0.05,0.2` | projection grid |
| `WORKER_POD_SELECTOR` | auto | label selector for worker pods if `status` shows none |
| `MONITORING_NS`, `PROMETHEUS`, `GRAFANA` | `monitoring`, `install`, `install` | monitoring stack |

## Not yet verified on a live cluster

Tested here: rendering, dry-runs, `promtool` rule tests, the cost model's self-test, and the
agent / load generator / exporter against fakes. Not yet run against kagent 1.0.1 + Substrate:

- **How worker pods are found.** The exporter takes pods owned by a `WorkerPool`, else pods named
  `<workerpool>-*` in its namespace. If `deploy.sh status` lists no `substrate-worker`, set
  `WORKER_POD_SELECTOR`.
- **Actor state field.** Actors are grouped by `.status.phase` or `.status.state`, else `unknown`.
- **When Substrate suspends an idle actor.** That timing is Substrate's own; lengthen
  `COOLDOWN_MINUTES` if the dashboard doesn't show actors suspending.
- **Ingress to `kagent-controller:8083`.** The load generator calls it from the `agent-savings`
  namespace, as `examples/hello` does from the Mac.
