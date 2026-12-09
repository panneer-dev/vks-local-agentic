#!/usr/bin/env python3
"""Bursty agent traffic for the savings benchmark. Runs in-cluster as a Job.

Every INTERVAL seconds it picks ACTIVE agents at random (seeded, so the pods run and the
Substrate run see the same pattern by agent index) and sends each one A2A 1.0
`SendMessage`. Most agents sit idle most of the time, which is what real agent fleets
look like and where one-pod-per-agent wastes money.

Targets file: one line per agent, "<mode> <name> <url>".
Output: one JSON line per request on stdout:
  {"ts", "mode", "agent", "ms", "ok", "status", "gap_s", "error"}
gap_s is seconds since this agent's previous request in this run (null for its first),
so the report can tell requests that hit a warm agent from ones that woke an idle one.
"""
import argparse
import json
import random
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid


def send(url, text, timeout):
    body = json.dumps({"jsonrpc": "2.0", "id": str(uuid.uuid4()), "method": "SendMessage",
                       "params": {"message": {"messageId": str(uuid.uuid4()), "role": "ROLE_USER",
                                              "parts": [{"text": text}]}}}).encode()
    req = urllib.request.Request(url, data=body, headers={
        "Content-Type": "application/json", "A2A-Version": "1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        out = json.load(resp)
    if "error" in out:
        raise RuntimeError(out["error"].get("message", "A2A error"))
    return resp.status


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--targets", required=True)
    ap.add_argument("--mode", required=True, help="which targets to load: pods or substrate")
    ap.add_argument("--duration", type=int, default=300, help="seconds")
    ap.add_argument("--interval", type=int, default=30, help="seconds between rounds")
    ap.add_argument("--active", type=int, default=2, help="agents called per round")
    ap.add_argument("--prompt", default="Reply with one short sentence: what is Kubernetes?")
    ap.add_argument("--timeout", type=int, default=300)
    ap.add_argument("--seed", type=int, default=42)
    a = ap.parse_args()

    targets = []
    with open(a.targets) as f:
        for line in f:
            parts = line.split()
            if len(parts) == 3 and parts[0] == a.mode:
                targets.append((parts[1], parts[2]))
    if not targets:
        sys.exit("no targets for mode %s in %s" % (a.mode, a.targets))
    rng = random.Random(a.seed)
    last = {}
    lock = threading.Lock()

    def one(name, url):
        t0 = time.time()
        with lock:
            gap = round(t0 - last[name], 1) if name in last else None
            last[name] = t0
        rec = {"ts": round(t0, 3), "mode": a.mode, "agent": name, "gap_s": gap}
        try:
            rec["status"] = send(url, a.prompt, a.timeout)
            rec["ok"] = True
        except urllib.error.HTTPError as e:
            rec.update(ok=False, status=e.code, error=str(e))
        except Exception as e:  # noqa: BLE001 - every failure is a data point
            rec.update(ok=False, status=0, error=str(e)[:200])
        rec["ms"] = int((time.time() - t0) * 1000)
        print(json.dumps(rec), flush=True)

    end = time.time() + a.duration
    threads = []
    while time.time() < end:
        start = time.time()
        for name, url in rng.sample(targets, min(a.active, len(targets))):
            t = threading.Thread(target=one, args=(name, url), daemon=True)
            t.start()
            threads.append(t)
        time.sleep(max(0.0, a.interval - (time.time() - start)))
    for t in threads:
        t.join(a.timeout)


if __name__ == "__main__":
    main()
