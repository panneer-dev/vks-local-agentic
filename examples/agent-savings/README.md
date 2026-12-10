# Agent savings: one Deployment per agent vs Agent Substrate

Runs the **same agents two ways** on your cluster, measures both with Prometheus, prices CPU
and memory with **OpenCost**, shows them side by side in Grafana, and turns the measurements
into dollars:

| Mode | What runs | What you pay for |
|---|---|---|
| **Pods** (baseline) | one always-on Deployment + Service per agent ([`manifests/pods-agent.yaml`](manifests/pods-agent.yaml)) | every agent's pod requests, 24/7, busy or idle |
| **Substrate** | one kagent `Agent` per agent on Harness `kagent-default` ([`manifests/substrate-agent.yaml`](manifests/substrate-agent.yaml)); Substrate runs it as an Actor on a pre-warmed gVisor worker and checkpoints it when idle, freeing the worker | the WorkerPool (sized for agents active *at the same time*) + Substrate's control plane + snapshot storage |

Both modes get the same system prompt, no tools, and reach the model the same way
(ModelConfig / client → Agent Gateway → LLM), so the model cost is identical and left out.

```bash
./agentpocctl example agent-savings monitoring                 # Prometheus + kube-state-metrics + OpenCost + Grafana
./agentpocctl example agent-savings up --preset fleet50        # or --agents N --pod-cpu 50m --pod-memory 128Mi
./agentpocctl example agent-savings run                        # idle, load, cool-down, cold-start test, report
./agentpocctl example agent-savings dashboard --port 3001
./agentpocctl example agent-savings down --all
```

Every item also runs on its own, and every setting is a flag (`--help` lists them all):

| Item | Command |
|---|---|
| Monitoring only, or parts of it | `monitoring [--no-opencost] [--no-grafana] [--prometheus URL --prometheus-local-url URL]` |
| OpenCost only (e.g. after changing prices) | `opencost --price-cpu 0.031 --price-mem 0.004` |
| Fleet size | `up --preset small\|fleet50\|fleet100` or `up --agents 75 --pod-cpu 50m --pod-memory 128Mi` |
| Selected benchmark phases | `run --phases idle,load` (also `load-pods`, `load-substrate`, `cooldown`, `wake`, `wake-pods`, `wake-substrate`) |
| One load phase | `load pods\|substrate\|both 5 --active 8 --interval 15` |
| Cold-start test only | `wake both --wait 15` (idle 15 min first so Substrate suspends the actors) |
| Nodes needed | `nodes --node-cpu 8 --node-memory-gib 32 --fleet 50,500` |
| Report without a run | `report --now --now-minutes 30`; a past run: `report results/<time>` |
| Cost projection only | `model --fleet 50,1000 --duty 0.02,0.1 --price-preset custom --price-cpu 0.03 --price-mem 0.004` |
| Your own agent pods | `assess -n team-a-agents` or `assess -l app=agent -A` (`--` passes more flags to assess.py) |
| Grafana | `dashboard --port 3005` |
| Effective settings | `config [flags]` |

(`./examples/agent-savings/deploy.sh ACTION [flags]` works the same without agentpocctl.)

## Your own agent pods: cost today vs on Substrate

Two ways to price the agent pods you already run, without deploying the benchmark agents:

**Script** ([`assess.py`](assess.py), or `deploy.sh assess`): select the agent pods by namespace
and/or label; it prints each step of the calculation with the numbers filled in:

```bash
./deploy.sh assess -n team-a-agents,team-b-agents          # or: AGENT_SAVINGS_ASSESS_NAMESPACES=...
./deploy.sh assess -l app.kubernetes.io/component=agent -A
./assess.py -n agents --prometheus http://localhost:19090 --window 7d --price-cpu 0.03 --price-mem 0.004
```

```
1. Today        $/month = (sum CPU requests x $/vCPU-h + sum memory requests GiB x $/GiB-h) x 730     MEASURED x PRICE
2. Substrate    workers = ceil(peak busy pods / actors per worker) + spare workers
                $/month = (workers x worker $/h + control plane $/h) x 730 + agents x snapshot GB x $/GB-month
3. Difference, nodes each needs, and the fleet size where Substrate starts to save at your busy share
```

What is measured: pod requests (kubectl); with Prometheus (`deploy.sh assess` finds the one
`monitoring` installed), average CPU/memory used, and pods **busy** now, on average and at peak
over `--window` (busy = more than `--busy-cpu` cores, default 0.05). The peak busy count sizes
the worker pool; without Prometheus it is ASSUMED from `--duty`. If the cluster runs Substrate,
worker and control-plane sizes are read from it (MEASURED), else ASSUMED (`--worker-cpu` etc.).
Count only agent pods: tool servers, databases and UIs in the same namespace would be priced as
agents, so use a label selector when namespaces are mixed.

**Dashboard** *Agent pods today vs on Agent Substrate (assessment)* (`monitoring/assess-dashboard.json`,
installed by `monitoring`): pick the agent namespaces; prices, busy threshold, worker and
control-plane sizes and spare workers are variables at the top. It needs only kube-state-metrics
and cAdvisor, so it works on any cluster's Prometheus. The same PromQL, for your own panels:

| What | PromQL |
|---|---|
| Running agent pods | `count(max by (namespace, pod) (kube_pod_status_phase{namespace=~"$ns", phase="Running"}) == 1)` |
| CPU requested | `sum(kube_pod_container_resource_requests{namespace=~"$ns", resource="cpu"} * on (namespace, pod) group_left () (max by (namespace, pod) (kube_pod_status_phase{namespace=~"$ns", phase="Running"}) == 1))` (memory: `resource="memory"`) |
| Busy pods now | `count(sum by (namespace, pod) (rate(container_cpu_usage_seconds_total{namespace=~"$ns", container!="", container!="POD"}[5m])) > 0.05) or vector(0)` |
| Peak busy in 7 days | `max_over_time((<busy pods now>)[7d:5m])` |
| Today $/month | `(<CPU requested> * $price_cpu + <memory requested> / 1073741824 * $price_mem) * 730` |
| Substrate $/month | `((ceil(<peak busy>) + $spare) * ($worker_cpu * $price_cpu + $worker_mem_gib * $price_mem) + $control_cpu * $price_cpu + $control_mem_gib * $price_mem) * 730` |

Pod labels aren't in kube-state-metrics by default, so the dashboard selects by namespace; the
script can also select by label.

## Time to first response and nodes needed

- **Time to first response.** After the cool-down, `run` wakes every agent of each mode once
  and then calls it again right away (`WAKE_PROBE=on`), `ACTIVE` at a time. The report's *Time to
  first response* table and the dashboard's bar chart show wake p50/p95/max, warm p50/p95 and
  the **wake overhead** (wake p50 minus warm p50): what restoring a suspended actor adds compared
  with a pod that was always up. Both include the model's answer.
- **Nodes needed.** Each mode's requests packed onto an ASSUMED node shape (`NODE_CPU=4`,
  `NODE_MEMORY_GIB=16`, `NODE_PACKABLE=0.85`, `NODE_PODS=110` with 10 for system pods):
  `ceil(max(CPU / usable CPU, memory / usable memory, pods / pod slots))`. Shown as dashboard stats
  and a time series (`agent_savings:nodes_needed:by_mode`), for this run in the report, and per
  fleet size in the projection table. On the local cluster both modes share the same node(s);
  this is what each would need on its own.

## Dollars: OpenCost and the price rules

`monitoring` installs [OpenCost](https://opencost.io) (the CNCF project that grew out of
Kubecost; Kubecost itself isn't needed) with **custom pricing** set to the benchmark's
$/vCPU-hour and $/GiB-hour, and Prometheus scrapes it. So every dollar figure has two
independent sources that should agree:

| Source | How it prices a pod | Where you see it |
|---|---|---|
| **OpenCost** | max(request, usage) of CPU and memory x node $/vCPU-h and $/GiB-h | dashboard row *OpenCost: $ from CPU and memory* (CPU $, memory $, $/agent-month per mode); report section *OpenCost* per phase, from its allocation API; OpenCost's own UI by namespace |
| **Price rules** (`agent_savings:cost_*`) | CPU and memory requests x the same prices | dashboard *Now* and *Cost over time* rows; report *What the cluster did* table |

OpenCost on its own splits cost by namespace and workload; the benchmark maps its numbers to
the two modes per pod (`agent_savings:opencost_*` rules and the report). `AGENT_SAVINGS_OPENCOST=none`
skips it; `deploy.sh opencost` reinstalls it (for example after changing prices).

## What is measured, what is priced, what is modeled

This matters if you show the numbers to anyone, so the report tags every number.

| Kind | What | Where it comes from |
|---|---|---|
| **MEASURED** | running pods, CPU/memory **requests**, CPU/memory **usage** per mode and per phase; OpenCost's CPU/memory allocation per pod; Substrate actors by state; WorkerPool size; request latency (first-after-idle vs warm) | kube-state-metrics, cAdvisor (kubelet), OpenCost, `savings-exporter`, the load generator's log |
| **PRICE** | $/vCPU-hour, $/GiB-hour, $/GB-month | preset `gke-autopilot` = GKE Autopilot on-demand list price ($0.0445 / vCPU-h, $0.0049225 / GiB-h, checked 2026-12-09); storage $0.023/GB-month (S3 Standard list, check your region). Or your own: `AGENT_SAVINGS_PRICE_CPU/MEM/STORAGE` |
| **ASSUMED** | for projections only: share of agents active at once (duty), peak factor, one active actor per worker, warm spare workers, snapshot size per agent, Substrate control plane fixed as the fleet grows | `cost_model.py` flags; change them and rerun `deploy.sh report` |

Why requests and not usage: nodes are sized by what pods reserve, and request-billed
platforms (GKE Autopilot, EKS Fargate) charge exactly that. Usage is shown next to it, and the
dashboard's *Idle cost* panel prices the gap (reserved but unused).

**On-prem / VKS:** there is no list price. Divide a node's fully loaded monthly cost (hardware
amortisation, vSphere licences, power, support) by its allocatable vCPU and GiB, divide by 730,
and pass those as `AGENT_SAVINGS_PRICE_CPU` / `_MEM` with `PRICE_PRESET=custom`.

## Scale: 50 or 100 agents per mode

The load generator drives any number of agents (`AGENTS`, up to 999). Presets set the agent
count, smaller baseline requests so more pods fit, and a load pattern that touches most agents
during the run:

| Preset | Agents per mode | Baseline requests (total) | Load | Cluster it needs |
|---|---|---|---|---|
| `small` (default values) | 10 | 100m / 256Mi each (1 CPU, 2.5 GiB) | 2 agents every 30 s | default single 12g node |
| `fleet50` | 50 | 50m / 128Mi each (2.5 CPU, 6.25 GiB) | 5 agents every 20 s, 8 min | + an 8g worker (or a 16g+ node); WorkerPool ~6 |
| `fleet100` | 100 | 50m / 128Mi each (5 CPU, 12.5 GiB) | 8 agents every 20 s, 10 min | 2 workers (kubelet's 110 pods/node limit); WorkerPool ~10 |

```bash
# a cluster with room for 50 baseline pods next to kagent + Substrate (~8 GiB of their own)
./agentpocctl install --create-cluster --workers 1 --worker-memory 8g --scale workerpool=6
./agentpocctl example agent-savings up --preset fleet50
./agentpocctl example agent-savings run --preset fleet50
```

Put `AGENT_SAVINGS_PRESET=fleet50` in `config.env` to keep it; any flag or key you set yourself
wins over the preset. `up` first compares what the baseline pods need with the cluster's unrequested
CPU, memory and pod slots and warns if some would stay Pending (Pending pods aren't counted as
running, which would flatter the pods mode). The point of 50+: the pods mode shows 50+ running
pods all run long, while Substrate keeps its few workers and the Actors count climbs as agents
are called.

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
4. **wake-substrate**, **wake-pods**: time to first response (see below).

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
| `agent_savings_node_shape{resource}` | node shape for the nodes-needed rules |
| `agent_savings_first_response_ms{mode,stat}` | last run's wake/warm sweep (from ConfigMap `agent-savings-latency`) |

[`monitoring/recording-rules.yaml`](monitoring/recording-rules.yaml) builds
`agent_savings:{pods_running,cpu_requests_cores,memory_requests_bytes,cpu_used_cores,memory_used_bytes}:by_{role,mode}`
and the cost series `agent_savings:cost_usd_per_{hour,month,agent_month}:by_mode` and
`agent_savings:idle_cost_usd_per_month:by_mode`. They have a promtool unit test:

```bash
promtool test rules monitoring/tests/rules_test.yaml
```

[`monitoring/dashboard.json`](monitoring/dashboard.json) (built by `build_dashboard.py`):
headline stats (monthly cost per mode, saving %, pods per mode), time to first response (wake
vs warm), nodes needed per mode, OpenCost CPU and memory $ per mode, monthly run-rate and cost per
agent over time, idle cost, running pods, CPU and memory requested vs used, actors by state,
Substrate pods by role and WorkerPool size, baseline request rate. Substrate is blue, Pods
orange, in every panel.

**Bring your own Prometheus/Grafana:** `monitoring --prometheus <in-cluster URL>
--prometheus-local-url <URL reachable from your Mac> --no-grafana`, load the recording rules
there, make sure it scrapes kube-state-metrics, cAdvisor and pods annotated
`prometheus.io/scrape`, and import the dashboards.

## Settings

Every setting is a flag, and also a key `AGENT_SAVINGS_<KEY>` in the environment or the shared
`config.env` (to keep it). Precedence: defaults < `--preset` < config/environment < flags.
`deploy.sh --help` lists every flag with examples; `deploy.sh config [flags]` prints the
effective values. The ones you'll touch (flag = key in lower case with dashes, e.g.
`--pod-cpu`, `--load-minutes`, `--price-cpu`; exceptions: `--bench-namespace` for `NS`,
`--phases` for `RUN_PHASES`, `--wait` for `WAKE_WAIT`, `--port` for `GRAFANA_PORT`,
`--no-wake`, `--no-opencost`, `--no-grafana`):

| Key | Default | |
|---|---|---|
| `PRESET` | none | `small`, `fleet50`, `fleet100` ([`presets/`](presets/)) |
| `AGENTS` | 10 | agents per mode |
| `POD_CPU` / `POD_MEMORY` | `100m` / `256Mi` | requests per baseline agent pod: **set to your real agents'** |
| `BALLAST_MB` | 0 | extra resident memory per baseline pod |
| `HARNESS` | `kagent-default` | Harness (and so WorkerPool) for the Substrate agents |
| `ACTIVE`, `INTERVAL` | 2, 30 | agents called per round, seconds between rounds |
| `IDLE_MINUTES`, `LOAD_MINUTES`, `COOLDOWN_MINUTES` | 5, 5, 5 | phase lengths |
| `PRICE_PRESET`, `PRICE_CPU`, `PRICE_MEM`, `PRICE_STORAGE` | `gke-autopilot` | prices |
| `FLEET`, `DUTY` | `10,50,100,1000,10000`, `0.01,0.05,0.2` | projection grid |
| `WORKER_POD_SELECTOR` | auto | label selector for worker pods if `status` shows none |
| `WAKE_PROBE` | `on` | time-to-first-response sweep at the end of `run` (`--no-wake`) |
| `RUN_PHASES` | `idle,load,cooldown,wake` | `--phases`: which phases `run` does, in order |
| `NODE_CPU`, `NODE_MEMORY_GIB`, `NODE_PODS`, `NODE_PACKABLE` | 4, 16, 110, 0.85 | node shape for "nodes needed" |
| `ASSESS_NAMESPACES`, `ASSESS_SELECTOR`, `ASSESS_WINDOW` | none, none, `7d` | `assess` defaults |
| `MONITORING_NS`, `PROMETHEUS`, `GRAFANA`, `OPENCOST` | `monitoring`, `install`, `install`, `install` | monitoring stack |

## Not yet verified on a live cluster

Tested here: rendering, dry-runs, `promtool` rule tests (including the OpenCost rules), the
cost model's self-test, and the agent / load generator / exporter / OpenCost report path
against fakes. Not yet run against kagent 1.0.1 + Substrate:

- **How worker pods are found.** The exporter takes pods owned by a `WorkerPool`, else pods named
  `<workerpool>-*` in its namespace. If `deploy.sh status` lists no `substrate-worker`, set
  `WORKER_POD_SELECTOR`.
- **Actor state field.** Actors are grouped by `.status.phase` or `.status.state`, else `unknown`.
- **When Substrate suspends an idle actor.** That timing is Substrate's own; lengthen
  `COOLDOWN_MINUTES` if the dashboard doesn't show actors suspending.
- **OpenCost on the Apple container cluster.** Its metric and API field names
  (`container_cpu_allocation`, `node_cpu_hourly_cost`, `cpuCost`, `ramCost`) are OpenCost's
  documented ones, but not yet seen on this cluster.
- **Ingress to `kagent-controller:8083`.** The load generator calls it from the `agent-savings`
  namespace, as `examples/hello` does from the Mac.
