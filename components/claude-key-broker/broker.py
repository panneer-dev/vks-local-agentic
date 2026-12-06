#!/usr/bin/env python3
"""claude-key-broker: the only place the Claude credential exists in the cluster.

Agent Gateway's `anthropic` backend points at this service instead of
api.anthropic.com. The broker adds the credential to each request and streams the
response back. The credential lives only in this process's memory: it is never put
in a Kubernetes Secret, an env var, a log line or a response.

Credential sources (BROKER_MODE):
  wif   Workload Identity Federation. Every exchange asks the Kubernetes API for a
        fresh service-account JWT (audience https://api.anthropic.com, so JWT ids are
        never reused) and trades it at /v1/oauth/token for a short-lived
        sk-ant-oat01 token, refreshed REFRESH_BEFORE seconds before it expires.
        No static key exists anywhere: this is real rotation.
  file  A static API key read from KEY_FILE (a tmpfs mount from Vault Agent, the
        Secrets Store CSI driver, ...), re-read when it changes. The key is rotated
        in that store; the broker only picks up the new value (refresh).

Standard library only, so it runs on a stock python image.
"""
import http.client
import http.server
import json
import os
import ssl
import sys
import threading
import time
import urllib.request

MODE = os.environ.get("BROKER_MODE", "wif")
UPSTREAM = os.environ.get("UPSTREAM_HOST", "api.anthropic.com")
PORT = int(os.environ.get("PORT", "8080"))
UPSTREAM_TLS = os.environ.get("UPSTREAM_TLS", "true") == "true"   # false only for tests
UPSTREAM_PORT = int(os.environ.get("UPSTREAM_PORT", "443" if UPSTREAM_TLS else "80"))
REFRESH_BEFORE = int(os.environ.get("REFRESH_BEFORE", "120"))
JWT_TTL = int(os.environ.get("JWT_TTL", "600"))
KEY_FILE = os.environ.get("KEY_FILE", "/var/run/claude-key/api-key")
AUDIENCE = os.environ.get("WIF_AUDIENCE", "https://api.anthropic.com")
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
HOP = {"connection", "keep-alive", "proxy-connection", "transfer-encoding", "te",
       "trailer", "upgrade", "host", "content-length",
       # whatever the gateway sends is replaced by the broker's own credential
       "authorization", "x-api-key"}

_lock = threading.Lock()
_cred = {"header": None, "value": None, "expires": 0.0}


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, file=sys.stderr, flush=True)


def _set(header, value, expires):
    with _lock:
        _cred.update(header=header, value=value, expires=expires)


def credential():
    with _lock:
        if _cred["value"] and time.time() < _cred["expires"]:
            return _cred["header"], _cred["value"]
    return None, None


# ----------------------------- wif ---------------------------------------
def fresh_jwt():
    """TokenRequest for our own service account: a new JWT (new jti) every time."""
    ns = open(f"{SA_DIR}/namespace").read().strip()
    sa = os.environ["SERVICE_ACCOUNT"]
    own = open(f"{SA_DIR}/token").read().strip()
    host = os.environ["KUBERNETES_SERVICE_HOST"]
    port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    body = json.dumps({"apiVersion": "authentication.k8s.io/v1", "kind": "TokenRequest",
                       "spec": {"audiences": [AUDIENCE], "expirationSeconds": JWT_TTL}}).encode()
    req = urllib.request.Request(
        f"https://{host}:{port}/api/v1/namespaces/{ns}/serviceaccounts/{sa}/token",
        data=body, method="POST",
        headers={"Authorization": f"Bearer {own}", "Content-Type": "application/json"})
    ctx = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    with urllib.request.urlopen(req, context=ctx, timeout=15) as r:
        return json.load(r)["status"]["token"]


def exchange():
    payload = {"grant_type": "urn:ietf:params:oauth:grant-type:jwt-bearer",
               "assertion": fresh_jwt(),
               "federation_rule_id": os.environ["ANTHROPIC_FEDERATION_RULE_ID"],
               "organization_id": os.environ["ANTHROPIC_ORGANIZATION_ID"],
               "service_account_id": os.environ["ANTHROPIC_SERVICE_ACCOUNT_ID"]}
    if os.environ.get("ANTHROPIC_WORKSPACE_ID"):
        payload["workspace_id"] = os.environ["ANTHROPIC_WORKSPACE_ID"]
    scheme = "https" if UPSTREAM_TLS else "http"
    req = urllib.request.Request(f"{scheme}://{UPSTREAM}:{UPSTREAM_PORT}/v1/oauth/token",
                                 data=json.dumps(payload).encode(), method="POST",
                                 headers={"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        out = json.load(r)
    ttl = int(out.get("expires_in", 600))
    _set("authorization", "Bearer " + out["access_token"], time.time() + ttl)
    log(f"wif: new access token, valid {ttl}s")
    return ttl


def wif_loop():
    backoff = 5
    while True:
        try:
            ttl = exchange()
            backoff = 5
            time.sleep(max(30, ttl - REFRESH_BEFORE))
        except Exception as e:  # keep serving the cached token until it expires
            log(f"wif: exchange failed ({type(e).__name__}: {getattr(e, 'code', e)}); retry in {backoff}s")
            time.sleep(backoff)
            backoff = min(backoff * 2, 60)


# ----------------------------- file --------------------------------------
def file_loop():
    seen = None
    while True:
        try:
            st = os.stat(KEY_FILE)
            sig = (st.st_mtime_ns, st.st_size, st.st_ino)
            if sig != seen:
                key = open(KEY_FILE).read().strip()
                if key:
                    _set("x-api-key", key, float("inf"))
                    log(f"file: loaded key from {KEY_FILE}")
                seen = sig
        except FileNotFoundError:
            log(f"file: {KEY_FILE} not mounted yet")
        except Exception as e:
            log(f"file: {type(e).__name__}")
        time.sleep(15)


# ----------------------------- proxy -------------------------------------
class Proxy(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # no request logging: headers carry no secret, but keep it quiet
        pass

    def _body(self):
        if self.headers.get("transfer-encoding", "").lower() == "chunked":
            data = b""
            while True:
                size = int(self.rfile.readline().split(b";")[0], 16)
                if size == 0:
                    self.rfile.readline()
                    return data
                data += self.rfile.read(size)
                self.rfile.readline()
        n = int(self.headers.get("content-length") or 0)
        return self.rfile.read(n) if n else None

    def _reply(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _proxy(self):
        if self.path in ("/healthz", "/readyz"):
            h, _ = credential()
            return self._reply(200 if h else 503, {"ready": bool(h), "mode": MODE})
        header, value = credential()
        if not header:
            return self._reply(503, {"type": "error", "error": {
                "type": "api_error", "message": "claude-key-broker has no valid credential yet"}})
        body = self._body()
        hdrs = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        hdrs[header] = value
        if body is not None:
            hdrs["content-length"] = str(len(body))
        cls = http.client.HTTPSConnection if UPSTREAM_TLS else http.client.HTTPConnection
        conn = cls(UPSTREAM, UPSTREAM_PORT, timeout=600)
        try:
            conn.request(self.command, self.path, body=body, headers=hdrs)
            r = conn.getresponse()
            self.send_response(r.status)
            for k, v in r.getheaders():
                if k.lower() not in HOP:
                    self.send_header(k, v)
            self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            while True:  # stream (SSE) without buffering the whole response
                chunk = r.read1(65536)
                if not chunk:
                    break
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
        except Exception as e:
            log(f"upstream error: {type(e).__name__}")
            self.close_connection = True
        finally:
            conn.close()

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = _proxy


def main():
    loop = {"wif": wif_loop, "file": file_loop}.get(MODE)
    if not loop:
        sys.exit(f"BROKER_MODE must be wif or file, not {MODE!r}")
    threading.Thread(target=loop, daemon=True).start()
    log(f"claude-key-broker mode={MODE} upstream={UPSTREAM} port={PORT}")
    http.server.ThreadingHTTPServer(("0.0.0.0", PORT), Proxy).serve_forever()


if __name__ == "__main__":
    main()
