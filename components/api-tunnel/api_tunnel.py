#!/usr/bin/env python3
"""Expose a `container cluster` API server on 127.0.0.1 without routing to the node IP.

Corporate VPNs often capture the route to Apple container's vmnet subnet (192.168.64.0/24),
so kubectl can't reach https://<node-ip>:6443. `container exec` reaches the node VM over its
own channel, not over IP routing, so this listens on 127.0.0.1:PORT and, for each
connection, runs `container exec -i NODE <relay>` that connects to the API server from
inside the node (127.0.0.1:6443, which is in the API server certificate's SANs).

Standard library only (macOS python3). Usage:
  api_tunnel.py --node kagent [--port 16443] [--target 127.0.0.1:6443]
"""
import argparse
import socket
import subprocess
import sys
import threading

# Inside the node: socat if it is there, else bash's /dev/tcp.
RELAY = (
    'if command -v socat >/dev/null 2>&1; then exec socat STDIO TCP:{host}:{port}; fi; '
    # Foreground copies API server -> us, so when the API server closes (e.g. it restarts)
    # the relay exits and the client sees EOF instead of hanging on a dead connection.
    # (`<&0` is explicit because a background job in a non-interactive shell gets /dev/null.)
    'exec bash -c \'exec 3<>/dev/tcp/{host}/{port} || exit 1; cat <&0 >&3 & w=$!; cat <&3; kill $w 2>/dev/null\''
)


def pump(src_read, dst_write, on_done):
    try:
        while True:
            data = src_read(65536)
            if not data:
                break
            dst_write(data)
    except (OSError, ValueError):
        pass
    finally:
        on_done()


def handle(conn, node, host, port, container):
    cmd = [container, "exec", "-i", node, "sh", "-c", RELAY.format(host=host, port=port)]
    try:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, bufsize=0)
    except OSError as e:
        print(f"api-tunnel: cannot run {container}: {e}", file=sys.stderr, flush=True)
        conn.close()
        return

    def write_proc(data):
        proc.stdin.write(data)
        proc.stdin.flush()

    def close_proc_in():
        # The client closed: end the relay too (HTTP clients don't half-close), so no
        # `container exec` lingers on an idle API server connection.
        try:
            proc.stdin.close()
        except OSError:
            pass
        threading.Timer(2.0, lambda: proc.poll() is None and proc.kill()).start()

    def close_all():
        try:
            conn.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        conn.close()
        try:
            proc.kill()
        except OSError:
            pass

    t = threading.Thread(target=pump, args=(conn.recv, write_proc, close_proc_in), daemon=True)
    t.start()
    pump(proc.stdout.read, conn.sendall, close_all)
    proc.wait()


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--node", required=True, help="control-plane node (container) name")
    ap.add_argument("--port", type=int, default=16443, help="local port on 127.0.0.1")
    ap.add_argument("--target", default="127.0.0.1:6443", help="API server address inside the node")
    ap.add_argument("--container", default="container", help="path of Apple's container CLI")
    a = ap.parse_args()
    host, port = a.target.rsplit(":", 1)
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", a.port))
    srv.listen(64)
    print(f"api-tunnel: 127.0.0.1:{a.port} -> {a.node} {a.target}", flush=True)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn, a.node, host, port, a.container), daemon=True).start()


if __name__ == "__main__":
    main()
