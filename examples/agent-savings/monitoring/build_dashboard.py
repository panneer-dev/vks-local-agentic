#!/usr/bin/env python3
"""Writes dashboard.json (Grafana) for the agent-savings benchmark. Run after editing:
    python3 build_dashboard.py > dashboard.json
Every panel reads the agent_savings:* recording rules (recording-rules.yaml).
Colors: Substrate = blue, Pods = orange, fixed per mode (never by rank), so the two modes
look the same in every panel. Titles say what is plotted; cost panels say "requests x price".
"""
import json

DS = {"type": "prometheus", "uid": "${datasource}"}
COLORS = {"pods": "#e76624", "substrate": "#338ced", "substrate-shared": "#9c9c9c"}
LABELS = {"pods": "Pods (Deployment per agent)", "substrate": "Agent Substrate",
          "substrate-shared": "kagent control plane (not counted)"}
_id = [0]


def nid():
    _id[0] += 1
    return _id[0]


def mode_overrides(field="mode"):
    out = []
    for m, c in COLORS.items():
        out.append({"matcher": {"id": "byName", "options": LABELS[m]},
                    "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]})
    return out


def target(expr, legend, ref="A", instant=False):
    t = {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": ref}
    if instant:
        t.update(instant=True, range=False)
    return t


def mode_expr(rule, modes="pods|substrate"):
    # legend uses a label_replace'd pretty name so overrides and legends match
    e = 'agent_savings:%s:by_mode{mode=~"%s"}' % (rule, modes)
    for m, l in LABELS.items():
        e = 'label_replace(%s, "label", "%s", "mode", "%s")' % (e, l, m)
    return e


def ts(title, desc, targets, unit, x, y, w=12, h=8, stack=False):
    return {"id": nid(), "type": "timeseries", "title": title, "description": desc,
            "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": targets,
            "fieldConfig": {"defaults": {"unit": unit, "min": 0, "custom": {
                "lineWidth": 2, "fillOpacity": 10 if stack else 0, "showPoints": "never",
                "stacking": {"mode": "normal" if stack else "none"}}},
                "overrides": mode_overrides()},
            "options": {"legend": {"displayMode": "list", "placement": "bottom"},
                        "tooltip": {"mode": "multi", "sort": "desc"}}}


def stat(title, desc, targets, unit, x, y, w=4, h=4, decimals=None, color=None):
    d = {"unit": unit, "color": {"mode": "fixed", "fixedColor": color or "text"}}
    if decimals is not None:
        d["decimals"] = decimals
    return {"id": nid(), "type": "stat", "title": title, "description": desc, "datasource": DS,
            "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": targets,
            "fieldConfig": {"defaults": d, "overrides": []},
            "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": ""},
                        "colorMode": "value", "graphMode": "none", "textMode": "value"}}


def row(title, y):
    return {"id": nid(), "type": "row", "title": title, "collapsed": False,
            "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []}


P = []
y = 0
P.append({"id": nid(), "type": "text", "title": "", "gridPos": {"x": 0, "y": y, "w": 24, "h": 3},
          "options": {"mode": "markdown", "content":
          "**Same agents, two ways to run them.** *Pods*: one always-on Deployment per agent. "
          "*Agent Substrate*: kagent Agents as Actors on a shared WorkerPool; idle actors are "
          "checkpointed and give their worker back. **Measured** here: pods, requests and usage "
          "(kube-state-metrics, cAdvisor). **Priced** with your $/vCPU-hour and $/GiB-hour "
          "(savings-exporter settings): cost = requests x price. The OpenCost row prices the same pods "
          "with OpenCost (max of request and usage, same prices). kagent's own control plane is "
          "shown but not counted. Projections to other fleet sizes are in `cost_model.py`, not here."}})
y += 3
P.append(row("Now", y)); y += 1
P += [
    stat("Agents (each mode)", "Agents defined by this benchmark in each mode.",
         [target('max(agent_savings:agents:by_mode{mode="pods"})', "", instant=True)], "none", 0, y),
    stat("Monthly cost, Pods", "Requests of every agent pod x price x 730 h.",
         [target('sum(agent_savings:cost_usd_per_month:by_mode{mode="pods"})', "", instant=True)],
         "currencyUSD", 4, y, decimals=2, color=COLORS["pods"]),
    stat("Monthly cost, Substrate", "Requests of WorkerPool workers + Substrate control plane x price x 730 h.",
         [target('sum(agent_savings:cost_usd_per_month:by_mode{mode="substrate"})', "", instant=True)],
         "currencyUSD", 8, y, decimals=2, color=COLORS["substrate"]),
    stat("Substrate vs Pods", "1 - substrate/pods monthly cost. Negative = Substrate costs more at this fleet size "
         "(its fixed control plane is not yet amortised).",
         [target('1 - sum(agent_savings:cost_usd_per_month:by_mode{mode="substrate"}) / '
                 'sum(agent_savings:cost_usd_per_month:by_mode{mode="pods"})', "", instant=True)],
         "percentunit", 12, y, decimals=0),
    stat("Running pods, Pods", "Pods the Pods mode keeps running.",
         [target('sum(agent_savings:pods_running:by_mode{mode="pods"})', "", instant=True)], "none", 16, y,
         color=COLORS["pods"]),
    stat("Running pods, Substrate", "Worker + control-plane pods the Substrate mode keeps running.",
         [target('sum(agent_savings:pods_running:by_mode{mode="substrate"})', "", instant=True)], "none", 20, y,
         color=COLORS["substrate"]),
]
y += 4
P.append(row("Time to first response and nodes needed", y)); y += 1
P += [
    {"id": nid(), "type": "bargauge", "title": "Time to first response: idle agent woken vs warm (last run)",
     "description": "From 'deploy.sh run': after the cool-down every agent gets one request (wake), then one more "
                    "right away (warm). Both include the model's answer; the difference is what waking costs. "
                    "On Substrate a wake restores a suspended actor; a Deployment's pod was always up.",
     "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 12, "h": 8},
     "targets": [target('max by (mode, stat) (agent_savings_first_response_ms{stat=~"wake_p50|wake_p95|warm_p50|overhead_p50"})',
                        "{{mode}} {{stat}}", instant=True)],
     "fieldConfig": {"defaults": {"unit": "ms", "min": 0, "color": {"mode": "fixed", "fixedColor": "#9c9c9c"}},
                     "overrides": [{"matcher": {"id": "byRegexp", "options": "^pods .*"},
                                    "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": COLORS["pods"]}}]},
                                   {"matcher": {"id": "byRegexp", "options": "^substrate .*"},
                                    "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": COLORS["substrate"]}}]}]},
     "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True,
                 "reduceOptions": {"calcs": ["lastNotNull"], "fields": ""}, "valueMode": "text"}},
    stat("Nodes needed, Pods", "This mode's requests packed onto the node shape set by NODE_* (ASSUMED shape; "
         "default 4 vCPU / 16 GiB, 85% packable, 100 pod slots).",
         [target('max(agent_savings:nodes_needed:by_mode{mode="pods"})', "", instant=True)], "none", 12, y, w=6,
         color=COLORS["pods"]),
    stat("Nodes needed, Substrate", "Workers + control plane packed onto the same node shape.",
         [target('max(agent_savings:nodes_needed:by_mode{mode="substrate"})', "", instant=True)], "none", 18, y, w=6,
         color=COLORS["substrate"]),
    ts("Nodes needed by mode", "ceil(max(CPU, memory, pod slots)) for each mode on its own.",
       [target(mode_expr("nodes_needed"), "{{label}}")], "none", 12, y + 4, w=12, h=4),
]
y += 8
P.append(row("Cost over time", y)); y += 1
P += [
    ts("Monthly run-rate by mode (requests x price)", "What each mode would cost per month at this moment's reservation.",
       [target(mode_expr("cost_usd_per_month"), "{{label}}")], "currencyUSD", 0, y),
    ts("Monthly cost per agent by mode", "Monthly run-rate divided by the number of agents in that mode.",
       [target(mode_expr("cost_usd_per_agent_month"), "{{label}}")], "currencyUSD", 12, y),
]
y += 8
P += [
    ts("Idle cost: reserved but unused, per month", "(requests - measured usage) x price. "
       "With one pod per agent this is most of the bill while agents wait for work.",
       [target(mode_expr("idle_cost_usd_per_month"), "{{label}}")], "currencyUSD", 0, y),
    ts("Running pods by mode", "kube-state-metrics, phase Running.",
       [target(mode_expr("pods_running", "pods|substrate|substrate-shared"), "{{label}}")], "none", 12, y),
]
y += 8
P.append(row("OpenCost: $ from CPU and memory", y)); y += 1
P += [
    stat("OpenCost monthly, Pods", "OpenCost: each container's max(request, usage) CPU and memory x node $/vCPU-h and $/GiB-h, x 730 h.",
         [target('sum(agent_savings:opencost_usd_per_month:by_mode{mode="pods"})', "", instant=True)],
         "currencyUSD", 0, y, w=6, decimals=2, color=COLORS["pods"]),
    stat("OpenCost monthly, Substrate", "Same, for Substrate workers + control plane.",
         [target('sum(agent_savings:opencost_usd_per_month:by_mode{mode="substrate"})', "", instant=True)],
         "currencyUSD", 6, y, w=6, decimals=2, color=COLORS["substrate"]),
    stat("OpenCost per agent-month, Pods", "OpenCost monthly / agents.",
         [target('sum(agent_savings:opencost_usd_per_agent_month:by_mode{mode="pods"})', "", instant=True)],
         "currencyUSD", 12, y, w=6, decimals=2, color=COLORS["pods"]),
    stat("OpenCost per agent-month, Substrate", "OpenCost monthly / agents.",
         [target('sum(agent_savings:opencost_usd_per_agent_month:by_mode{mode="substrate"})', "", instant=True)],
         "currencyUSD", 18, y, w=6, decimals=2, color=COLORS["substrate"]),
]
y += 4
P += [
    ts("OpenCost CPU cost per month by mode", "container_cpu_allocation x node_cpu_hourly_cost x 730.",
       [target(mode_expr("opencost_cpu_usd_per_hour").replace('agent_savings:opencost_cpu_usd_per_hour:by_mode{mode=~"pods|substrate"}',
               '(agent_savings:opencost_cpu_usd_per_hour:by_mode{mode=~"pods|substrate"} * 730)'), "{{label}}")],
       "currencyUSD", 0, y, w=8),
    ts("OpenCost memory cost per month by mode", "container_memory_allocation_bytes (GiB) x node_ram_hourly_cost x 730.",
       [target(mode_expr("opencost_memory_usd_per_hour").replace('agent_savings:opencost_memory_usd_per_hour:by_mode{mode=~"pods|substrate"}',
               '(agent_savings:opencost_memory_usd_per_hour:by_mode{mode=~"pods|substrate"} * 730)'), "{{label}}")],
       "currencyUSD", 8, y, w=8),
    ts("OpenCost monthly cost per agent by mode", "OpenCost monthly / agents in that mode.",
       [target(mode_expr("opencost_usd_per_agent_month"), "{{label}}")], "currencyUSD", 16, y, w=8),
]
y += 8
P.append(row("Resources (measured)", y)); y += 1
P += [
    ts("CPU requested by mode", "Sum of container CPU requests of running pods.",
       [target(mode_expr("cpu_requests_cores"), "{{label}}")], "cores", 0, y),
    ts("CPU used by mode", "rate(container_cpu_usage_seconds_total[2m]) from cAdvisor.",
       [target(mode_expr("cpu_used_cores"), "{{label}}")], "cores", 12, y),
]
y += 8
P += [
    ts("Memory requested by mode", "Sum of container memory requests of running pods.",
       [target(mode_expr("memory_requests_bytes"), "{{label}}")], "bytes", 0, y),
    ts("Memory used by mode (working set)", "container_memory_working_set_bytes from cAdvisor.",
       [target(mode_expr("memory_used_bytes"), "{{label}}")], "bytes", 12, y),
]
y += 8
P.append(row("Agent Substrate internals", y)); y += 1
P += [
    ts("Actors by state", "ate.dev Actors grouped by status.phase/state as Substrate reports it. "
       "Watch actors move to a suspended/idle state after a burst while workers stay flat.",
       [target("sum by (state) (agent_savings_substrate_actors)", "{{state}}")], "none", 0, y),
    ts("Substrate pods by role", "Workers (run actors) vs control plane (ate-system).",
       [target('sum by (role) (agent_savings:pods_running:by_role{mode="substrate"})', "{{role}}"),
        target("sum by (workerpool) (agent_savings_workerpool_replicas)", "WorkerPool {{workerpool}} spec.replicas", "B")],
       "none", 12, y),
]
y += 8
P.append(row("Model traffic (Agent Gateway)", y)); y += 1
P += [
    ts("Baseline agent requests/s", "From the baseline agents' own /metrics. Substrate agents' traffic is in "
       "Agent Gateway's metrics and the benchmark's latency report.",
       [target('sum(rate(mini_agent_requests_total[2m]))', "Pods mode requests/s"),
        target('sum(rate(mini_agent_errors_total[2m]))', "Pods mode errors/s", "B")], "reqps", 0, y, w=24),
]

dash = {
    "title": "Agent savings: Deployments vs Agent Substrate",
    "uid": "agent-savings",
    "tags": ["agent-savings", "kagent", "substrate", "cost"],
    "schemaVersion": 39, "version": 1, "editable": True,
    "time": {"from": "now-1h", "to": "now"}, "refresh": "30s",
    "templating": {"list": [{"name": "datasource", "type": "datasource", "query": "prometheus",
                             "label": "Prometheus", "current": {}, "hide": 0}]},
    "panels": P,
}
print(json.dumps(dash, indent=2))
