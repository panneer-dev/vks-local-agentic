#!/usr/bin/env python3
"""TLS passthrough relay on the Mac for hosted model APIs (nodes without internet).

The cluster's nodes can't reach the internet, the Mac can. The installer points chosen
API hostnames (api.anthropic.com, api.openai.com, ...) at the Mac in CoreDNS, so Agent
Gateway's upstream TLS connections land here. This reads the TLS ClientHello's SNI, checks
it against the allow list, connects to that host:443 from the Mac and relays bytes both
ways. TLS stays end to end (gateway <-> provider); this never sees keys or prompts.

Standard library only. Usage:
  llm_egress.py --listen 192.168.64.1:443 --allow api.anthropic.com --allow api.openai.com
"""
import argparse
import ipaddress
import socket
import struct
import sys
import threading


def log(msg):
    print(f"llm-egress: {msg}", file=sys.stderr, flush=True)


def read_client_hello(conn):
    """Read one TLS record (the ClientHello); return (raw bytes, SNI or None)."""
    head = b""
    while len(head) < 5:
        chunk = conn.recv(5 - len(head))
        if not chunk:
            return head, None
        head += chunk
    if head[0] != 0x16:            # not a TLS handshake
        return head, None
    length = struct.unpack("!H", head[3:5])[0]
    body = b""
    while len(body) < length:
        chunk = conn.recv(length - len(body))
        if not chunk:
            break
        body += chunk
    return head + body, parse_sni(body)


def parse_sni(b):
    try:
        if b[0] != 0x01:           # ClientHello
            return None
        p = 4 + 2 + 32             # handshake header, version, random
        p += 1 + b[p]              # session id
        p += 2 + struct.unpack("!H", b[p:p + 2])[0]   # cipher suites
        p += 1 + b[p]              # compression methods
        end = p + 2 + struct.unpack("!H", b[p:p + 2])[0]
        p += 2
        while p + 4 <= end:
            etype, elen = struct.unpack("!HH", b[p:p + 4])
            p += 4
            if etype == 0:         # server_name
                q = p + 2
                while q + 3 <= p + elen:
                    ntype, nlen = b[q], struct.unpack("!H", b[q + 1:q + 3])[0]
                    if ntype == 0:
                        return b[q + 3:q + 3 + nlen].decode("ascii", "replace").lower()
                    q += 3 + nlen
            p += elen
    except (IndexError, struct.error):
        pass
    return None


def pipe(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def handle(conn, peer, allow, nets):
    if nets and not any(ipaddress.ip_address(peer[0]) in n for n in nets):
        log(f"{peer[0]}: refused (not from the cluster network)")
        conn.close()
        return
    try:
        conn.settimeout(15)
        hello, sni = read_client_hello(conn)
        if not sni or sni not in allow:
            log(f"{peer[0]}: refused (SNI {sni!r} not allowed)")
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            conn.close()
            return
        up = socket.create_connection((sni, 443), timeout=15)
        conn.settimeout(None)
        up.settimeout(None)
        up.sendall(hello)
        log(f"{peer[0]} -> {sni}:443")
        threading.Thread(target=pipe, args=(up, conn), daemon=True).start()
        pipe(conn, up)
    except OSError as e:
        log(f"{peer[0]}: {e}")
        conn.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--listen", required=True, help="address:port to listen on (the Mac's vmnet IP)")
    ap.add_argument("--allow", action="append", default=[], help="hostname allowed as SNI (repeatable)")
    a = ap.parse_args()
    host, port = a.listen.rsplit(":", 1)
    allow = {h.lower() for h in a.allow}
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    nets = []
    try:
        srv.bind((host, int(port)))
    except PermissionError:
        # macOS lets a normal user bind ports below 1024 only on the wildcard address.
        # Listen there, but answer only the cluster network (host's /24) and loopback.
        srv.bind(("0.0.0.0", int(port)))
        nets = [ipaddress.ip_network(f"{host}/24", strict=False), ipaddress.ip_network("127.0.0.0/8")]
        log(f"no permission to bind {host}:{port}; listening on 0.0.0.0:{port}, "
            f"accepting only {', '.join(map(str, nets))}")
    srv.listen(128)
    log(f"listening on {a.listen}; allowed: {', '.join(sorted(allow)) or '(none)'}")
    while True:
        c, peer = srv.accept()
        threading.Thread(target=handle, args=(c, peer, allow, nets), daemon=True).start()


if __name__ == "__main__":
    main()
