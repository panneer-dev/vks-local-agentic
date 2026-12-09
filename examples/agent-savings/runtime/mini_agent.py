#!/usr/bin/env python3
"""Baseline agent runtime for the "one Deployment per agent" mode.

A deliberately small, dependency-free agent server so the baseline is reproducible:
it speaks the same A2A 1.0 subset the kagent controller serves (JSON-RPC
`SendMessage`, text parts in, a task with a text artifact out), keeps each
conversation in memory like a real agent session, and calls the model only through
Agent Gateway's OpenAI-compatible endpoint (the project rule: in-cluster agents
reach models only via the gateway).

Environment:
  AGENT_NAME          name used in replies and logs
  SYSTEM_PROMPT       system prompt (same text the Substrate agents get)
  MODEL_URL           e.g. http://agentgateway-proxy.agentgateway-system.svc.cluster.local/v1
  MODEL               model name served by the gateway
  MODEL_API_KEY       placeholder key the gateway expects from clients
  BALLAST_MB          extra resident memory to hold, to emulate a heavier agent
                      framework (Python ADK, LangGraph, ...). Default 0 = none.
  PORT                default 8080
  MAX_HISTORY         messages kept per context, default 20

Real agent frameworks use more memory than this server. That is why the benchmark
prices both modes by what they *reserve* (requests), which you set, and shows measured
usage next to it; BALLAST_MB lets you make the measured usage realistic too.
"""
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

NAME = os.environ.get("AGENT_NAME", "agent")
PROMPT = os.environ.get("SYSTEM_PROMPT", "You are a helpful assistant. Keep answers short.")
MODEL_URL = os.environ.get("MODEL_URL", "").rstrip("/")
MODEL = os.environ.get("MODEL", "")
KEY = os.environ.get("MODEL_API_KEY", "via-agentgateway")
MAX_HISTORY = int(os.environ.get("MAX_HISTORY", "20"))
PORT = int(os.environ.get("PORT", "8080"))

# Touch every page so the ballast is really resident, not just reserved address space.
_BALLAST = bytearray(int(os.environ.get("BALLAST_MB", "0") or 0) * 1024 * 1024)
for _i in range(0, len(_BALLAST), 4096):
    _BALLAST[_i] = 1

_sessions = {}
_lock = threading.Lock()
_stats = {"requests": 0, "errors": 0, "started": time.time()}


def chat(context_id, text):
    with _lock:
        history = _sessions.setdefault(context_id, [])
        history.append({"role": "user", "content": text})
        del history[:-MAX_HISTORY]
        messages = [{"role": "system", "content": PROMPT}] + list(history)
    body = json.dumps({"model": MODEL, "messages": messages}).encode()
    req = urllib.request.Request(
        MODEL_URL + "/chat/completions", data=body,
        headers={"Content-Type": "application/json", "Authorization": "Bearer " + KEY})
    with urllib.request.urlopen(req, timeout=300) as resp:
        out = json.load(resp)
    answer = out["choices"][0]["message"].get("content") or ""
    with _lock:
        _sessions[context_id].append({"role": "assistant", "content": answer})
    return answer


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # keep logs to one JSON line per request
        pass

    def _send(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path in ("/healthz", "/readyz"):
            return self._send(200, {"ok": True})
        if self.path == "/.well-known/agent-card.json":
            return self._send(200, {"name": NAME, "description": "agent-savings baseline agent",
                                    "version": "1.0", "capabilities": {}, "skills": []})
        if self.path == "/metrics":
            text = ("# TYPE mini_agent_requests_total counter\nmini_agent_requests_total %d\n"
                    "# TYPE mini_agent_errors_total counter\nmini_agent_errors_total %d\n"
                    "# TYPE mini_agent_sessions gauge\nmini_agent_sessions %d\n"
                    % (_stats["requests"], _stats["errors"], len(_sessions))).encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.send_header("Content-Length", str(len(text)))
            self.end_headers()
            self.wfile.write(text)
            return
        self._send(404, {"error": "not found"})

    def do_POST(self):
        t0 = time.time()
        try:
            n = int(self.headers.get("Content-Length") or 0)
            rpc = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return self._send(400, {"jsonrpc": "2.0", "id": None,
                                    "error": {"code": -32700, "message": "parse error"}})
        rid = rpc.get("id")
        if rpc.get("method") not in ("SendMessage", "message/send"):
            return self._send(200, {"jsonrpc": "2.0", "id": rid,
                                    "error": {"code": -32601, "message": "method not found"}})
        msg = (rpc.get("params") or {}).get("message") or {}
        text = "\n".join(p.get("text", "") for p in msg.get("parts", []) if isinstance(p, dict))
        ctx = msg.get("contextId") or str(uuid.uuid4())
        _stats["requests"] += 1
        try:
            answer = chat(ctx, text)
        except (urllib.error.URLError, OSError, KeyError, ValueError) as e:
            _stats["errors"] += 1
            print(json.dumps({"agent": NAME, "error": str(e)}), flush=True)
            return self._send(200, {"jsonrpc": "2.0", "id": rid,
                                    "error": {"code": -32000, "message": "model call failed: %s" % e}})
        print(json.dumps({"agent": NAME, "ms": int((time.time() - t0) * 1000)}), flush=True)
        self._send(200, {"jsonrpc": "2.0", "id": rid, "result": {"task": {
            "id": str(uuid.uuid4()), "contextId": ctx,
            "status": {"state": "TASK_STATE_COMPLETED"},
            "artifacts": [{"artifactId": str(uuid.uuid4()), "parts": [{"text": answer}]}]}}})


if __name__ == "__main__":
    if not MODEL_URL or not MODEL:
        sys.exit("MODEL_URL and MODEL must be set")
    print(json.dumps({"agent": NAME, "listening": PORT, "ballast_mb": len(_BALLAST) // 1048576}), flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
