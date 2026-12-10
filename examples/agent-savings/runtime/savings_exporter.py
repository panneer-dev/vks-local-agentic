#!/usr/bin/env python3
"""Prometheus exporter that tells Prometheus which pods belong to which deployment mode.

cAdvisor and kube-state-metrics already measure every pod's CPU, memory and requests.
What they don't know is which pods are "agents as Deployments" and which are "Agent
Substrate" (worker pods and the ate-system control plane). This exporter publishes that
mapping as an info metric, plus counts the cluster can't otherwise give Prometheus:

  agent_savings_pod_role{target_namespace,target_pod,role,mode} 1
      role: agent-pod          one baseline Deployment pod per agent   (mode="pods")
            substrate-worker   WorkerPool worker pod                   (mode="substrate")
            substrate-control  pod in the Substrate namespace          (mode="substrate")
            kagent-control     kagent controller/UI/db (needed only by the Substrate mode
                               here, reported separately: mode="substrate-shared")
  agent_savings_agents{mode}                 agents defined by this benchmark per mode
  agent_savings_substrate_actors{state}      ate.dev Actors by .status.phase/.status.state
  agent_savings_workerpool_replicas{namespace,workerpool}   WorkerPool .spec.replicas
  agent_savings_price_usd{resource}          prices used by the cost recording rules
  agent_savings_node_shape{resource}         node shape the "nodes needed" rules pack onto
  agent_savings_first_response_ms{mode,stat} time to first response from the last benchmark
                                             run's wake/warm sweep (ConfigMap agent-savings-latency)
  agent_savings_exporter_up                  1 when the last scan worked

Only standard library; talks to the API server with the pod's service-account token.
Labels are target_namespace/target_pod (not namespace/pod) so Prometheus's own target
labels never clash; the recording rules map them back.
"""
import json
import os
import ssl
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SA = "/var/run/secrets/kubernetes.io/serviceaccount"
API = "https://%s:%s" % (os.environ.get("KUBERNETES_SERVICE_HOST", "kubernetes.default.svc"),
                         os.environ.get("KUBERNETES_SERVICE_PORT", "443"))
BENCH_LABEL = os.environ.get("BENCH_LABEL", "agentpoc.dev/demo=agent-savings")
MODE_LABEL = os.environ.get("MODE_LABEL", "agentpoc.dev/savings-mode")
SUBSTRATE_NS = os.environ.get("SUBSTRATE_NS", "ate-system")
KAGENT_NS = os.environ.get("KAGENT_NS", "kagent")
WORKER_SELECTOR = os.environ.get("WORKER_POD_SELECTOR", "")  # optional label selector override
INTERVAL = int(os.environ.get("SCAN_INTERVAL", "15"))
OWN_NS = os.environ.get("POD_NAMESPACE", "agent-savings")
NODE = {"cpu_cores": os.environ.get("NODE_CPU", "4"),
        "memory_bytes": str(float(os.environ.get("NODE_MEMORY_GIB", "16")) * 1073741824),
        "pods": os.environ.get("NODE_PODS", "110"),
        "system_pods": os.environ.get("NODE_SYSTEM_PODS", "10"),
        "packable_fraction": os.environ.get("NODE_PACKABLE", "0.85")}
PRICES = {"cpu_core_hour": os.environ.get("PRICE_CPU_CORE_HOUR", "0.0445"),
          "memory_gib_hour": os.environ.get("PRICE_MEMORY_GIB_HOUR", "0.0049225"),
          "storage_gb_month": os.environ.get("PRICE_STORAGE_GB_MONTH", "0.023")}

_ctx = ssl.create_default_context(cafile=SA + "/ca.crt") if os.path.exists(SA + "/ca.crt") else None
_metrics = "agent_savings_exporter_up 0\n"
_versions = {}


def get(path, params=None):
    with open(SA + "/token") as f:
        token = f.read().strip()
    url = API + path + ("?" + urllib.parse.urlencode(params) if params else "")
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token})
    with urllib.request.urlopen(req, context=_ctx, timeout=20) as r:
        return json.load(r)


def group_version(group):
    """Preferred served version of an API group, or None (Substrate/kagent not installed)."""
    if group not in _versions:
        try:
            _versions[group] = get("/apis/" + group)["preferredVersion"]["groupVersion"]
        except Exception:  # noqa: BLE001
            return None
    return _versions[group]


def list_items(group, plural, params=None):
    gv = group_version(group)
    if not gv:
        return []
    try:
        return get("/apis/%s/%s" % (gv, plural), params).get("items", [])
    except Exception:  # noqa: BLE001
        _versions.pop(group, None)
        return []


def esc(v):
    return str(v).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")


def scan():
    lines = []
    roles = {}

    # 1. Baseline agent pods (label set by deploy.sh on every pod of the pods mode).
    sel = "%s,%s=pods" % (BENCH_LABEL, MODE_LABEL)
    for p in get("/api/v1/pods", {"labelSelector": sel})["items"]:
        roles[(p["metadata"]["namespace"], p["metadata"]["name"])] = ("agent-pod", "pods")

    # 2. Substrate worker pods: an explicit selector, else pods owned by a WorkerPool,
    #    else pods named after a WorkerPool in its namespace.
    pools = list_items("ate.dev", "workerpools")
    for wp in pools:
        lines.append('agent_savings_workerpool_replicas{namespace="%s",workerpool="%s"} %s' % (
            esc(wp["metadata"]["namespace"]), esc(wp["metadata"]["name"]),
            (wp.get("spec") or {}).get("replicas", "NaN")))
    if WORKER_SELECTOR:
        workers = get("/api/v1/pods", {"labelSelector": WORKER_SELECTOR})["items"]
    else:
        pool_keys = {(wp["metadata"]["namespace"], wp["metadata"]["name"]) for wp in pools}
        candidates = []
        for ns in sorted({k[0] for k in pool_keys} | {SUBSTRATE_NS}):
            try:
                candidates += get("/api/v1/namespaces/%s/pods" % ns)["items"]
            except Exception:  # noqa: BLE001
                pass
        workers = []
        for p in candidates:
            md = p["metadata"]
            owners = [o.get("kind", "") for o in md.get("ownerReferences", [])]
            if "WorkerPool" in owners or any(
                    md["namespace"] == ns and md["name"].startswith(name + "-") for ns, name in pool_keys):
                workers.append(p)
    for p in workers:
        roles[(p["metadata"]["namespace"], p["metadata"]["name"])] = ("substrate-worker", "substrate")

    # 3. Substrate control plane and kagent itself.
    for ns, role, mode in ((SUBSTRATE_NS, "substrate-control", "substrate"),
                           (KAGENT_NS, "kagent-control", "substrate-shared")):
        try:
            items = get("/api/v1/namespaces/%s/pods" % ns)["items"]
        except Exception:  # noqa: BLE001
            items = []
        for p in items:
            key = (p["metadata"]["namespace"], p["metadata"]["name"])
            if key not in roles and p.get("status", {}).get("phase") in ("Running", "Pending"):
                roles[key] = (role, mode)

    for (ns, pod), (role, mode) in sorted(roles.items()):
        lines.append('agent_savings_pod_role{target_namespace="%s",target_pod="%s",role="%s",mode="%s"} 1'
                     % (esc(ns), esc(pod), role, mode))

    # 4. How many agents each mode defines.
    deps = get("/apis/apps/v1/deployments", {"labelSelector": "%s,%s=pods" % (BENCH_LABEL, MODE_LABEL)})
    lines.append('agent_savings_agents{mode="pods"} %d' % len(deps["items"]))
    agents = list_items("api.kagent.dev", "agents", {"labelSelector": "%s,%s=substrate" % (BENCH_LABEL, MODE_LABEL)})
    lines.append('agent_savings_agents{mode="substrate"} %d' % len(agents))

    # 5. Actors by state. Field names vary between Substrate releases, so take what is there.
    states = {}
    for a in list_items("ate.dev", "actors"):
        st = a.get("status") or {}
        s = st.get("phase") or st.get("state") or "unknown"
        states[s] = states.get(s, 0) + 1
    for s, n in sorted(states.items()):
        lines.append('agent_savings_substrate_actors{state="%s"} %d' % (esc(s), n))

    for r, v in NODE.items():
        lines.append('agent_savings_node_shape{resource="%s"} %s' % (r, float(v)))
    try:
        cm = get("/api/v1/namespaces/%s/configmaps/agent-savings-latency" % OWN_NS)
        fr = json.loads((cm.get("data") or {}).get("first_response.json") or "{}")
    except Exception:  # noqa: BLE001 - no run yet
        fr = {}
    for mode, d in sorted(fr.items()):
        for stat in ("wake_p50", "wake_p95", "wake_max", "warm_p50", "warm_p95", "overhead_p50"):
            if d.get(stat) is not None:
                lines.append('agent_savings_first_response_ms{mode="%s",stat="%s"} %s' % (esc(mode), stat, float(d[stat])))
    for r, v in PRICES.items():
        lines.append('agent_savings_price_usd{resource="%s"} %s' % (r, float(v)))
    return lines


def loop():
    global _metrics
    while True:
        try:
            body = scan()
            _metrics = ("# TYPE agent_savings_pod_role gauge\n# TYPE agent_savings_agents gauge\n"
                        + "\n".join(body) + "\nagent_savings_exporter_up 1\n")
        except Exception as e:  # noqa: BLE001
            print(json.dumps({"scan_error": str(e)}), flush=True)
            _metrics = _metrics.replace("agent_savings_exporter_up 1", "agent_savings_exporter_up 0")
        time.sleep(INTERVAL)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        data = (_metrics if self.path.startswith("/metrics") else "ok\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    threading.Thread(target=loop, daemon=True).start()
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "9101"))), Handler).serve_forever()
