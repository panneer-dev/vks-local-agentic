#!/usr/bin/env python3
"""Turn the benchmark's measurements into dollars, and project them to bigger fleets.

Three kinds of numbers, and the report labels every one of them:
  MEASURED  read from Prometheus for a benchmark run (pods, requests, usage per mode and
            phase) or from the load generator's log (latency).
  PRICE     $/vCPU-hour, $/GiB-hour, $/GB-month you pass in (preset or your own).
  ASSUMED   modelling inputs nobody measured here: how many agents are active at once at
            scale, warm workers kept spare, snapshot size, one active actor per worker.

  # after 'deploy.sh run' (deploy.sh calls this for you):
  ./cost_model.py --prometheus http://localhost:19090 --phases results/RUN/phases.csv \
      --latency results/RUN/loadgen-*.jsonl --out results/RUN/report.md

  # pure model, no cluster (every resource input is then ASSUMED):
  ./cost_model.py --fleet 10,100,1000,10000 --duty 0.01,0.05,0.2

  ./cost_model.py --self-test

Standard library only (Python 3.8+).
"""
import argparse
import glob
import json
import math
import sys
import urllib.parse
import urllib.request

# Prices. gke-autopilot: Autopilot container-optimized compute, on-demand, list price on
# cloud.google.com/kubernetes-engine/pricing (checked 2026-12-09); Autopilot bills Pod
# requests, which is exactly what this model prices. Storage: S3 Standard list price
# (assumption, check your region). Use --price-* or 'custom' for your own (on-prem: divide
# a node's monthly fully-loaded cost by its allocatable vCPU and GiB).
PRESETS = {
    "gke-autopilot": {"cpu": 0.0445, "mem": 0.0049225, "storage": 0.023,
                      "source": "GKE Autopilot on-demand list price (cloud.google.com/kubernetes-engine/pricing, 2026-12-09); storage = S3 Standard list price"},
    "custom": {"cpu": 0.04, "mem": 0.005, "storage": 0.023, "source": "custom (set --price-cpu/--price-mem/--price-storage)"},
}
HOURS = 730.0
GIB = 1073741824.0


class Val:
    """A number plus where it came from."""

    def __init__(self, v, kind, note=""):
        self.v, self.kind, self.note = v, kind, note

    def __repr__(self):
        return "%s(%s)" % (self.kind, self.v)


# ----------------------------------------------------------------- Prometheus ----
def prom_query(base, expr, t):
    url = base.rstrip("/") + "/api/v1/query?" + urllib.parse.urlencode({"query": expr, "time": t})
    with urllib.request.urlopen(url, timeout=30) as r:
        out = json.load(r)
    if out.get("status") != "success":
        raise RuntimeError("Prometheus: %s" % out)
    return out["data"]["result"]


def prom_scalar(base, expr, t):
    res = prom_query(base, expr, t)
    return float(res[0]["value"][1]) if res else None


def read_phases(path):
    phases = []
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or line.startswith("phase,"):
                continue
            name, start, end = line.split(",")[:3]
            phases.append((name, float(start), float(end)))
    return phases


SERIES = ["pods_running", "cpu_requests_cores", "memory_requests_bytes", "cpu_used_cores", "memory_used_bytes",
          "cost_usd_per_hour", "agents"]


def measure(base, phases):
    """avg over each phase, per mode and per Substrate role."""
    out = {}
    for name, start, end in phases:
        dur = max(60, int(end - start))
        row = {}
        for mode in ("pods", "substrate", "substrate-shared"):
            for s in SERIES:
                row[(mode, s)] = prom_scalar(
                    base, 'avg_over_time(agent_savings:%s:by_mode{mode="%s"}[%ds])' % (s, mode, dur), end)
            row[(mode, "pods_running_max")] = prom_scalar(
                base, 'max_over_time(agent_savings:pods_running:by_mode{mode="%s"}[%ds])' % (mode, dur), end)
        for role in ("substrate-worker", "substrate-control", "agent-pod"):
            for s in ("pods_running", "cpu_requests_cores", "memory_requests_bytes"):
                row[(role, s)] = prom_scalar(
                    base, 'avg_over_time(agent_savings:%s:by_role{role="%s"}[%ds])' % (s, role, dur), end)
        out[name] = (start, end, row)
    return out


# ------------------------------------------------------------------- OpenCost ----
def opencost_phases(oc, prom, phases):
    """OpenCost's CPU and memory $ per mode for each phase.

    OpenCost allocates each pod max(request, usage) of CPU and memory over the window and
    prices it at the node's $/vCPU-hour and $/GiB-hour (custom pricing = our prices). Pods
    are mapped to modes with the exporter's agent_savings:pod_role series."""
    out = {}
    for name, start, end in phases:
        dur = max(60, int(end - start))
        roles = {}
        for r in prom_query(prom, "max by (namespace, pod, mode) (max_over_time(agent_savings:pod_role[%ds]))" % dur, end):
            m = r["metric"]
            roles[(m.get("namespace"), m.get("pod"))] = m.get("mode")
        q = urllib.parse.urlencode({"window": "%d,%d" % (int(start), int(end)), "aggregate": "namespace,pod",
                                    "resolution": "1m"})
        with urllib.request.urlopen(oc.rstrip("/") + "/allocation?" + q, timeout=60) as r:
            body = json.load(r)
        sets = body.get("data") or []
        if isinstance(sets, dict):
            sets = [sets]
        sums = {}
        for st in sets:
            for key, a in (st or {}).items():
                if not isinstance(a, dict):
                    continue
                props = a.get("properties") or {}
                ns, pod = props.get("namespace"), props.get("pod")
                if not (ns and pod) and "/" in key:
                    ns, pod = key.split("/", 1)
                mode = roles.get((ns, pod))
                if not mode:
                    continue
                d = sums.setdefault(mode, {"cpu": 0.0, "ram": 0.0, "pods": set()})
                d["cpu"] += float(a.get("cpuCost") or 0)
                d["ram"] += float(a.get("ramCost") or 0)
                d["pods"].add((ns, pod))
        hours = max(end - start, 60) / 3600.0
        out[name] = {m: {"cpu": d["cpu"], "ram": d["ram"], "pods": len(d["pods"]),
                         "monthly": (d["cpu"] + d["ram"]) / hours * HOURS} for m, d in sums.items()}
    return out


# -------------------------------------------------------------------- latency ----
def pct(xs, p):
    if not xs:
        return None
    xs = sorted(xs)
    k = (len(xs) - 1) * p
    lo, hi = math.floor(k), math.ceil(k)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)


def latency(files, idle_gap):
    recs = []
    for pattern in files:
        for path in glob.glob(pattern):
            with open(path) as f:
                for line in f:
                    line = line.strip()
                    if line.startswith("{"):
                        try:
                            recs.append(json.loads(line))
                        except ValueError:
                            pass
    out = {}
    for mode in sorted({r.get("mode") for r in recs if r.get("mode")}):
        rs = [r for r in recs if r.get("mode") == mode and r.get("kind", "load") == "load"]
        if not rs:
            continue
        ok = [r for r in rs if r.get("ok")]
        cold = [r["ms"] for r in ok if r.get("gap_s") is None or r["gap_s"] > idle_gap]
        warm = [r["ms"] for r in ok if r.get("gap_s") is not None and r["gap_s"] <= idle_gap]
        out[mode] = {"n": len(rs), "ok": len(ok), "p50": pct([r["ms"] for r in ok], .5),
                     "p95": pct([r["ms"] for r in ok], .95), "cold_n": len(cold), "cold_p50": pct(cold, .5),
                     "cold_p95": pct(cold, .95), "warm_n": len(warm), "warm_p50": pct(warm, .5),
                     "warm_p95": pct(warm, .95)}
    return out


def first_response(files):
    """From the wake/warm sweep: time to first response of an idle agent vs right after."""
    recs = []
    for pattern in files:
        for path in glob.glob(pattern):
            with open(path) as f:
                for line in f:
                    if line.startswith("{"):
                        try:
                            r = json.loads(line)
                        except ValueError:
                            continue
                        if r.get("kind") in ("wake", "warm"):
                            recs.append(r)
    out = {}
    for mode in sorted({r["mode"] for r in recs}):
        wake = [r["ms"] for r in recs if r["mode"] == mode and r["kind"] == "wake" and r.get("ok")]
        warm = [r["ms"] for r in recs if r["mode"] == mode and r["kind"] == "warm" and r.get("ok")]
        n = len([r for r in recs if r["mode"] == mode and r["kind"] == "wake"])
        d = {"agents": n, "ok": len(wake), "wake_p50": pct(wake, .5), "wake_p95": pct(wake, .95),
             "wake_max": max(wake) if wake else None, "warm_p50": pct(warm, .5), "warm_p95": pct(warm, .95)}
        d["overhead_p50"] = (d["wake_p50"] - d["warm_p50"]) if wake and warm else None
        out[mode] = d
    return out


# ---------------------------------------------------------------------- model ----
def inputs_from(measured, args):
    """Unit costs for the projection: from the idle phase if measured, else ASSUMED."""
    def pick(phase_row, key, default, note):
        v = phase_row.get(key) if phase_row else None
        return Val(v, "MEASURED", note) if v is not None else Val(default, "ASSUMED", note)

    row = None
    if measured:
        name = args.unit_phase if args.unit_phase in measured else next(iter(measured))
        row = measured[name][2]
    n_pods = row.get(("pods", "agents")) if row else None
    agent_cpu = agent_mem = None
    if row and n_pods and row.get(("agent-pod", "cpu_requests_cores")) is not None:
        agent_cpu = row[("agent-pod", "cpu_requests_cores")] / n_pods
        agent_mem = row[("agent-pod", "memory_requests_bytes")] / n_pods
    w = row.get(("substrate-worker", "pods_running")) if row else None
    worker_cpu = worker_mem = None
    if row and w:
        worker_cpu = row[("substrate-worker", "cpu_requests_cores")] / w
        worker_mem = row[("substrate-worker", "memory_requests_bytes")] / w
    return {
        "agent_cpu": Val(agent_cpu, "MEASURED", "CPU request per baseline agent pod") if agent_cpu is not None
        else Val(args.agent_cpu, "ASSUMED", "CPU request per baseline agent pod"),
        "agent_mem": Val(agent_mem, "MEASURED", "memory request per baseline agent pod") if agent_mem is not None
        else Val(args.agent_mem_gib * GIB, "ASSUMED", "memory request per baseline agent pod"),
        "worker_cpu": Val(worker_cpu, "MEASURED", "CPU request per Substrate worker pod") if worker_cpu is not None
        else Val(args.worker_cpu, "ASSUMED", "CPU request per Substrate worker pod"),
        "worker_mem": Val(worker_mem, "MEASURED", "memory request per Substrate worker pod") if worker_mem is not None
        else Val(args.worker_mem_gib * GIB, "ASSUMED", "memory request per Substrate worker pod"),
        "control_cpu": pick(row, ("substrate-control", "cpu_requests_cores"), args.control_cpu,
                            "Substrate control plane CPU requests (fixed)"),
        "control_mem": pick(row, ("substrate-control", "memory_requests_bytes"), args.control_mem_gib * GIB,
                            "Substrate control plane memory requests (fixed)"),
        "workers_now": Val(w, "MEASURED", "WorkerPool workers running in this run") if w else None,
    }


def nodes_for(cpu, mem_bytes, pods, args):
    """Nodes of the --node-* shape needed to hold these requests (ASSUMED shape and packing)."""
    f = args.packable
    return max(1, math.ceil(max(cpu / (args.node_cpu * f), mem_bytes / (args.node_mem_gib * GIB * f),
                                pods / float(args.node_pods - args.node_system_pods))))


def project(inp, price, fleet, duty, args):
    """Monthly $ per mode for each fleet size and duty cycle."""
    cpu_p, mem_p, sto_p = price["cpu"], price["mem"], price["storage"]
    agent_hr = inp["agent_cpu"].v * cpu_p + inp["agent_mem"].v / GIB * mem_p
    worker_hr = inp["worker_cpu"].v * cpu_p + inp["worker_mem"].v / GIB * mem_p
    control_hr = inp["control_cpu"].v * cpu_p + inp["control_mem"].v / GIB * mem_p
    rows = []
    for n in fleet:
        for d in duty:
            active = n * d * args.peak_factor
            workers = max(args.min_workers, math.ceil(active / args.actors_per_worker) + args.warm_workers)
            pods_m = n * args.replicas * agent_hr * HOURS
            snap_m = n * args.snapshot_mb / 1024.0 * sto_p
            sub_m = (workers * worker_hr + control_hr) * HOURS + snap_m
            pods_nodes = nodes_for(n * args.replicas * inp["agent_cpu"].v, n * args.replicas * inp["agent_mem"].v,
                                   n * args.replicas, args)
            sub_nodes = nodes_for(workers * inp["worker_cpu"].v + inp["control_cpu"].v,
                                  workers * inp["worker_mem"].v + inp["control_mem"].v,
                                  workers + args.control_pods, args)
            rows.append({"n": n, "duty": d, "workers": workers, "pods": pods_m, "substrate": sub_m,
                         "snap": snap_m, "saving": (1 - sub_m / pods_m) if pods_m else None,
                         "pods_nodes": pods_nodes, "substrate_nodes": sub_nodes})
    return rows, agent_hr, worker_hr, control_hr


def break_even(agent_hr, worker_hr, control_hr, duty, args):
    """Smallest fleet where Substrate is cheaper, for one duty cycle."""
    for n in range(1, 200001):
        active = n * duty * args.peak_factor
        workers = max(args.min_workers, math.ceil(active / args.actors_per_worker) + args.warm_workers)
        sub = workers * worker_hr + control_hr + n * args.snapshot_mb / 1024.0 * args.price["storage"] / HOURS
        if sub < n * args.replicas * agent_hr:
            return n
    return None


# --------------------------------------------------------------------- report ----
def fmt(v, unit=""):
    if v is None:
        return "n/a"
    if unit == "$":
        if abs(v) < 1:
            return "$%.4f" % v
        return "$%s" % ("{:,.2f}".format(v) if abs(v) < 1000 else "{:,.0f}".format(v))
    if unit == "GiB":
        return "%.2f GiB" % (v / GIB)
    if unit == "%":
        return "%.0f%%" % (v * 100)
    if unit == "ms":
        return "%.0f ms" % v
    return ("%.3f" % v).rstrip("0").rstrip(".") if isinstance(v, float) else str(v)


def report(args, measured, lat, inp, rows, agent_hr, worker_hr, control_hr, oc=None, fr=None):
    p = args.price
    L = ["# Agent savings: Deployments vs Agent Substrate", ""]
    L.append("Every number is tagged **MEASURED** (this cluster, this run), **PRICE** (your inputs) "
             "or **ASSUMED** (modelling inputs nobody measured here). Cost = resources *reserved* "
             "(requests) x price, because that is what nodes are sized by and what request-billed "
             "platforms charge. Usage is shown next to it.")
    L += ["", "## Prices (PRICE)", "",
          "| Input | Value |", "|---|---|",
          "| vCPU-hour | $%s |" % p["cpu"], "| GiB-hour | $%s |" % p["mem"],
          "| Snapshot storage GB-month | $%s |" % p["storage"], "| Source | %s |" % p["source"], ""]
    if measured:
        L += ["## What the cluster did (MEASURED)", "",
              "Averages over each phase from Prometheus (`agent_savings:*` rules). kagent's own control plane "
              "(controller, UI, database) is listed but not counted in either mode.", "",
              "| Phase | Mode | Agents | Pods (avg / max) | CPU req | CPU used | Mem req | Mem used | $/month at this rate |",
              "|---|---|---|---|---|---|---|---|---|"]
        for name, (start, end, row) in measured.items():
            for mode in ("pods", "substrate", "substrate-shared"):
                if row.get((mode, "pods_running")) is None:
                    continue
                hr = row.get((mode, "cost_usd_per_hour"))
                L.append("| %s (%d min) | %s | %s | %s / %s | %s | %s | %s | %s | %s |" % (
                    name, round((end - start) / 60), mode, fmt(row.get((mode, "agents"))),
                    fmt(row.get((mode, "pods_running"))), fmt(row.get((mode, "pods_running_max"))),
                    fmt(row.get((mode, "cpu_requests_cores"))), fmt(row.get((mode, "cpu_used_cores"))),
                    fmt(row.get((mode, "memory_requests_bytes")), "GiB"),
                    fmt(row.get((mode, "memory_used_bytes")), "GiB"),
                    fmt(hr * HOURS if hr is not None else None, "$")))
        L.append("")
    if fr:
        L += ["## Time to first response (MEASURED)", "",
              "After the cool-down, every agent got one request (*wake*) and then one more right away (*warm*), "
              "%d at a time. On Substrate a wake restores the agent's suspended actor onto a worker; a "
              "Deployment's pod was running all along. Both include the model's answer, so *wake overhead* "
              "(wake p50 - warm p50) is the part Substrate adds. If Substrate had not suspended the actors yet "
              "(its idle timeout is longer than the cool-down), wake and warm look alike: lengthen "
              "COOLDOWN_MINUTES." % args.sweep_active, "",
              "| Mode | Agents woken (ok) | Wake p50 | Wake p95 | Wake max | Warm p50 | Warm p95 | Wake overhead (p50) |",
              "|---|---|---|---|---|---|---|---|"]
        for mode, d in fr.items():
            L.append("| %s | %d (%d) | %s | %s | %s | %s | %s | %s |" % (
                mode, d["agents"], d["ok"], fmt(d["wake_p50"], "ms"), fmt(d["wake_p95"], "ms"),
                fmt(d["wake_max"], "ms"), fmt(d["warm_p50"], "ms"), fmt(d["warm_p95"], "ms"),
                fmt(d["overhead_p50"], "ms")))
        L.append("")
    if measured:
        name = args.unit_phase if args.unit_phase in measured else next(iter(measured))
        row = measured[name][2]
        L += ["## Nodes each mode needs (MEASURED requests, ASSUMED node shape)", "",
              "Requests of each mode in the %s phase, packed onto %s vCPU / %s GiB nodes at %.0f%% with "
              "%d pod slots. On the local cluster both modes share the same node(s); this is what each "
              "would need on its own." % (name, args.node_cpu, args.node_mem_gib, args.packable * 100,
                                          args.node_pods - args.node_system_pods), "",
              "| Mode | Agents | Pods | CPU req | Mem req | Nodes needed |", "|---|---|---|---|---|---|"]
        for mode in ("pods", "substrate"):
            c, m, p = (row.get((mode, "cpu_requests_cores")), row.get((mode, "memory_requests_bytes")),
                       row.get((mode, "pods_running")))
            if c is None or m is None or p is None:
                continue
            L.append("| %s | %s | %s | %s | %s | %d |" % (mode, fmt(row.get((mode, "agents"))), fmt(p), fmt(c),
                                                       fmt(m, "GiB"), nodes_for(c, m, p, args)))
        L.append("")
    if oc:
        L += ["## OpenCost: $ from CPU and memory (MEASURED allocation x PRICE)", "",
              "OpenCost's allocation API for each phase window. OpenCost charges each pod max(request, usage) "
              "of CPU and memory at the same $/vCPU-hour and $/GiB-hour, so it can differ a little from the "
              "requests-only table above (a pod using more than it requests costs more here).", "",
              "| Phase | Mode | Pods priced | CPU $ in phase | Memory $ in phase | $/month at this rate | $/agent-month |",
              "|---|---|---|---|---|---|---|"]
        for name, modes in oc.items():
            for mode in ("pods", "substrate", "substrate-shared"):
                d = modes.get(mode)
                if not d:
                    continue
                agents = (measured.get(name, (0, 0, {}))[2].get((mode, "agents")) if measured else None)
                L.append("| %s | %s | %d | %s | %s | %s | %s |" % (
                    name, mode, d["pods"], fmt(d["cpu"], "$"), fmt(d["ram"], "$"), fmt(d["monthly"], "$"),
                    fmt(d["monthly"] / agents, "$") if agents else "n/a"))
        L.append("")
    if lat:
        L += ["## Latency seen by callers (MEASURED)", "",
              "From the load generator. *After idle* = an agent's first request in the run, or one that came "
              "more than %ds after its previous request: on Substrate that usually means restoring a "
              "suspended actor, on Deployments the pod was running all along. Both modes call the same model "
              "through Agent Gateway, so most of the time is the model's." % args.idle_gap, "",
              "| Mode | Requests (ok) | p50 | p95 | After idle: n, p50, p95 | Warm: n, p50, p95 |",
              "|---|---|---|---|---|---|"]
        for mode, s in lat.items():
            L.append("| %s | %d (%d) | %s | %s | %d, %s, %s | %d, %s, %s |" % (
                mode, s["n"], s["ok"], fmt(s["p50"], "ms"), fmt(s["p95"], "ms"), s["cold_n"],
                fmt(s["cold_p50"], "ms"), fmt(s["cold_p95"], "ms"), s["warm_n"], fmt(s["warm_p50"], "ms"),
                fmt(s["warm_p95"], "ms")))
        L.append("")
    L += ["## Unit costs used for the projection", "",
          "| Input | Value | Kind |", "|---|---|---|"]
    for key, unit in (("agent_cpu", ""), ("agent_mem", "GiB"), ("worker_cpu", ""), ("worker_mem", "GiB"),
                      ("control_cpu", ""), ("control_mem", "GiB")):
        v = inp[key]
        L.append("| %s | %s | %s |" % (v.note, fmt(v.v, unit), v.kind))
    L += ["| Agents active at the same moment (duty cycle) | see table | ASSUMED |",
          "| Peak factor over the average active count | %s | ASSUMED |" % args.peak_factor,
          "| Active actors per worker | %s | ASSUMED (one sandbox at a time per worker) |" % args.actors_per_worker,
          "| Warm spare workers | %s | ASSUMED |" % args.warm_workers,
          "| Smallest pool | %s | %s |" % (args.min_workers, getattr(args, "min_workers_kind", "PRICE/flag")),
          "| Snapshot size per agent | %s MB | ASSUMED |" % args.snapshot_mb,
          "| Node shape | %s vCPU, %s GiB, %d pods, %.0f%% packable | ASSUMED |" % (
              args.node_cpu, args.node_mem_gib, args.node_pods, args.packable * 100),
          "| Replicas per baseline agent | %s | ASSUMED |" % args.replicas,
          "| Substrate control plane | fixed, does not grow with fleet size | ASSUMED |", "",
          "Hourly: baseline agent %s, Substrate worker %s, Substrate control plane %s." % (
              fmt(agent_hr, "$"), fmt(worker_hr, "$"), fmt(control_hr, "$")), ""]
    L += ["## Projection to other fleet sizes (MODELED)", "",
          "Pods: every agent keeps its pod. Substrate: workers = max(min pool, ceil(agents x duty x peak / "
          "actors per worker) + warm spares), plus the fixed control plane and snapshot storage.", "",
          "Nodes: how many %s vCPU / %s GiB nodes (%.0f%% packable, %d pod slots of which %d taken by "
          "system pods) the agents of each mode need on their own (ASSUMED node shape)." % (
              args.node_cpu, args.node_mem_gib, args.packable * 100, args.node_pods, args.node_system_pods), "",
          "| Agents | Active (duty) | Pods $/month | Pods nodes | Substrate workers | Substrate nodes | Substrate $/month | of which snapshots | Saving |",
          "|---|---|---|---|---|---|---|---|---|"]
    for r in rows:
        L.append("| {:,} | {:.0%} | {} | {} | {} | {} | {} | {} | {} |".format(
            r["n"], r["duty"], fmt(r["pods"], "$"), r["pods_nodes"], r["workers"], r["substrate_nodes"],
            fmt(r["substrate"], "$"), fmt(r["snap"], "$"), fmt(r["saving"], "%")))
    L.append("")
    L += ["Break-even fleet size (Substrate cheaper from this many agents):", ""]
    for d in args.duty:
        be = break_even(agent_hr, worker_hr, control_hr, d, args)
        L.append("- %.0f%% active: %s" % (d * 100, "{:,} agents".format(be) if be else "not within 200,000"))
    L += ["", "## Read this before quoting the numbers", "",
          "- The baseline is one Deployment per agent running `runtime/mini_agent.py`. kagent 1.x runs every "
          "Agent on Substrate, so there is no kagent setting for the old pod-per-agent mode; the baseline "
          "reproduces it. Its requests are the main cost input: set them to what your real agent pods "
          "request (`AGENT_SAVINGS_POD_CPU`, `AGENT_SAVINGS_POD_MEMORY`).",
          "- At small fleets Substrate can cost *more*: its control plane and warm pool are fixed. The "
          "saving comes from fleets where most agents are idle most of the time.",
          "- A local Mac cluster runs Substrate's object store (rustfs) and Postgres in ate-system; they are "
          "counted as control plane. In a cloud you would use S3/GCS instead (the snapshot line).",
          "- Not priced: the model/LLM itself (same in both modes), network, the cluster fee, node overhead "
          "(DaemonSets, system reserved), and bin-packing waste.",
          ""]
    return "\n".join(L)


SECTION_KEYS = {"prices": "## Prices", "measured": "## What the cluster did", "first-response": "## Time to first",
                "nodes": "## Nodes each", "opencost": "## OpenCost", "latency": "## Latency",
                "units": "## Unit costs", "projection": "## Projection", "notes": "## Read this"}


def only_sections(text, wanted):
    keys = [w.strip() for w in wanted.split(",") if w.strip()]
    bad = [k for k in keys if k not in SECTION_KEYS]
    if bad:
        raise SystemExit("--sections: unknown %s (choose from %s)" % (", ".join(bad), ", ".join(SECTION_KEYS)))
    parts = text.split("\n## ")
    out = [parts[0].split("\n")[0]]  # title
    for part in parts[1:]:
        if any(("## " + part).startswith(SECTION_KEYS[k]) for k in keys):
            out.append("## " + part.rstrip())
    return "\n\n".join(out) + "\n"


def parse_list(s, conv):
    return [conv(x) for x in s.split(",") if x.strip()]


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--prometheus", help="Prometheus base URL, e.g. http://localhost:19090")
    ap.add_argument("--phases", help="phases.csv from deploy.sh run (phase,start_epoch,end_epoch)")
    ap.add_argument("--opencost", help="OpenCost API base URL, e.g. http://localhost:19003 (needs --prometheus)")
    ap.add_argument("--latency", nargs="*", default=[], help="loadgen JSONL files (globs ok)")
    ap.add_argument("--now-minutes", type=int, help="no run: treat the last N minutes as one phase 'now'")
    ap.add_argument("--sections", help="print only these sections: prices, measured, first-response, nodes, "
                    "opencost, latency, units, projection, notes (comma-separated)")
    ap.add_argument("--unit-phase", default="idle", help="phase whose averages give the unit costs (default idle)")
    ap.add_argument("--preset", default="gke-autopilot", choices=sorted(PRESETS))
    ap.add_argument("--price-cpu", type=float, help="$ per vCPU-hour")
    ap.add_argument("--price-mem", type=float, help="$ per GiB-hour")
    ap.add_argument("--price-storage", type=float, help="$ per GB-month (snapshots)")
    ap.add_argument("--fleet", default="10,50,100,1000,10000")
    ap.add_argument("--duty", default="0.01,0.05,0.2", help="fraction of agents active at the same moment")
    ap.add_argument("--peak-factor", type=float, default=2.0)
    ap.add_argument("--actors-per-worker", type=float, default=1.0)
    ap.add_argument("--warm-workers", type=int, default=2)
    ap.add_argument("--min-workers", type=int, help="smallest pool kept (default: the measured WorkerPool size, else 3)")
    ap.add_argument("--snapshot-mb", type=float, default=50.0)
    ap.add_argument("--replicas", type=int, default=1)
    ap.add_argument("--node-cpu", type=float, default=4.0, help="node vCPU (ASSUMED shape)")
    ap.add_argument("--node-mem-gib", type=float, default=16.0, help="node memory GiB")
    ap.add_argument("--node-pods", type=int, default=110, help="max pods per node (kubelet default)")
    ap.add_argument("--node-system-pods", type=int, default=10, help="pod slots DaemonSets/system pods take")
    ap.add_argument("--packable", type=float, default=0.85, help="share of a node pods can request")
    ap.add_argument("--control-pods", type=int, default=6, help="Substrate control-plane pods (for pod slots)")
    ap.add_argument("--sweep-active", type=int, default=5, help="(report text) agents woken at a time")
    ap.add_argument("--idle-gap", type=int, default=120, help="seconds without a request that count as idle")
    # ASSUMED fallbacks when nothing was measured
    ap.add_argument("--agent-cpu", type=float, default=0.1)
    ap.add_argument("--agent-mem-gib", type=float, default=0.25)
    ap.add_argument("--worker-cpu", type=float, default=0.5)
    ap.add_argument("--worker-mem-gib", type=float, default=1.0)
    ap.add_argument("--control-cpu", type=float, default=1.0)
    ap.add_argument("--control-mem-gib", type=float, default=2.0)
    ap.add_argument("--out", help="write the markdown report here (default stdout)")
    ap.add_argument("--json", help="also write the raw numbers as JSON here")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args(argv)
    if args.self_test:
        return self_test()

    price = dict(PRESETS[args.preset])
    for k, a in (("cpu", args.price_cpu), ("mem", args.price_mem), ("storage", args.price_storage)):
        if a is not None:
            price[k] = a
            price["source"] = "custom (--price-*) over %s" % args.preset
    args.price = price
    args.fleet = parse_list(args.fleet, int)
    args.duty = parse_list(args.duty, float)

    measured = {}
    phases = read_phases(args.phases) if args.phases else []
    if args.now_minutes and not phases:
        import time
        end = time.time()
        phases = [("now", end - args.now_minutes * 60, end)]
        args.unit_phase = "now"
    if args.prometheus and phases:
        measured = measure(args.prometheus, phases)
    lat = latency(args.latency, args.idle_gap) if args.latency else {}
    fr = first_response(args.latency) if args.latency else {}
    oc = {}
    if args.opencost and args.prometheus and phases:
        try:
            oc = opencost_phases(args.opencost, args.prometheus, phases)
        except Exception as e:  # noqa: BLE001 - report still useful without it
            print("OpenCost not used: %s" % e, file=sys.stderr)
    inp = inputs_from(measured, args)
    if args.min_workers is None:
        w = inp.get("workers_now")
        args.min_workers = int(round(w.v)) if w else 3
        args.min_workers_kind = "MEASURED pool size" if w else "ASSUMED"
    rows, agent_hr, worker_hr, control_hr = project(inp, price, args.fleet, args.duty, args)
    text = report(args, measured, lat, inp, rows, agent_hr, worker_hr, control_hr, oc, fr)
    if args.sections:
        text = only_sections(text, args.sections)
    if args.out:
        with open(args.out, "w") as f:
            f.write(text + "\n")
        print("wrote %s" % args.out)
    else:
        print(text)
    if args.json:
        with open(args.json, "w") as f:
            json.dump({"price": price, "latency": lat, "first_response": fr, "opencost": oc, "projection": rows,
                       "inputs": {k: (v.v, v.kind) for k, v in inp.items() if v},
                       "measured": {ph: {"%s/%s" % k: v for k, v in r[2].items()} for ph, r in measured.items()}},
                      f, indent=2)
    return 0


def self_test():
    class A:
        node_cpu, node_mem_gib, node_pods, node_system_pods, packable, control_pods = 4.0, 16.0, 110, 10, 0.85, 6
        peak_factor, actors_per_worker, warm_workers, min_workers = 2.0, 1.0, 2, 3
        snapshot_mb, replicas, unit_phase = 50.0, 1, "idle"
        agent_cpu, agent_mem_gib, worker_cpu, worker_mem_gib, control_cpu, control_mem_gib = .1, .25, .5, 1, 1, 2
        price = PRESETS["gke-autopilot"]
    a = A()
    inp = inputs_from({}, a)
    assert all(inp[k].kind == "ASSUMED" for k in ("agent_cpu", "worker_cpu", "control_cpu"))
    rows, agent_hr, worker_hr, control_hr = project(inp, a.price, [10, 1000], [0.05], a)
    # 0.1 vCPU + 0.25 GiB per agent
    assert abs(agent_hr - (0.1 * 0.0445 + 0.25 * 0.0049225)) < 1e-12
    # 1000 agents, 5% x2 peak = 100 active -> 100 + 2 warm workers
    assert rows[1]["workers"] == 102, rows[1]
    assert rows[0]["workers"] == 3          # min pool
    assert rows[0]["saving"] < 0 < rows[1]["saving"], rows  # small fleet loses, big fleet wins
    measured = {"idle": (0, 600, {("pods", "agents"): 10.0, ("agent-pod", "cpu_requests_cores"): 1.0,
                                  ("agent-pod", "memory_requests_bytes"): 10 * 256 * 1048576.0,
                                  ("substrate-worker", "pods_running"): 2.0,
                                  ("substrate-worker", "cpu_requests_cores"): 1.0,
                                  ("substrate-worker", "memory_requests_bytes"): 2 * GIB,
                                  ("substrate-control", "cpu_requests_cores"): 0.8,
                                  ("substrate-control", "memory_requests_bytes"): 1.5 * GIB})}
    inp = inputs_from(measured, a)
    assert inp["agent_cpu"].kind == "MEASURED" and abs(inp["agent_cpu"].v - 0.1) < 1e-9
    assert inp["worker_mem"].v == GIB and inp["control_cpu"].v == 0.8
    assert break_even(agent_hr, worker_hr, control_hr, 0.05, a) is not None
    assert pct([1, 2, 3, 4], .5) == 2.5
    # 50 agents x 0.1 CPU = 5 CPU -> 2 nodes of 4 x 0.85; 250 pods -> 3 nodes by pod slots
    assert nodes_for(5.0, 50 * 0.25 * GIB, 50, a) == 2
    assert nodes_for(0.1, GIB, 250, a) == 3
    import tempfile
    with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
        for mode, ms in (("pods", (100, 90)), ("substrate", (900, 100))):
            f.write(json.dumps({"mode": mode, "kind": "wake", "ok": True, "ms": ms[0]}) + "\n")
            f.write(json.dumps({"mode": mode, "kind": "warm", "ok": True, "ms": ms[1]}) + "\n")
    fr = first_response([f.name])
    assert fr["substrate"]["overhead_p50"] == 800 and fr["pods"]["overhead_p50"] == 10, fr
    assert latency([f.name], 120) == {}   # sweep requests are not load requests
    print("self-test ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
