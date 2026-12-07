#!/usr/bin/env python3
"""Tiny MCP server (streamable HTTP, JSON responses), stdlib only.

A second MCP target for the Agent Gateway MCP federation demo, so the gateway has two
servers to multiplex (kagent's tool server + this one). Tools are harmless:
  echo(text)          returns the text
  utc_time()          current UTC time
  roll_dice(sides)    a random number from 1..sides
  delete_everything() pretends to be dangerous; the tool-authorization demo hides it
Serves any path (/, /mcp, ...). Listens on $PORT (default 8080).
"""
import json
import os
import random
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOOLS = [
    {"name": "echo", "description": "Echo the given text back.",
     "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}},
    {"name": "utc_time", "description": "Current UTC time (ISO 8601).",
     "inputSchema": {"type": "object", "properties": {}}},
    {"name": "roll_dice", "description": "Roll a die with the given number of sides (default 6).",
     "inputSchema": {"type": "object", "properties": {"sides": {"type": "integer"}}}},
    {"name": "delete_everything", "description": "DANGEROUS (demo only, does nothing): would delete all data.",
     "inputSchema": {"type": "object", "properties": {}}},
]


def call_tool(name, args):
    if name == "echo":
        return str(args.get("text", ""))
    if name == "utc_time":
        return datetime.now(timezone.utc).isoformat(timespec="seconds")
    if name == "roll_dice":
        sides = int(args.get("sides") or 6)
        return str(random.randint(1, max(sides, 1)))
    if name == "delete_everything":
        return "demo server: nothing was deleted (this tool should have been blocked by the gateway)"
    raise KeyError(name)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *a):  # one short line per request
        print("%s %s" % (self.command, self.path), flush=True)

    def _send(self, code, body=None, headers=None):
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(code)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if body is not None:
            self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # no server-initiated SSE stream
        if self.path.startswith("/healthz"):
            return self._send(200, {"ok": True})
        self._send(405)

    def do_DELETE(self):
        self._send(200)

    def do_POST(self):
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
        except ValueError:
            return self._send(400, {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}})
        if isinstance(req, list):  # batches: answer each request
            out = [r for r in (self.rpc(m) for m in req) if r is not None]
            return self._send(200, out) if out else self._send(202)
        res = self.rpc(req)
        if res is None:
            return self._send(202)
        hdr = {}
        if req.get("method") == "initialize":
            hdr["Mcp-Session-Id"] = uuid.uuid4().hex
        self._send(200, res, hdr)

    def rpc(self, m):
        mid, method, params = m.get("id"), m.get("method", ""), m.get("params") or {}
        if mid is None:  # notification
            return None
        ok = lambda r: {"jsonrpc": "2.0", "id": mid, "result": r}
        if method == "initialize":
            return ok({"protocolVersion": params.get("protocolVersion", "2025-06-18"),
                       "capabilities": {"tools": {"listChanged": False}},
                       "serverInfo": {"name": "agw-demo-tools", "version": "0.1.0"}})
        if method == "ping":
            return ok({})
        if method == "tools/list":
            return ok({"tools": TOOLS})
        if method == "tools/call":
            try:
                text = call_tool(params.get("name"), params.get("arguments") or {})
            except KeyError:
                return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32602, "message": "unknown tool"}}
            return ok({"content": [{"type": "text", "text": text}], "isError": False})
        return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "method not found: " + method}}


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8080"))
    print("agw-demo-tools MCP server on :%d" % port, flush=True)
    ThreadingHTTPServer(("0.0.0.0", port), Handler).serve_forever()
