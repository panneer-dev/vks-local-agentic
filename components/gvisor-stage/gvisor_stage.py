#!/usr/bin/env python3
"""Stage Agent Substrate's gVisor release in the cluster object store (RustFS).

For nodes without internet: atelet downloads gVisor from storage.googleapis.com (the
gs:// URLs in SandboxConfig gvisor-default) and fails offline. Following kagent's
air-gap guide, this downloads the tarball on the Mac, checks its sha256, uploads it to
s3://ate-snapshots/sandbox-assets/gvisor/<path>, and prints a JSON patch that points the
default version's asset at that s3:// URL and disables the other versions (atelet retries
enabled versions forever when offline).

Standard library only. Usage (from install.sh):
  gvisor_stage.py --config sc.json --arch arm64 --cache DIR \
      --endpoint http://127.0.0.1:19000 --access-key K --secret-key S > patch.json
"""
import argparse
import datetime
import hashlib
import hmac
import json
import os
import sys
import urllib.parse
import urllib.request

BUCKET = "ate-snapshots"
PREFIX = "sandbox-assets/gvisor/"


def log(msg):
    print(f"gvisor-stage: {msg}", file=sys.stderr, flush=True)


def https_url(url):
    if url.startswith("gs://"):
        return "https://storage.googleapis.com/" + url[len("gs://"):]
    return url


def object_key(url):
    # gs://gvisor/releases/release/V/aarch64/gvisor.tar.zstd -> sandbox-assets/gvisor/releases/release/V/aarch64/gvisor.tar.zstd
    path = urllib.parse.urlparse(https_url(url)).path.lstrip("/")
    if path.startswith("gvisor/"):
        path = path[len("gvisor/"):]
    return PREFIX + path


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fetch(url, sha, cache):
    os.makedirs(cache, exist_ok=True)
    dst = os.path.join(cache, f"{sha}.tar.zstd")
    if os.path.exists(dst) and sha256_file(dst) == sha:
        log(f"cached {dst}")
        return dst
    src = https_url(url)
    log(f"downloading {src} on the Mac")
    tmp = dst + ".part"
    with urllib.request.urlopen(src, timeout=60) as r, open(tmp, "wb") as f:
        while True:
            b = r.read(1 << 20)
            if not b:
                break
            f.write(b)
    got = sha256_file(tmp)
    if got != sha:
        os.remove(tmp)
        raise SystemExit(f"gvisor-stage: sha256 mismatch for {src}: got {got}, want {sha}")
    os.replace(tmp, dst)
    return dst


def _sign(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def s3_put(endpoint, access, secret, bucket, key, path, sha, region="us-east-1"):
    """Path-style S3 PUT with AWS Signature V4 (RustFS speaks S3)."""
    u = urllib.parse.urlparse(endpoint)
    host = u.netloc
    canon_uri = "/" + bucket + "/" + urllib.parse.quote(key, safe="/-_.~")
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date, day = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")
    headers = {"host": host, "x-amz-content-sha256": sha, "x-amz-date": amz_date}
    signed = ";".join(sorted(headers))
    canon_headers = "".join(f"{k}:{headers[k]}\n" for k in sorted(headers))
    canon_req = "\n".join(["PUT", canon_uri, "", canon_headers, signed, sha])
    scope = f"{day}/{region}/s3/aws4_request"
    to_sign = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope,
                         hashlib.sha256(canon_req.encode()).hexdigest()])
    k = _sign(_sign(_sign(_sign(("AWS4" + secret).encode(), day), region), "s3"), "aws4_request")
    sig = hmac.new(k, to_sign.encode(), hashlib.sha256).hexdigest()
    size = os.path.getsize(path)
    req = urllib.request.Request(f"{u.scheme}://{host}{canon_uri}", method="PUT",
                                 data=open(path, "rb"))
    req.add_header("x-amz-content-sha256", sha)
    req.add_header("x-amz-date", amz_date)
    req.add_header("Content-Length", str(size))
    req.add_header("Authorization",
                   f"AWS4-HMAC-SHA256 Credential={access}/{scope}, SignedHeaders={signed}, Signature={sig}")
    with urllib.request.urlopen(req, timeout=300) as r:
        if r.status not in (200, 201, 204):
            raise SystemExit(f"gvisor-stage: upload failed: HTTP {r.status}")
    log(f"uploaded s3://{bucket}/{key} ({size} bytes)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", required=True, help="SandboxConfig JSON (kubectl get -o json)")
    ap.add_argument("--arch", default="arm64", help="node architecture: arm64 | amd64")
    ap.add_argument("--cache", required=True)
    ap.add_argument("--endpoint", required=True)
    ap.add_argument("--access-key", required=True)
    ap.add_argument("--secret-key", required=True)
    a = ap.parse_args()

    sc = json.load(open(a.config))
    spec = sc["spec"]
    default = spec["defaultVersion"]
    patch = []
    for i, v in enumerate(spec["versions"]):
        if v["name"] != default:
            if v.get("state") != "Disabled":
                op = "replace" if "state" in v else "add"
                patch.append({"op": op, "path": f"/spec/versions/{i}/state", "value": "Disabled"})
            continue
        asset = v.get("assets", {}).get(a.arch, {}).get("gvisor")
        if not asset:
            raise SystemExit(f"gvisor-stage: version {default} has no {a.arch} gvisor asset")
        url, sha = asset["url"], asset["sha256"]
        if url.startswith("s3://"):
            log(f"{default}/{a.arch} already points at {url}")
            continue
        path = fetch(url, sha, a.cache)
        key = object_key(url)
        s3_put(a.endpoint, a.access_key, a.secret_key, BUCKET, key, path, sha)
        patch.append({"op": "replace", "path": f"/spec/versions/{i}/assets/{a.arch}/gvisor/url",
                      "value": f"s3://{BUCKET}/{key}"})
    json.dump(patch, sys.stdout)


if __name__ == "__main__":
    main()
