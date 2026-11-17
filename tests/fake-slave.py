#!/usr/bin/env python3
"""Fake TD1 v3 worker: test recomp-farm without podman or extra machines.

It implements the wire protocol of `handle_worker` (PING, ENROLL, HAVE, JOB),
verifies the HMAC, honors `--sync` tars, cached kits and `{dir}`, and returns
the job output.  The master side can be tested directly with `--internal`:

  mkdir -p /tmp/td/{cfg,work}
  openssl rand -hex 32 > /tmp/td/cfg/secret
  python3 tests/fake-slave.py 47924 \
      --secret-file /tmp/td/cfg/secret --workdir /tmp/td/work &
  TD_CONFIG_DIR=/tmp/td/cfg TD_SECRET_FILE=/tmp/td/cfg/secret \
  TD_WORKDIR=/tmp/td/work TD_SLAVES=127.0.0.1:47924 TD_PORT=47924 \
      bash recomp-farm.sh --internal run --timeout 10 -- 'echo hello; pwd'

Usage:
  python3 tests/fake-slave.py [PORT] [--host H] [--slots N] [--user U]
                              [--secret-file FILE] [--workdir DIR]
"""
import argparse
import base64
import hashlib
import hmac
import io
import os
import socket
import subprocess
import sys
import tarfile
import threading
import time

VERSION = "3.0.0"
HOST = "fakeslave"
SLOTS = 8
USER = "fakeuser"
ROLE = "worker"


def hmac_hex(secret, data):
    return hmac.new(secret.encode(), data.encode(), hashlib.sha256).hexdigest()


def read_exact(rfile, n):
    buf = b""
    while len(buf) < n:
        chunk = rfile.read(n - len(buf))
        if not chunk:
            break
        buf += chunk
    return buf


def handle(conn, addr, port, cfg):
    rfile = conn.makefile("rb")
    try:
        conn.settimeout(120)
        line = rfile.readline()
        if not line:
            return
        text = line.decode("utf-8", "replace").rstrip("\n")

        if text.startswith("TD1 PING "):
            conn.sendall(
                ("TD1 PONG %s %s %s %s %s %s\n"
                 % (cfg.host, cfg.slots, port, VERSION, cfg.user, ROLE)).encode()
            )
            return

        if text.startswith("TD1 ENROLL "):
            secret = text[len("TD1 ENROLL "):]
            if cfg.secret and cfg.secret != secret:
                conn.sendall(b"TD1 ERR bad secret\n")
                return
            cfg.secret = secret
            conn.sendall(b"TD1 OK\n")
            return

        if text.startswith("TD1 HAVE "):
            h = text[len("TD1 HAVE "):].split(" ")[0].lower()
            if (len(h) == 64 and all(c in "0123456789abcdef" for c in h)
                    and os.path.isdir(os.path.join(cfg.workdir, "jobs", h))
                    and os.path.exists(os.path.join(cfg.workdir, "jobs", "." + h + ".sha"))):
                conn.sendall(("TD1 HAVE %s\n" % h).encode())
            else:
                conn.sendall(("TD1 NEED %s\n" % h).encode())
            return

        if not text.startswith("TD1 JOB "):
            conn.sendall(b"TD1 ERR bad request\n")
            return

        # TD1 JOB nonce ts auth id tmo b64cwd cmdlen syncsize synchash
        parts = text[len("TD1 JOB "):].split(" ")
        if len(parts) < 9:
            conn.sendall(b"TD1 ERR bad header\n")
            return
        nonce, _ts, auth, job_id, tmo, b64cwd, cmdlen, syncsize, synchash = parts[:9]
        try:
            tmo = max(1, int(tmo))
            cmdlen = int(cmdlen)
            syncsize = int(syncsize)
        except ValueError:
            conn.sendall(b"TD1 ERR bad header\n")
            return

        cmd = read_exact(rfile, cmdlen)
        tar = read_exact(rfile, syncsize) if syncsize > 0 else b""
        if len(cmd) != cmdlen or len(tar) != syncsize:
            conn.sendall(b"TD1 ERR short payload\n")
            return

        if not cfg.secret:
            conn.sendall(b"TD1 NEEDSECRET\n")
            line = rfile.readline()
            if not line.startswith(b"TD1 SECRET "):
                conn.sendall(b"TD1 ERR expected secret\n")
                return
            cfg.secret = line[len(b"TD1 SECRET "):].decode().rstrip("\n")

        data = "\n".join([
            "v1", "job", nonce, _ts, job_id, str(tmo), b64cwd,
            str(cmdlen), str(syncsize), synchash,
        ])
        if auth != hmac_hex(cfg.secret, data):
            conn.sendall(b"TD1 ERR bad auth\n")
            return

        if syncsize > 0:
            have = hashlib.sha256(tar).hexdigest()
            if have != synchash:
                conn.sendall(b"TD1 ERR bad tar\n")
                return
            jobdir = os.path.join(cfg.workdir, "jobs", synchash)
            stamp = os.path.join(cfg.workdir, "jobs", "." + synchash + ".sha")
            os.makedirs(jobdir, exist_ok=True)
            if not os.path.exists(stamp):
                with tarfile.open(fileobj=io.BytesIO(tar), mode="r:*") as tf:
                    try:
                        tf.extractall(jobdir, filter="data")
                    except TypeError:  # Python < 3.12
                        tf.extractall(jobdir)
                with open(stamp, "w", encoding="utf-8") as fh:
                    fh.write(have + "\n")
            rundir = jobdir
        elif synchash:
            # Cached-kit job: no tar, the kit must already be there.
            jobdir = os.path.join(cfg.workdir, "jobs", synchash)
            stamp = os.path.join(cfg.workdir, "jobs", "." + synchash + ".sha")
            if not os.path.isdir(jobdir) or not os.path.exists(stamp):
                conn.sendall(b"TD1 ERR missing kit\n")
                return
            rundir = jobdir
        else:
            jobdir = os.path.join(cfg.workdir, "jobs", job_id)
            os.makedirs(jobdir, exist_ok=True)
            try:
                maybe = base64.b64decode(b64cwd).decode()
            except Exception:  # noqa: BLE001 - a fake, keep it simple
                maybe = ""
            rundir = maybe if maybe and os.path.isdir(maybe) else jobdir

        try:
            cmd = cmd.decode("utf-8", "replace").replace("{dir}", rundir)
        except Exception:  # noqa: BLE001
            conn.sendall(b"TD1 ERR bad command\n")
            return

        ok_auth = hmac_hex(cfg.secret, "v1\nok\n%s\n%s" % (nonce, job_id))
        conn.sendall(("TD1 OK %s %s %s\n" % (nonce, int(time.time()), ok_auth)).encode())

        try:
            proc = subprocess.run(
                ["bash", "-lc", cmd], cwd=rundir,
                capture_output=True, timeout=tmo,
            )
            out, rc = proc.stdout + proc.stderr, proc.returncode
        except subprocess.TimeoutExpired:
            out, rc = b"", 124

        conn.sendall(out)
        conn.sendall(("TD1 DONE %s %s\n" % (nonce, rc)).encode())
    except Exception as exc:  # noqa: BLE001 - a fake, keep it simple
        try:
            conn.sendall(("TD1 ERR %s\n" % exc).encode())
        except OSError:
            pass
    finally:
        try:
            rfile.close()
        except OSError:
            pass
        conn.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("port", nargs="?", type=int, default=47924)
    parser.add_argument("--host", default=HOST)
    parser.add_argument("--slots", type=int, default=SLOTS)
    parser.add_argument("--user", default=USER)
    parser.add_argument("--secret-file")
    parser.add_argument("--workdir", default="/tmp/td-fakework")
    cfg = parser.parse_args()

    secret = ""
    if cfg.secret_file:
        with open(cfg.secret_file, encoding="utf-8") as fh:
            secret = fh.read().strip()
    cfg.secret = secret
    os.makedirs(os.path.join(cfg.workdir, "jobs"), exist_ok=True)

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", cfg.port))
    srv.listen(32)
    sys.stderr.write("fake-slave v%s listening on 0.0.0.0:%d\n" % (VERSION, cfg.port))
    sys.stderr.flush()
    while True:
        conn, addr = srv.accept()
        threading.Thread(
            target=handle, args=(conn, addr, cfg.port, cfg), daemon=True
        ).start()


if __name__ == "__main__":
    main()
