#!/usr/bin/env python3
"""What do the agent pods running today cost, and what would the same fleet cost on Agent Substrate?

Reads the pods you select from the cluster (kubectl), optionally their history from
Prometheus, and prints the calculation step by step with every input tagged:
  MEASURED  read from this cluster (pod requests, Substrate worker/control-plane requests,
            CPU usage history and how many pods were busy at once)
  PRICE     $/vCPU-hour, $/GiB-hour, $/GB-month (preset or your own)
  ASSUMED   what nobody measured (busy threshold, spare workers, snapshot size, node shape,
            and without Prometheus: how many agents are busy at once)

  ./assess.py -n team-a,team-b                          # every Running pod in these namespaces
  ./assess.py -l app.kubernetes.io/component=agent -A   # by label, all namespaces
  ./assess.py -n agents --prometheus http://localhost:19090 --window 7d
  ./deploy.sh assess ...                                # same, with port-forward to the benchmark's Prometheus

Busy = a pod using more than --busy-cpu cores (5-minute rate). On Substrate only busy agents
hold a worker; idle ones are snapshots. So the worker pool is sized by the *peak number of
pods busy at the same time*, which Prometheus measures; without Prometheus it is ASSUMED
from --duty. Standard library only.
"""
import argparse
import json
import math
import os
import subprocess
import sys
import urllib.parse
import urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from cost_model import GIB, HOURS, PRESETS, fmt  # noqa: E402


def cpu_cores(q):
    if not q:
        return 0.0
    q = str(q)
    if q.endswith("m"):
        return float(q[:-1]) / 1000
    if q.endswith("n"):
        return float(q[:-1]) / 1e9
    if q.endswith("u"):
        return float(q[:-1]) / 1e6
    return float(q)


MEM = {"Ki": 1024, "Mi": 1024 ** 2, "Gi": 1024 ** 3, "Ti": 1024 ** 4, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12}


def mem_bytes(q):
    if not q:
        return 0.0
    q = str(q)
    for suf in ("Ki", "Mi", "Gi", "Ti", "k", "M", "G", "T"):
        if q.endswith(suf):
            return float(q[:-len(suf)]) * MEM[suf]
    return float(q)


def kubectl(args, context):
    cmd = ["kubectl"] + (["--context", context] if context else []) + args
    return json.loads(subprocess.check_output(cmd))


def pod_requests(p):
    cpu = mem = 0.0
    for c in p["spec"].get("containers", []):
        r = (c.get("resources") or {}).get("requests") or {}
        cpu += cpu_cores(r.get("cpu"))
        mem += mem_bytes(r.get("memory"))
    return cpu, mem


def workload(p):
    """Deployment/StatefulSet/... name a pod belongs to (one agent = one workload)."""
    md = p["metadata"]
    for o in md.get("ownerReferences") or []:
        name = o.get("name", "")
        if o.get("kind") == "ReplicaSet" and "pod-template-hash" in (md.get("labels") or {}):
            name = name[: -(len(md["labels"]["pod-template-hash"]) + 1)] or name
            return md["namespace"], "Deployment/" + name
        return md["namespace"], "%s/%s" % (o.get("kind"), name)
    return md["namespace"], "Pod/" + md["name"]


def select_pods(args):
    a = ["get", "pods", "-o", "json", "--field-selector=status.phase=Running"]
    if args.selector:
        a += ["-l", args.selector]
    items = []
    if args.all_namespaces or not args.namespace:
        items = kubectl(a + ["-A"], args.context)["items"]
        if args.namespace:
            keep = set(args.namespace.split(","))
            items = [p for p in items if p["metadata"]["namespace"] in keep]
    else:
        for ns in args.namespace.split(","):
            items += kubectl(a + ["-n", ns], args.context)["items"]
    return items


def substrate_measured(context):
    """Worker and control-plane requests if this cluster already runs Agent Substrate."""
    out = {}
    try:
        pools = kubectl(["get", "workerpools.ate.dev", "-A", "-o", "json"], context)["items"]
    except Exception:  # noqa: BLE001
        pools = []
    workers = []
    for wp in pools:
        ns, name = wp["metadata"]["namespace"], wp["metadata"]["name"]
        for p in kubectl(["get", "pods", "-n", ns, "-o", "json"], context)["items"]:
            owners = [o.get("kind") for o in p["metadata"].get("ownerReferences") or []]
            if "WorkerPool" in owners or p["metadata"]["name"].startswith(name + "-"):
                if p.get("status", {}).get("phase") == "Running":
                    workers.append(pod_requests(p))
    if workers:
        out["worker_cpu"] = sum(w[0] for w in workers) / len(workers)
        out["worker_mem"] = sum(w[1] for w in workers) / len(workers)
        out["workers"] = len(workers)
    try:
        ctl = [pod_requests(p) for p in kubectl(["get", "pods", "-n", "ate-system", "-o", "json"], context)["items"]
               if p.get("status", {}).get("phase") == "Running"]
    except Exception:  # noqa: BLE001
        ctl = []
    if ctl:
        out["control_cpu"] = sum(c[0] for c in ctl)
        out["control_mem"] = sum(c[1] for c in ctl)
        out["control_pods"] = len(ctl)
    return out


def prom(base, expr):
    url = base.rstrip("/") + "/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    with urllib.request.urlopen(url, timeout=60) as r:
        res = json.load(r)["data"]["result"]
    return float(res[0]["value"][1]) if res else None


def history(base, pods, args):
    """Busy pods now / average / peak over the window, and average usage, from Prometheus."""
    nss = sorted({p["metadata"]["namespace"] for p in pods})
    sel = 'namespace=~"%s",container!="",container!="POD"' % "|".join(nss)
    if args.selector:  # PromQL can't see pod labels by default: limit to today's pod names
        sel += ',pod=~"%s"' % "|".join(sorted(p["metadata"]["name"] for p in pods))
    per_pod = "sum by (namespace, pod) (rate(container_cpu_usage_seconds_total{%s}[5m]))" % sel
    busy = "(count(%s > %s) or vector(0))" % (per_pod, args.busy_cpu)
    w = args.window
    return {
        "busy_now": prom(base, busy),
        "busy_avg": prom(base, "avg_over_time(%s[%s:5m])" % (busy, w)),
        "busy_peak": prom(base, "max_over_time(%s[%s:5m])" % (busy, w)),
        "pods_avg": prom(base, "avg_over_time((count(%s) or vector(0))[%s:5m])" % (per_pod, w)),
        "cpu_used_avg": prom(base, "avg_over_time(sum(%s)[%s:5m])" % (per_pod, w)),
        "mem_used_avg": prom(base, "avg_over_time(sum(container_memory_working_set_bytes{%s})[%s:5m])" % (sel, w)),
    }


def nodes(cpu, mem, pods, a):
    f = a.packable
    return max(1, math.ceil(max(cpu / (a.node_cpu * f), mem / (a.node_mem_gib * GIB * f),
                                pods / float(a.node_pods - a.node_system_pods))))


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-n", "--namespace", help="comma-separated namespaces")
    ap.add_argument("-l", "--selector", help="label selector for the agent pods")
    ap.add_argument("-A", "--all-namespaces", action="store_true")
    ap.add_argument("--context", help="kubectl context")
    ap.add_argument("--pods-json", help="read pods from this 'kubectl get pods -o json' file instead of kubectl")
    ap.add_argument("--prometheus", help="Prometheus URL for usage history and busy pods")
    ap.add_argument("--window", default="7d", help="history window (Prometheus duration), default 7d")
    ap.add_argument("--busy-cpu", type=float, default=0.05, help="cores above which a pod counts as busy (ASSUMED)")
    ap.add_argument("--duty", type=float, default=0.05, help="share busy at peak, if no Prometheus (ASSUMED)")
    ap.add_argument("--preset", default="gke-autopilot", choices=sorted(PRESETS))
    ap.add_argument("--price-cpu", type=float)
    ap.add_argument("--price-mem", type=float)
    ap.add_argument("--price-storage", type=float)
    ap.add_argument("--worker-cpu", type=float, default=0.5, help="Substrate worker CPU request if not measured")
    ap.add_argument("--worker-mem-gib", type=float, default=1.0)
    ap.add_argument("--control-cpu", type=float, default=1.0, help="Substrate control plane CPU if not measured")
    ap.add_argument("--control-mem-gib", type=float, default=2.0)
    ap.add_argument("--actors-per-worker", type=float, default=1.0)
    ap.add_argument("--spare-workers", type=int, default=2)
    ap.add_argument("--snapshot-mb", type=float, default=50.0)
    ap.add_argument("--node-cpu", type=float, default=4.0)
    ap.add_argument("--node-mem-gib", type=float, default=16.0)
    ap.add_argument("--node-pods", type=int, default=110)
    ap.add_argument("--node-system-pods", type=int, default=10)
    ap.add_argument("--packable", type=float, default=0.85)
    ap.add_argument("--no-substrate-lookup", action="store_true", help="don't read Substrate sizes from this cluster")
    ap.add_argument("--json", help="also write the numbers as JSON here")
    a = ap.parse_args(argv)
    if not (a.namespace or a.selector or a.pods_json):
        ap.error("select the agent pods with -n NAMESPACES and/or -l SELECTOR (don't count non-agent pods)")

    price = dict(PRESETS[a.preset])
    for k, v in (("cpu", a.price_cpu), ("mem", a.price_mem), ("storage", a.price_storage)):
        if v is not None:
            price[k] = v
            price["source"] = "your --price-* values"
    pc, pm, ps = price["cpu"], price["mem"], price["storage"]

    if a.pods_json:
        with open(a.pods_json) as f:
            pods = [p for p in json.load(f)["items"] if p.get("status", {}).get("phase") == "Running"]
    else:
        pods = select_pods(a)
    if not pods:
        sys.exit("no Running pods matched")
    reqs = [pod_requests(p) for p in pods]
    n_pods = len(pods)
    agents = len({workload(p) for p in pods})
    cpu = sum(r[0] for r in reqs)
    mem = sum(r[1] for r in reqs)
    no_req = sum(1 for r in reqs if r[0] == 0 and r[1] == 0)

    sub = {} if a.no_substrate_lookup or a.pods_json else substrate_measured(a.context)
    w_cpu = sub.get("worker_cpu", a.worker_cpu)
    w_mem = sub.get("worker_mem", a.worker_mem_gib * GIB)
    c_cpu = sub.get("control_cpu", a.control_cpu)
    c_mem = sub.get("control_mem", a.control_mem_gib * GIB)
    tag_w = "MEASURED (avg of %d WorkerPool pods)" % sub["workers"] if "worker_cpu" in sub else "ASSUMED"
    tag_c = "MEASURED (%d ate-system pods)" % sub["control_pods"] if "control_cpu" in sub else "ASSUMED"

    h = {}
    if a.prometheus:
        try:
            h = history(a.prometheus, pods, a)
        except Exception as e:  # noqa: BLE001 - still useful without history
            print("Prometheus not usable (%s): busy agents are ASSUMED from --duty" % e, file=sys.stderr)
    if h.get("busy_peak") is not None:
        peak, tag_peak = h["busy_peak"], "MEASURED (max over %s, busy = > %s cores)" % (a.window, a.busy_cpu)
    else:
        peak, tag_peak = n_pods * a.duty, "ASSUMED (%d pods x duty %.0f%%)" % (n_pods, a.duty * 100)

    L = []
    p = L.append
    p("# Agent pods today vs on Agent Substrate")
    p("")
    p("Selected: %d Running pods = %d agents (workloads) in %s" % (
        n_pods, agents, ", ".join(sorted({x["metadata"]["namespace"] for x in pods}))))
    if no_req:
        p("Warning: %d pods have no CPU/memory requests; they cost $0 below although they use the node." % no_req)
    p("Prices (PRICE): $%s / vCPU-hour, $%s / GiB-hour, $%s / GB-month  [%s]" % (pc, pm, ps, price["source"]))
    p("")
    p("## 1. Today: one pod per agent replica")
    p("")
    p("  CPU requested    = sum of container requests          = %s cores          MEASURED" % fmt(cpu))
    p("  Memory requested = sum of container requests          = %s          MEASURED" % fmt(mem, "GiB"))
    hour_now = cpu * pc + mem / GIB * pm
    p("  $/hour           = %s x $%s + %.3f GiB x $%s = %s" % (fmt(cpu), pc, mem / GIB, pm, fmt(hour_now, "$")))
    month_now = hour_now * HOURS
    p("  $/month          = $/hour x 730                         = %s" % fmt(month_now, "$"))
    p("  $/agent-month    = $/month / %d agents                   = %s" % (agents, fmt(month_now / agents, "$")))
    if h:
        p("")
        p("  From Prometheus over %s (MEASURED):" % a.window)
        p("    average CPU used   %s cores of %s requested (%s)" % (
            fmt(h["cpu_used_avg"]), fmt(cpu), fmt((h["cpu_used_avg"] or 0) / cpu, "%") if cpu else "n/a"))
        p("    average memory     %s of %s requested" % (fmt(h["mem_used_avg"], "GiB"), fmt(mem, "GiB")))
        p("    pods busy now      %s,  on average %s,  at peak %s   (busy = > %s cores)" % (
            fmt(h["busy_now"]), fmt(h["busy_avg"]), fmt(h["busy_peak"]), a.busy_cpu))
        used_hr = (h["cpu_used_avg"] or 0) * pc + (h["mem_used_avg"] or 0) / GIB * pm
        p("    paid for but idle  (requests - usage) x price x 730     = %s / month" % fmt((hour_now - used_hr) * HOURS, "$"))
    p("")
    p("## 2. Same fleet on Agent Substrate")
    p("")
    p("  Peak busy agents     = %s   %s" % (fmt(round(peak, 2)), tag_peak))
    workers = max(1, math.ceil(peak / a.actors_per_worker) + a.spare_workers)
    p("  Workers              = ceil(peak / %s actors per worker) + %d spare = %d   ASSUMED packing/spares"
      % (fmt(a.actors_per_worker), a.spare_workers, workers))
    p("  Worker size          = %s cores, %s   %s" % (fmt(w_cpu), fmt(w_mem, "GiB"), tag_w))
    p("  Control plane        = %s cores, %s   %s" % (fmt(c_cpu), fmt(c_mem, "GiB"), tag_c))
    w_hr = w_cpu * pc + w_mem / GIB * pm
    c_hr = c_cpu * pc + c_mem / GIB * pm
    snap = agents * a.snapshot_mb / 1024 * ps
    p("  $/hour               = %d x %s (worker) + %s (control) = %s" % (
        workers, fmt(w_hr, "$"), fmt(c_hr, "$"), fmt(workers * w_hr + c_hr, "$")))
    p("  Snapshots $/month    = %d agents x %s MB x $%s/GB = %s   ASSUMED size" % (agents, fmt(a.snapshot_mb), ps, fmt(snap, "$")))
    month_sub = (workers * w_hr + c_hr) * HOURS + snap
    p("  $/month              = $/hour x 730 + snapshots          = %s" % fmt(month_sub, "$"))
    p("  $/agent-month        = $/month / %d agents               = %s" % (agents, fmt(month_sub / agents, "$")))
    p("")
    p("## 3. Difference")
    p("")
    diff = month_now - month_sub
    p("  Today %s - Substrate %s = %s / month  (%s)" % (
        fmt(month_now, "$"), fmt(month_sub, "$"), fmt(diff, "$"),
        ("%s saved" % fmt(diff / month_now, "%")) if diff > 0 else "Substrate costs more at this size/duty"))
    n_now = nodes(cpu, mem, n_pods, a)
    n_sub = nodes(workers * w_cpu + c_cpu, workers * w_mem + c_mem, workers + sub.get("control_pods", 6), a)
    p("  Nodes needed (%s vCPU / %s GiB, %.0f%% packable, ASSUMED shape): today %d, Substrate %d" % (
        fmt(a.node_cpu), fmt(a.node_mem_gib), a.packable * 100, n_now, n_sub))
    be = None
    if w_hr > 0 and agents:
        # agents needed before the per-agent saving pays for the fixed control plane, at this busy share
        share = peak / n_pods if n_pods else a.duty
        per_agent_now = hour_now / agents
        per_agent_sub = (share / a.actors_per_worker * w_hr * (n_pods / agents)
                         + a.snapshot_mb / 1024 * ps / HOURS)
        if per_agent_now > per_agent_sub:
            be = math.ceil((c_hr + a.spare_workers * w_hr) / (per_agent_now - per_agent_sub))
    p("  Break-even at this busy share: Substrate is cheaper from about %s agents" % (
        "{:,}".format(be) if be else "never (a busy agent costs more on a worker than its pod costs today)"))
    p("")
    p("Not included: the LLM (unchanged), network, per-node overhead, and the cost of moving the agents.")
    text = "\n".join(L)
    print(text)
    if a.json:
        with open(a.json, "w") as f:
            json.dump({"pods": n_pods, "agents": agents, "cpu_requests": cpu, "memory_requests_bytes": mem,
                       "history": h, "price": price, "peak_busy": peak, "peak_busy_kind": tag_peak,
                       "workers": workers, "worker_cpu": w_cpu, "worker_mem": w_mem, "worker_kind": tag_w,
                       "control_cpu": c_cpu, "control_mem": c_mem, "control_kind": tag_c,
                       "monthly_today": month_now, "monthly_substrate": month_sub, "nodes_today": n_now,
                       "nodes_substrate": n_sub, "break_even_agents": be}, f, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
