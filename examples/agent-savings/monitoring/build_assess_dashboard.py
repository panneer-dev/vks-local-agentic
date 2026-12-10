#!/usr/bin/env python3
"""Writes assess-dashboard.json: "Agent pods today vs on Agent Substrate" for ANY cluster with
kube-state-metrics and cAdvisor (no benchmark needed). Run: python3 build_assess_dashboard.py > assess-dashboard.json

Pick the agent namespaces in the variable at the top. Inputs you can change are dashboard
variables: prices, the busy threshold, and Substrate worker / control-plane sizes and spare
workers (ASSUMED unless you copy measured values from 'assess.py' or the benchmark).
Same formulas as assess.py; the queries are listed in the README.
"""
import json

DS = {"type": "prometheus", "uid": "${datasource}"}
PODS_C, SUB_C = "#e76624", "#338ced"
RUNNING = '(max by (namespace, pod) (kube_pod_status_phase{namespace=~"$namespace", phase="Running"}) == 1)'
CPU_REQ = ('sum(kube_pod_container_resource_requests{namespace=~"$namespace", resource="cpu"} '
           '* on (namespace, pod) group_left () %s)' % RUNNING)
MEM_REQ = ('sum(kube_pod_container_resource_requests{namespace=~"$namespace", resource="memory"} '
           '* on (namespace, pod) group_left () %s)' % RUNNING)
PER_POD = ('sum by (namespace, pod) (rate(container_cpu_usage_seconds_total'
           '{namespace=~"$namespace", container!="", container!="POD"}[5m]))')
BUSY = '(count(%s > $busy_cpu) or vector(0))' % PER_POD
PEAK = 'max_over_time(%s[$__range:5m])' % BUSY
TODAY_MONTH = '((%s) * $price_cpu + (%s) / 1073741824 * $price_mem) * 730' % (CPU_REQ, MEM_REQ)
WORKER_HR = '($worker_cpu * $price_cpu + $worker_mem_gib * $price_mem)'
CONTROL_HR = '($control_cpu * $price_cpu + $control_mem_gib * $price_mem)'
SUB_MONTH = '((ceil(%s) + $spare_workers) * %s + %s) * 730' % (PEAK, WORKER_HR, CONTROL_HR)
SUB_MONTH_NOW = '((ceil(%s) + $spare_workers) * %s + %s) * 730' % (BUSY, WORKER_HR, CONTROL_HR)
QUERIES = {"cpu_requested": CPU_REQ, "memory_requested": MEM_REQ, "pods_running": "count(%s)" % RUNNING,
           "busy_now": BUSY, "busy_peak": PEAK, "today_month": TODAY_MONTH, "substrate_month": SUB_MONTH,
           "substrate_month_now": SUB_MONTH_NOW}
_id = [0]


def nid():
    _id[0] += 1
    return _id[0]


def t(expr, legend="", ref="A", instant=False):
    d = {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": ref}
    if instant:
        d.update(instant=True, range=False)
    return d


def stat(title, desc, expr, unit, x, y, w=4, color="text", decimals=None):
    d = {"unit": unit, "color": {"mode": "fixed", "fixedColor": color}}
    if decimals is not None:
        d["decimals"] = decimals
    return {"id": nid(), "type": "stat", "title": title, "description": desc, "datasource": DS,
            "gridPos": {"x": x, "y": y, "w": w, "h": 4}, "targets": [t(expr, instant=True)],
            "fieldConfig": {"defaults": d, "overrides": []},
            "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": ""}, "colorMode": "value",
                        "graphMode": "none", "textMode": "value"}}


def ts(title, desc, targets, unit, x, y, colors, w=12):
    return {"id": nid(), "type": "timeseries", "title": title, "description": desc, "datasource": DS,
            "gridPos": {"x": x, "y": y, "w": w, "h": 8}, "targets": targets,
            "fieldConfig": {"defaults": {"unit": unit, "min": 0, "custom": {"lineWidth": 2, "showPoints": "never"}},
                            "overrides": [{"matcher": {"id": "byName", "options": n},
                                           "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}
                                          for n, c in colors.items()]},
            "options": {"legend": {"displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}}}


def textbox(name, label, value, desc):
    return {"name": name, "label": label, "type": "textbox", "query": value, "description": desc,
            "current": {"text": value, "value": value}, "options": [{"text": value, "value": value, "selected": True}]}


P = [{"id": nid(), "type": "text", "title": "", "gridPos": {"x": 0, "y": 0, "w": 24, "h": 3}, "options": {
    "mode": "markdown", "content":
    "**Your agent pods today vs the same fleet on Agent Substrate.** *Today* = Running pods in the selected "
    "namespaces: their CPU and memory **requests** x price (MEASURED x PRICE). *Substrate* = workers for the "
    "**peak number of pods busy at once** in the time range (MEASURED: CPU > busy threshold) + spare workers, "
    "plus the control plane; worker/control sizes and spares are the variables above (ASSUMED unless you set "
    "measured values). Snapshot storage is left out here (cents); `assess.py` includes it. Pick only agent "
    "namespaces: tool servers and other pods would be counted as agents."}}]
y = 3
P += [
    stat("Agent pods running", "Running pods in the selected namespaces.", "count(%s)" % RUNNING, "none", 0, y),
    stat("Busy now", "Pods using more than $busy_cpu cores (5m rate).", BUSY, "none", 4, y),
    stat("Peak busy in range", "Most pods busy at the same time in the dashboard's time range: sizes the worker pool.",
         PEAK, "none", 8, y),
    stat("Today $/month", "(CPU requests x $price_cpu + memory requests GiB x $price_mem) x 730.", TODAY_MONTH,
         "currencyUSD", 12, y, color=PODS_C, decimals=2),
    stat("On Substrate $/month", "((ceil(peak busy) + spare) x worker $/h + control plane $/h) x 730.", SUB_MONTH,
         "currencyUSD", 16, y, color=SUB_C, decimals=2),
    stat("Difference", "1 - Substrate / today. Negative = Substrate would cost more.",
         "1 - (%s) / (%s)" % (SUB_MONTH, TODAY_MONTH), "percentunit", 20, y, decimals=0),
]
y += 4
P += [
    ts("Running vs busy agent pods", "Busy = CPU above $busy_cpu cores. The gap is what Substrate would not keep running.",
       [t("count(%s)" % RUNNING, "Running pods (paid today)"), t(BUSY, "Busy pods (need a worker on Substrate)", "B")],
       "none", 0, y, {"Running pods (paid today)": PODS_C, "Busy pods (need a worker on Substrate)": SUB_C}),
    ts("Monthly run-rate: today vs on Substrate", "Substrate line sizes workers for the busy pods at each moment "
       "(+ spares); the stat above uses the peak over the range, which is what you'd provision.",
       [t(TODAY_MONTH, "Today (requests x price)"), t(SUB_MONTH_NOW, "On Substrate (busy now + spares)", "B")],
       "currencyUSD", 12, y, {"Today (requests x price)": PODS_C, "On Substrate (busy now + spares)": SUB_C}),
]
y += 8
P += [
    ts("CPU: requested vs used", "Requests are paid; usage is what the agents do.",
       [t(CPU_REQ, "Requested"), t("sum(%s)" % PER_POD, "Used", "B")], "cores", 0, y,
       {"Requested": PODS_C, "Used": "#9c9c9c"}),
    ts("Memory: requested vs used", "",
       [t(MEM_REQ, "Requested"),
        t('sum(container_memory_working_set_bytes{namespace=~"$namespace", container!="", container!="POD"})', "Used", "B")],
       "bytes", 12, y, {"Requested": PODS_C, "Used": "#9c9c9c"}),
]

dash = {
    "title": "Agent pods today vs on Agent Substrate (assessment)", "uid": "agent-savings-assess",
    "tags": ["agent-savings", "assessment", "cost"], "schemaVersion": 39, "version": 1, "editable": True,
    "time": {"from": "now-7d", "to": "now"}, "refresh": "5m",
    "templating": {"list": [
        {"name": "datasource", "type": "datasource", "query": "prometheus", "label": "Prometheus", "current": {}},
        {"name": "namespace", "label": "Agent namespaces", "type": "query", "datasource": DS, "multi": True,
         "includeAll": False, "refresh": 2, "query": {"query": "label_values(kube_pod_info, namespace)", "refId": "ns"},
         "definition": "label_values(kube_pod_info, namespace)", "current": {}},
        textbox("busy_cpu", "Busy above (cores)", "0.05", "ASSUMED: a pod using more CPU than this is working"),
        textbox("price_cpu", "$ / vCPU-hour", "0.0445", "PRICE (GKE Autopilot list default)"),
        textbox("price_mem", "$ / GiB-hour", "0.0049225", "PRICE (GKE Autopilot list default)"),
        textbox("worker_cpu", "Worker CPU", "0.5", "Substrate worker CPU request (ASSUMED unless measured)"),
        textbox("worker_mem_gib", "Worker GiB", "1", "Substrate worker memory request, GiB"),
        textbox("control_cpu", "Control-plane CPU", "1", "Substrate control plane CPU requests"),
        textbox("control_mem_gib", "Control-plane GiB", "2", "Substrate control plane memory, GiB"),
        textbox("spare_workers", "Spare workers", "2", "Warm workers kept above peak (ASSUMED)"),
    ]},
    "panels": P,
}

if __name__ == "__main__":
    import sys
    if sys.argv[1:] == ["--queries"]:
        print(json.dumps(QUERIES, indent=2))
    else:
        print(json.dumps(dash, indent=2))
