#!/usr/bin/env python3
"""Copy images byte-for-byte (digests unchanged) into a plain-HTTP registry.

For nodes without internet: Agent Substrate's atelet pulls images itself (not through the
kubelet), so the Mac's shared image store doesn't reach it. This runs on the Mac, which
can reach the public registries, and copies every manifest (index + all platforms) and
blob unchanged into the local registry, so a digest-pinned reference such as
ghcr.io/kagent-dev/kagent/golang-adk@sha256:... resolves at
<registry>/kagent-dev/kagent/golang-adk@sha256:... with the same digest.

Standard library only. Usage:
  image_mirror.py --dest 127.0.0.1:5001 IMAGE [IMAGE...]
Prints "SRC -> DEST" per image on stdout.
"""
import argparse
import hashlib
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

ACCEPT = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])
INDEX_TYPES = ("application/vnd.oci.image.index.v1+json",
               "application/vnd.docker.distribution.manifest.list.v2+json")


def log(msg):
    print(f"image-mirror: {msg}", file=sys.stderr, flush=True)


def parse_ref(ref):
    """-> (registry, repo, tag_or_digest)"""
    name, digest = (ref.split("@", 1) + [None])[:2]
    first = name.split("/", 1)[0]
    if "/" not in name or not ("." in first or ":" in first or first == "localhost"):
        registry, repo = "registry-1.docker.io", name
        if "/" not in repo:
            repo = "library/" + repo
    else:
        registry, repo = name.split("/", 1)
        if registry == "docker.io":
            registry = "registry-1.docker.io"
    tag = None
    m = re.match(r"^(.*):([\w][\w.-]{0,127})$", repo)
    if m:
        repo, tag = m.group(1), m.group(2)
    return registry, repo, digest or tag or "latest"


class Source:
    def __init__(self, registry, repo):
        self.registry, self.repo, self.token = registry, repo, None

    def _req(self, path, accept=None):
        url = f"https://{self.registry}/v2/{self.repo}/{path}"
        for attempt in (0, 1):
            req = urllib.request.Request(url)
            if accept:
                req.add_header("Accept", accept)
            if self.token:
                req.add_header("Authorization", f"Bearer {self.token}")
            try:
                return urllib.request.urlopen(req, timeout=120)
            except urllib.error.HTTPError as e:
                if e.code == 401 and attempt == 0:
                    self._auth(e.headers.get("WWW-Authenticate", ""))
                    continue
                raise

    def _auth(self, challenge):
        params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
        realm = params.pop("realm", None)
        if not realm:
            raise SystemExit(f"image-mirror: {self.registry} wants auth: {challenge}")
        params.setdefault("scope", f"repository:{self.repo}:pull")
        with urllib.request.urlopen(realm + "?" + urllib.parse.urlencode(params), timeout=60) as r:
            body = json.load(r)
        self.token = body.get("token") or body.get("access_token")

    def manifest(self, ref):
        with self._req(f"manifests/{ref}", ACCEPT) as r:
            return r.read(), r.headers.get("Content-Type", "").split(";")[0]

    def blob(self, digest):
        return self._req(f"blobs/{digest}")


# The destination is the local registry (127.0.0.1 or a vmnet IP): never send it through a
# company HTTP(S)_PROXY, which would answer for it or refuse. Sources still use the proxy.
DIRECT = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class Dest:
    def __init__(self, registry, repo):
        self.base, self.repo = f"http://{registry}/v2/{repo}", repo

    def has_blob(self, digest):
        try:
            DIRECT.open(urllib.request.Request(f"{self.base}/blobs/{digest}", method="HEAD"), timeout=30)
            return True
        except urllib.error.HTTPError:
            return False

    def put_blob(self, digest, data):
        with DIRECT.open(urllib.request.Request(f"{self.base}/blobs/uploads/", method="POST", data=b""), timeout=30) as r:
            loc = r.headers["Location"]
        if loc.startswith("/"):
            loc = self.base.split("/v2/")[0] + loc
        loc += ("&" if "?" in loc else "?") + "digest=" + urllib.parse.quote(digest)
        req = urllib.request.Request(loc, method="PUT", data=data)
        req.add_header("Content-Type", "application/octet-stream")
        DIRECT.open(req, timeout=600).close()

    def put_manifest(self, ref, data, media_type):
        req = urllib.request.Request(f"{self.base}/manifests/{ref}", method="PUT", data=data)
        req.add_header("Content-Type", media_type)
        DIRECT.open(req, timeout=60).close()


def copy_manifest(src, dst, ref):
    data, mt = src.manifest(ref)
    digest = "sha256:" + hashlib.sha256(data).hexdigest()
    if ref.startswith("sha256:") and ref != digest:
        raise SystemExit(f"image-mirror: digest mismatch for {src.repo}@{ref}: got {digest}")
    doc = json.loads(data)
    mt = mt or doc.get("mediaType", "")
    if mt in INDEX_TYPES:
        for m in doc.get("manifests", []):
            copy_manifest(src, dst, m["digest"])
    else:
        for b in [doc.get("config")] + doc.get("layers", []):
            if not b or dst.has_blob(b["digest"]):
                continue
            with src.blob(b["digest"]) as r:
                blob = r.read()
            if "sha256:" + hashlib.sha256(blob).hexdigest() != b["digest"]:
                raise SystemExit(f"image-mirror: blob digest mismatch {b['digest']}")
            dst.put_blob(b["digest"], blob)
    dst.put_manifest(digest, data, mt)
    if not ref.startswith("sha256:"):
        dst.put_manifest(ref, data, mt)   # keep the tag too
    return digest


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dest", required=True, help="plain-HTTP registry host:port, e.g. 127.0.0.1:5001")
    ap.add_argument("images", nargs="+")
    a = ap.parse_args()
    rc = 0
    for img in a.images:
        registry, repo, ref = parse_ref(img)
        log(f"copying {img}")
        try:
            digest = copy_manifest(Source(registry, repo), Dest(a.dest, repo), ref)
            print(f"{img} -> {a.dest}/{repo}@{digest}", flush=True)
        except (urllib.error.URLError, OSError, KeyError, ValueError) as e:
            log(f"{img}: {e}")
            rc = 1
    sys.exit(rc)


if __name__ == "__main__":
    main()
