#!/usr/bin/env python3
"""Minimal fake slave for smoke-testing master.sh without podman.

It speaks just enough of the TD1 protocol:

  TD1 PING <nonce>                     -> TD1 PONG <host> <slots> <port> <ver> <user>
  TD1 JOB <nonce> <ts> <auth> <id> <tmo> <b64cwd> <cmdlen> <syncsize> <hash>
                                       -> TD1 OK <nonce> <ts> <auth>
                                          <command output>
                                          TD1 DONE <nonce> <rc>

Usage:
  python3 tests/fake-slave.py 47924 [--host fakeslave] [--slots 8]

Then, in another shell:
  TD_NO_CONTAINER=1 TD_CONFIG_DIR=/tmp/tdcfg \
      TD_SLAVES=127.0.0.1:47924 TD_PORT=47924 ./master.sh status
"""
import base64
import os
import socket
import subprocess
import sys
import threading

HOST = "fakeslave"
SLOTS = 8
VERSION = "2.0.0"
USER = "fakeuser"


def handle(conn, port):
    try:
        conn.settimeout(30)
        data = b""
        while b"\n" not in data:
            chunk = conn.recv(4096)
            if not chunk:
                return
            data += chunk
        line, _, rest = data.partition(b"\n")
        text = line.decode("utf-8", "replace").strip()

        if text.startswith("TD1 PING "):
            conn.sendall(
                ("TD1 PONG %s %s %s %s %s\n" % (HOST, SLOTS, port, VERSION, USER)).encode()
            )
            return

        if not text.startswith("TD1 JOB "):
            conn.sendall(b"TD1 ERR bad request\n")
            return

        parts = text.split(" ")
        # TD1 JOB nonce ts auth id tmo b64cwd cmdlen syncsize hash
        nonce, _ts, _auth, _id, tmo, _b64cwd, cmdlen, syncsize = (
            parts[2], parts[3], parts[4], parts[5], parts[6],
            parts[7], parts[8], parts[9],
        )
        cmdlen = int(cmdlen)
        syncsize = int(syncsize)

        buf = rest
        while len(buf) < cmdlen + syncsize:
            chunk = conn.recv(4096)
            if not chunk:
                break
            buf += chunk
        cmd = buf[:cmdlen].decode("utf-8", "replace")

        conn.sendall(("TD1 OK %s 0 0\n" % nonce).encode())

        try:
            proc = subprocess.run(
                ["/bin/sh", "-c", cmd],
                capture_output=True,
                timeout=max(1, int(tmo)),
            )
            out = proc.stdout + proc.stderr
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            out = b""
            rc = 124

        conn.sendall(out)
        conn.sendall(("TD1 DONE %s %s\n" % (nonce, rc)).encode())
    except Exception as exc:  # noqa: BLE001 - a fake, keep it simple
        try:
            conn.sendall(("TD1 ERR %s\n" % exc).encode())
        except OSError:
            pass
    finally:
        conn.close()


def main():
    global HOST, SLOTS, USER
    args = sys.argv[1:]
    port = 47924
    if args and args[0].isdigit():
        port = int(args.pop(0))
    while args:
        flag = args.pop(0)
        if flag == "--host" and args:
            HOST = args.pop(0)
        elif flag == "--slots" and args:
            SLOTS = int(args.pop(0))
        elif flag == "--user" and args:
            USER = args.pop(0)
        else:
            sys.exit("unknown argument: %s" % flag)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", port))
    srv.listen(16)
    sys.stderr.write("fake-slave listening on 0.0.0.0:%d\n" % port)
    sys.stderr.flush()
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn, port), daemon=True).start()


if __name__ == "__main__":
    main()
