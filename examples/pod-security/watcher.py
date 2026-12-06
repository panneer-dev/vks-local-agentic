#!/usr/bin/env python3
"""Live trigger for the pod security inspector agent.

Watches pods (read-only), and when a pod is created or its security-relevant spec
changes, asks the kagent agent to inspect it. Standard library only, so it runs on the
stock multi-arch python:alpine image.

Flood control, in order:
  1. Prefilter (WATCH_TRIGGER=risky): only pods with a host-access-looking field are sent.
  2. Dedupe: pods are keyed by owner (Deployment/DaemonSet/...) + a hash of their security
     fields. A key seen within WATCH_DEDUPE_TTL reuses the cached verdict, no model call.
  3. Debounce + batching: changes are collected for WATCH_DEBOUNCE seconds (or until
     WATCH_BATCH_MAX pods) and sent as one request.
  4. Rate limit: at most WATCH_MAX_SCANS_PER_HOUR requests; the rest wait in the queue.
  5. One request at a time per watcher shard.

Findings go to stdout, to a Kubernetes Event on each pod (EVENTS=on), and to the report
ConfigMap (REPORT_STORE=configmap).
"""
import hashlib
import json
import os
import re
import socket
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from datetime import datetime, timezone

E = os.environ.get
AGENT = E("AGENT_NAME", "pod-security-inspector")
AGENT_NS = E("KAGENT_NS", "kagent")
# kagent 1.0 A2A endpoint: POST /agents/{namespace}/{name}, JSON-RPC SendMessage, A2A-Version: 1.0
A2A_URL = E("A2A_URL", f"http://kagent-controller.{AGENT_NS}.svc.cluster.local:8083/agents/{AGENT_NS}/{AGENT}")
NAMESPACES = [n.strip() for n in E("SCAN_NAMESPACES", "*").split(",") if n.strip()]
EXCLUDE = {n.strip() for n in E("EXCLUDE_NAMESPACES", "").split(",") if n.strip()}
EXPECTED = [n.strip() for n in E("EXPECTED_INFRA", "").split(",") if n.strip()]
TRIGGER = E("WATCH_TRIGGER", "risky")            # risky | all
INITIAL = E("WATCH_INITIAL", "risky")            # risky | all | none: existing pods at startup
SKIP_EXPECTED = E("WATCH_SKIP_EXPECTED", "on") == "on"
DEBOUNCE = float(E("WATCH_DEBOUNCE", "20"))
BATCH_MAX = int(E("WATCH_BATCH_MAX", "10"))
MAX_PER_HOUR = int(E("WATCH_MAX_SCANS_PER_HOUR", "30"))
DEDUPE_TTL = float(E("WATCH_DEDUPE_TTL", "86400"))
A2A_TIMEOUT = float(E("WATCH_A2A_TIMEOUT", "600"))
EVENTS = E("EVENTS", "on") == "on"
REPORT_STORE = E("REPORT_STORE", "configmap")    # configmap | off
REPORT_CM = E("REPORT_CONFIGMAP", f"{AGENT}-reports")
REPORT_HISTORY = int(E("REPORT_HISTORY", "10"))
SHARDS = int(E("WATCH_SHARDS", "1"))
API = E("K8S_API", "https://kubernetes.default.svc")
SA = E("SA_DIR", "/var/run/secrets/kubernetes.io/serviceaccount")
HOST = socket.gethostname()
m = re.search(r"-(\d+)$", HOST)
SHARD = int(E("WATCH_SHARD", m.group(1) if m else "0")) % max(SHARDS, 1)

DANGEROUS_CAPS = {"SYS_ADMIN", "SYS_MODULE", "SYS_PTRACE", "SYS_RAWIO", "DAC_READ_SEARCH", "SYS_BOOT",
                  "BPF", "PERFMON", "ALL", "NET_ADMIN", "NET_RAW", "SYS_CHROOT", "SETUID", "SETGID",
                  "DAC_OVERRIDE", "CHOWN", "FOWNER", "MKNOD", "SYS_RESOURCE"}
SEV_RANK = {"CRITICAL": 4, "HIGH": 3, "MEDIUM": 2, "LOW": 1, "CLEAN": 0}
VERDICT_RE = re.compile(r"^\W*VERDICT\s+([a-z0-9.-]+)/([a-z0-9.-]+)\s+(CRITICAL|HIGH|MEDIUM|LOW|CLEAN)\b\s*(.*)$",
                        re.I | re.M)


def log(msg, **kv):
    rec = {"ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "shard": SHARD, "msg": msg}
    rec.update(kv)
    print(json.dumps(rec), flush=True)


# ---------------------------------------------------------------- Kubernetes API
def _ctx():
    if not API.startswith("https"):
        return None
    c = ssl.create_default_context(cafile=os.path.join(SA, "ca.crt"))
    return c


CTX = _ctx()


def _token():
    try:
        with open(os.path.join(SA, "token")) as f:   # re-read: projected tokens rotate
            return f.read().strip()
    except OSError:
        return ""


def k8s(method, path, body=None, ctype="application/json", timeout=30, stream=False):
    req = urllib.request.Request(API + path, method=method)
    tok = _token()
    if tok:
        req.add_header("Authorization", "Bearer " + tok)
    req.add_header("Accept", "application/json")
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        req.add_header("Content-Type", ctype)
    resp = urllib.request.urlopen(req, data=data, timeout=timeout, context=CTX)
    if stream:
        return resp
    with resp:
        raw = resp.read()
        return json.loads(raw) if raw else {}


# ---------------------------------------------------------------- pod analysis
def containers(spec):
    return (spec.get("containers") or []) + (spec.get("initContainers") or []) + (spec.get("ephemeralContainers") or [])


def security_view(pod):
    """The fields the checks look at; their hash decides whether a pod changed."""
    s = pod.get("spec") or {}
    return {
        "pod": {k: s.get(k) for k in ("hostPID", "hostIPC", "hostNetwork", "securityContext",
                                      "automountServiceAccountToken")},
        "volumes": sorted([v.get("name", ""), (v.get("hostPath") or {}).get("path")]
                          for v in (s.get("volumes") or []) if v.get("hostPath")),
        "containers": [{"name": c.get("name"), "sc": c.get("securityContext"),
                        "hostPorts": [p.get("hostPort") for p in (c.get("ports") or []) if p.get("hostPort")],
                        "ro": sorted(vm.get("mountPath", "") for vm in (c.get("volumeMounts") or [])
                                     if vm.get("readOnly"))}
                       for c in containers(s)],
    }


def fingerprint(pod):
    return hashlib.sha256(json.dumps(security_view(pod), sort_keys=True).encode()).hexdigest()[:16]


def looks_risky(pod):
    s = pod.get("spec") or {}
    if s.get("hostPID") or s.get("hostIPC") or s.get("hostNetwork"):
        return True
    if any(v.get("hostPath") for v in (s.get("volumes") or [])):
        return True
    psc = s.get("securityContext") or {}
    if psc.get("runAsUser") == 0 or (psc.get("seccompProfile") or {}).get("type") == "Unconfined":
        return True
    for c in containers(s):
        sc = c.get("securityContext") or {}
        if sc.get("privileged") or sc.get("allowPrivilegeEscalation") or sc.get("runAsUser") == 0:
            return True
        if sc.get("procMount") == "Unmasked" or (sc.get("seccompProfile") or {}).get("type") == "Unconfined":
            return True
        if set((sc.get("capabilities") or {}).get("add") or []) & DANGEROUS_CAPS:
            return True
        if any(p.get("hostPort") for p in (c.get("ports") or [])):
            return True
    return False


def owner_of(pod):
    md = pod.get("metadata") or {}
    for ref in md.get("ownerReferences") or []:
        if ref.get("controller"):
            kind, name = ref.get("kind", ""), ref.get("name", "")
            if kind == "ReplicaSet":
                h = (md.get("labels") or {}).get("pod-template-hash")
                if h and name.endswith("-" + h):
                    return "Deployment", name[: -len(h) - 1]
            if kind == "Job" and re.search(r"-\d{8,}$", name):
                return "CronJob", re.sub(r"-\d{8,}$", "", name)
            return kind, name
    return "Pod", md.get("name", "")


def is_expected(ns, name):
    for e in EXPECTED:
        if "/" in e:
            ens, prefix = e.split("/", 1)
            if ns == ens and name.startswith(prefix):
                return True
        elif ns == e:
            return True
    return False


def in_scope(ns):
    if ns in EXCLUDE:
        return False
    if NAMESPACES != ["*"] and ns not in NAMESPACES:
        return False
    return SHARDS <= 1 or zlib.crc32(ns.encode()) % SHARDS == SHARD


# ---------------------------------------------------------------- state
lock = threading.Condition()
pending = {}          # "ns/pod" -> pod dict (latest wins)
first_pending = None  # monotonic time the oldest pending item arrived
verdicts = {}         # dedupe key -> (severity, detail, time)
seen_fp = {}          # "ns/pod" -> fingerprint already handled
sent_times = []       # monotonic times of A2A calls in the last hour


def dedupe_key(pod):
    ns = pod["metadata"]["namespace"]
    kind, name = owner_of(pod)
    return f"{ns}/{kind}/{name}/{fingerprint(pod)}"


def offer(pod, reason):
    """A pod was added or changed: decide whether it needs the agent."""
    global first_pending
    md = pod.get("metadata") or {}
    ns, name = md.get("namespace", ""), md.get("name", "")
    if not in_scope(ns) or md.get("deletionTimestamp"):
        return
    if SKIP_EXPECTED and is_expected(ns, name):
        return
    if TRIGGER == "risky" and not looks_risky(pod):
        return
    fp = fingerprint(pod)
    pk = f"{ns}/{name}"
    with lock:
        if seen_fp.get(pk) == fp:
            return                          # status-only update, nothing security-relevant changed
        seen_fp[pk] = fp
        cached = verdicts.get(dedupe_key(pod))
        if cached and time.monotonic() - cached[2] < DEDUPE_TTL:
            log("dedupe: reusing verdict", pod=pk, severity=cached[0])
            threading.Thread(target=emit_event, args=(pod, cached[0], cached[1], True), daemon=True).start()
            return
        pending[pk] = pod
        if first_pending is None:
            first_pending = time.monotonic()
        lock.notify()
    log("queued", pod=pk, reason=reason, owner="/".join(owner_of(pod)))


def watch(ns):
    base = "/api/v1/pods" if ns == "*" else f"/api/v1/namespaces/{ns}/pods"
    rv = None
    while True:
        try:
            if rv is None:
                lst = k8s("GET", base + "?limit=500")
                items = list(lst.get("items") or [])
                cont = (lst.get("metadata") or {}).get("continue")
                while cont:
                    page = k8s("GET", base + "?limit=500&continue=" + urllib.parse.quote(cont))
                    items += page.get("items") or []
                    cont = (page.get("metadata") or {}).get("continue")
                rv = (lst.get("metadata") or {}).get("resourceVersion")
                for p in items:
                    if INITIAL == "none":
                        md = p.get("metadata") or {}
                        with lock:
                            seen_fp[f"{md.get('namespace')}/{md.get('name')}"] = fingerprint(p)
                    elif INITIAL == "all" or looks_risky(p):
                        offer(p, "existing")
                log("listed", scope=ns, pods=len(items))
            q = urllib.parse.urlencode({"watch": "1", "resourceVersion": rv, "allowWatchBookmarks": "true",
                                        "timeoutSeconds": "300"})
            with k8s("GET", f"{base}?{q}", timeout=330, stream=True) as resp:
                for line in resp:
                    if not line.strip():
                        continue
                    ev = json.loads(line)
                    obj = ev.get("object") or {}
                    t = ev.get("type")
                    if t == "ERROR":
                        if obj.get("code") == 410:
                            rv = None             # too old: relist
                        break
                    rv = (obj.get("metadata") or {}).get("resourceVersion", rv)
                    if t in ("ADDED", "MODIFIED"):
                        offer(obj, t.lower())
                    elif t == "DELETED":
                        md = obj.get("metadata") or {}
                        with lock:
                            seen_fp.pop(f"{md.get('namespace')}/{md.get('name')}", None)
        except urllib.error.HTTPError as e:
            if e.code == 410:
                rv = None
            log("watch error", scope=ns, error=f"HTTP {e.code}")
            time.sleep(5)
        except Exception as e:  # network blips, apiserver restarts
            log("watch error", scope=ns, error=str(e))
            time.sleep(5)


# ---------------------------------------------------------------- agent call
def task_text(batch):
    lines = []
    for pk, pod in batch:
        kind, name = owner_of(pod)
        lines.append(f"- {pk} (owner {kind}/{name})")
    return ("Live scan. These pods were just created or changed. Inspect only these pods and report "
            "your findings:\n" + "\n".join(lines) +
            "\nEnd with the VERDICT lines, one per pod listed above.")


def _parts_text(parts):
    return [p["text"] for p in parts or [] if isinstance(p, dict) and isinstance(p.get("text"), str)]


def extract_text(result):
    """The agent's reply from a SendMessage/GetTask result: task artifacts, else a message."""
    task = result.get("task", result) if isinstance(result, dict) else {}
    out = []
    for art in task.get("artifacts") or []:
        out += _parts_text(art.get("parts"))
    if not out and isinstance(result, dict) and isinstance(result.get("message"), dict):
        out = _parts_text(result["message"].get("parts"))
    if not out:
        out = _parts_text(((task.get("status") or {}).get("message") or {}).get("parts"))
    return "\n".join(out)


TERMINAL = {"TASK_STATE_COMPLETED", "TASK_STATE_FAILED", "TASK_STATE_CANCELED", "TASK_STATE_REJECTED",
            "TASK_STATE_INPUT_REQUIRED", "TASK_STATE_AUTH_REQUIRED"}


def a2a(method, params, timeout):
    rid = f"{method}-{HOST}-{int(time.time() * 1000)}"
    body = {"jsonrpc": "2.0", "id": rid, "method": method, "params": params}
    req = urllib.request.Request(A2A_URL, data=json.dumps(body).encode(), method="POST",
                                 headers={"Content-Type": "application/json", "Accept": "application/json",
                                          "A2A-Version": "1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        res = json.loads(resp.read() or b"{}")
    if "error" in res:
        raise RuntimeError(f"A2A {method} error: {res['error']}")
    return res.get("result") or {}


def ask_agent(text):
    """SendMessage blocks until the turn ends; poll GetTask if a server returns early."""
    deadline = time.monotonic() + A2A_TIMEOUT
    mid = f"msg-{HOST}-{int(time.time() * 1000)}"
    result = a2a("SendMessage", {"message": {"messageId": mid, "role": "ROLE_USER", "parts": [{"text": text}]}},
                 A2A_TIMEOUT)
    task = result.get("task") if isinstance(result.get("task"), dict) else None
    while task and (task.get("status") or {}).get("state") not in TERMINAL and time.monotonic() < deadline:
        time.sleep(5)
        task = a2a("GetTask", {"id": task.get("id")}, 60)
        result = {"task": task}
    state = ((task or {}).get("status") or {}).get("state")
    if task and state != "TASK_STATE_COMPLETED":
        log("agent task did not complete", state=state)
    return extract_text(result)


# ---------------------------------------------------------------- outputs
def emit_event(pod, severity, detail, cached=False):
    if not EVENTS:
        return
    md = pod["metadata"]
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    bad = SEV_RANK.get(severity, 0) >= SEV_RANK["HIGH"]
    msg = f"{severity}: {detail}".strip().rstrip(":")
    if cached:
        msg += " (cached verdict for the same owner and spec)"
    msg += f". Full report: kubectl -n {AGENT_NS} get configmap {REPORT_CM}"
    ev = {"apiVersion": "v1", "kind": "Event",
          "metadata": {"generateName": f"{md['name']}.hostaccess.", "namespace": md["namespace"],
                       "labels": {"app.kubernetes.io/instance": AGENT}},
          "involvedObject": {"apiVersion": "v1", "kind": "Pod", "name": md["name"],
                             "namespace": md["namespace"], "uid": md.get("uid")},
          "reason": "HostAccessRisk" if severity != "CLEAN" else "HostAccessClean",
          "message": msg[:1000], "type": "Warning" if bad else "Normal",
          "source": {"component": AGENT}, "reportingComponent": AGENT, "reportingInstance": HOST,
          "firstTimestamp": now, "lastTimestamp": now, "count": 1}
    try:
        k8s("POST", f"/api/v1/namespaces/{md['namespace']}/events", ev)
    except Exception as e:
        log("event failed", pod=f"{md['namespace']}/{md['name']}", error=str(e))


def store_report(batch, text, parsed, prefix=None):
    if REPORT_STORE != "configmap":
        return
    ts = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    prefix = prefix or f"shard{SHARD}-"
    summary = {"time": ts, "pods": [pk for pk, _ in batch],
               "verdicts": {pk: {"severity": s, "detail": d} for pk, (s, d) in parsed.items()}}
    try:
        cm = k8s("GET", f"/api/v1/namespaces/{AGENT_NS}/configmaps/{REPORT_CM}")
        keys = sorted(k for k in (cm.get("data") or {}) if k.startswith(prefix + "report-"))
        drop = keys[: max(0, len(keys) - REPORT_HISTORY + 1)]
        data = {k: None for k in drop}
        data.update({f"{prefix}report-{ts}.md": text[:200000], f"{prefix}latest.md": text[:200000],
                     f"{prefix}latest.json": json.dumps(summary)})
        k8s("PATCH", f"/api/v1/namespaces/{AGENT_NS}/configmaps/{REPORT_CM}", {"data": data},
            ctype="application/merge-patch+json")
    except Exception as e:
        log("report store failed", error=str(e))


def parse_verdicts(text):
    out = {}
    for ns, pod, sev, rest in VERDICT_RE.findall(text):
        out[f"{ns}/{pod}"] = (sev.upper(), rest.strip())
    return out


def handle(batch):
    # Replicas of one owner with the same spec are asked about once; the rest share the verdict.
    reps, rep_of = [], {}
    for pk, pod in batch:
        dk = dedupe_key(pod)
        if dk not in rep_of:
            rep_of[dk] = pk
            reps.append((pk, pod))
    text = ask_agent(task_text(reps))
    parsed = parse_verdicts(text)
    print(f"----- {AGENT} live report ({len(reps)} pods asked, {len(batch)} covered) -----\n{text}\n-----",
          flush=True)
    for pk, pod in batch:
        rep = rep_of[dedupe_key(pod)]
        sev, detail = parsed.get(rep, ("UNKNOWN", "the agent gave no verdict line for this pod"))
        if rep != pk and sev != "UNKNOWN":
            detail += f" (same owner and spec as {rep})"
        log("verdict", pod=pk, severity=sev, detail=detail)
        if sev != "UNKNOWN":
            with lock:
                verdicts[dedupe_key(pod)] = (sev, detail, time.monotonic())
        emit_event(pod, sev, detail)
    store_report(batch, text, parsed)


def batcher():
    global first_pending
    while True:
        with lock:
            while not pending:
                lock.wait()
            # Debounce: wait until the oldest item is DEBOUNCE old, or the batch is full.
            while len(pending) < BATCH_MAX and time.monotonic() - first_pending < DEBOUNCE:
                lock.wait(timeout=max(0.1, DEBOUNCE - (time.monotonic() - first_pending)))
            now = time.monotonic()
            sent_times[:] = [t for t in sent_times if now - t < 3600]
            if len(sent_times) >= MAX_PER_HOUR:
                wait = 3600 - (now - sent_times[0])
                log("rate limited", queued=len(pending), retry_in_s=int(wait))
                lock.wait(timeout=min(wait, 60))
                continue
            keys = list(pending)[:BATCH_MAX]
            batch = [(k, pending.pop(k)) for k in keys]
            first_pending = time.monotonic() if pending else None
            sent_times.append(now)
        log("scanning", pods=[k for k, _ in batch])
        try:
            handle(batch)
        except Exception as e:
            log("scan failed; requeueing", error=str(e))
            with lock:
                for k, p in batch:
                    pending.setdefault(k, p)
                    seen_fp.pop(k, None)
                if first_pending is None:
                    first_pending = time.monotonic()
            time.sleep(30)


def once(task):
    """One full scan (scheduled CronJob): ask, print, store under 'scheduled-'."""
    log("scheduled scan", agent=A2A_URL)
    text = ask_agent(task)
    print(f"----- {AGENT} scheduled report -----\n{text}\n-----", flush=True)
    store_report([], text, parse_verdicts(text), prefix="scheduled-")
    return 0 if text else 1


def main():
    scopes = ["*"] if NAMESPACES == ["*"] else [n for n in NAMESPACES if in_scope(n)]
    log("starting", agent=A2A_URL, scopes=scopes, shards=SHARDS, trigger=TRIGGER, debounce_s=DEBOUNCE,
        batch_max=BATCH_MAX, max_scans_per_hour=MAX_PER_HOUR)
    for s in scopes:
        threading.Thread(target=watch, args=(s,), daemon=True).start()
    threading.Thread(target=batcher, daemon=True).start()
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    try:
        if len(sys.argv) > 2 and sys.argv[1] == "--once":
            sys.exit(once(sys.argv[2]))
        main()
    except KeyboardInterrupt:
        sys.exit(0)
