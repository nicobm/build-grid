#!/usr/bin/env python3
"""Small HTTP front-end for recomp-farm.sh (run it on the master host).

Why: an agent sandboxed as a Flatpak cannot run `podman`/`recomp-farm.sh`
on the host.  This daemon runs *on the host* and exposes only the safe
subset of the CLI over loopback/LAN:

  GET  /health
  GET  /status              -> ./recomp-farm.sh status
  GET  /scan                -> ./recomp-farm.sh scan
  GET  /env                 -> ./recomp-farm.sh env
  GET  /logs?lines=200      -> ./recomp-farm.sh logs 200
  POST /run                 -> ./recomp-farm.sh run ...
  POST /build               -> ./recomp-farm.sh build ...
  POST /sync                -> ./recomp-farm.sh sync --sync-tar ...

There is deliberately no endpoint for up/down/secret/join.

Auth: Authorization: Bearer <token> (or X-Farm-Token).  The token defaults
to the farm's shared secret, so an agent that can read
$VOLUME/_data/.config/secret already has the same power as the master.

POST bodies are JSON:

  {"cmd": "make -j{total_slots}", "timeout": 900, "hosts": "fedora",
   "local": false, "quiet": false, "cwd": "/workspace/jobs/<sha>",
   "sync_name": "kit", "sync_tar_b64": "<base64 of tar.gz>"}

or a raw tar (Content-Type: application/gzip) with the fields in the query
string (/run?cmd=...&timeout=...&name=kit).  A raw body avoids base64 for
large kits.  Responses are text/plain; the process exit code is in the
X-Exit-Code header (and X-Kit-Sha for /sync).

The daemon is a convenience, not a sandbox: the token is as powerful as
running the CLI.  Bind to 127.0.0.1 unless you really trust the LAN.
"""
import argparse
import base64
import binascii
import hmac
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

VERSION = "3.0.0"
MAX_BODY = 512 * 1024 * 1024  # 512 MiB, enough for a big kit


def log(msg):
    sys.stderr.write("[farmd] %s\n" % msg)
    sys.stderr.flush()


def resolve_token(args):
    if args.token:
        return args.token.strip()
    if args.token_file:
        with open(args.token_file, encoding="utf-8") as fh:
            tok = fh.read().strip()
        if tok:
            return tok
        sys.exit("farmd: empty token file: %s" % args.token_file)
    env = os.environ.get("TD_SERVE_TOKEN", "").strip()
    if env:
        return env
    data_home = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
    volume = os.environ.get("TD_VOLUME", "recomp-farm-workspace")
    candidates = [
        os.path.join(
            data_home, "containers", "storage", "volumes",
            volume, "_data", ".config", "secret"),
        os.path.expanduser(
            "~/.local/share/containers/storage/volumes/%s/_data/.config/secret" % volume),
    ]
    for path in candidates:
        try:
            with open(path, encoding="utf-8") as fh:
                tok = fh.read().strip()
        except OSError:
            continue
        if tok:
            return tok
    sys.exit(
        "farmd: no token. Pass --token/--token-file, set TD_SERVE_TOKEN, "
        "or start the farm so the volume secret exists."
    )


class State:
    script = ""
    repo = ""
    token = ""
    max_timeout = 7200


def parse_bool(value):
    if isinstance(value, bool):
        return value
    if value is None:
        return False
    return str(value).lower() in ("1", "true", "yes", "on")


def run_script(argv, timeout):
    env = dict(os.environ)
    # Keep the CLI quiet on stderr? No: its [farm] lines are useful.
    started = time.time()
    try:
        proc = subprocess.run(
            [State.script] + argv,
            cwd=State.repo,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=timeout,
            env=env,
        )
        rc = proc.returncode
        out = proc.stdout + proc.stderr
    except subprocess.TimeoutExpired as exc:
        rc = 124
        out = (exc.stdout or "") + (exc.stderr or "")
        out += "\nfarmd: timeout after %s s\n" % timeout
    except OSError as exc:
        rc = 127
        out = "farmd: cannot run %s: %s\n" % (State.script, exc)
    log("%s rc=%s %.2fs" % (" ".join(argv), rc, time.time() - started))
    return rc, out


def kit_sha_from_output(out):
    for line in reversed(out.splitlines()):
        line = line.strip()
        if len(line) == 64 and all(c in "0123456789abcdef" for c in line):
            return line
    return ""


class Handler(BaseHTTPRequestHandler):
    server_version = "farmd/" + VERSION
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # noqa: A003 - http.server API
        log("%s %s" % (self.address_string(), fmt % args))

    def _send(self, code, body, extra=None):
        data = body.encode("utf-8", "replace") if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        try:
            self.wfile.write(data)
        except BrokenPipeError:
            pass

    def _authorized(self):
        if self.path.split("?", 1)[0] == "/health":
            return True
        header = self.headers.get("Authorization", "")
        token = header[7:] if header.startswith("Bearer ") else ""
        if not token:
            token = self.headers.get("X-Farm-Token", "")
        return bool(token) and hmac.compare_digest(token, State.token)

    def _json_body(self, raw):
        if not raw:
            return None
        try:
            return json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            self._send(400, "farmd: bad JSON: %s\n" % exc)
            return None

    def _read_body(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self._send(400, "farmd: bad Content-Length\n")
            return None
        if length < 0 or length > MAX_BODY:
            self._send(413, "farmd: body too large (max %d bytes)\n" % MAX_BODY)
            return None
        return self.rfile.read(length) if length else b""

    def do_GET(self):  # noqa: N802 - http.server API
        if not self._authorized():
            self._send(401, "farmd: unauthorized\n")
            return
        parsed = urlparse(self.path)
        qs = parse_qs(parsed.query)
        path = parsed.path

        if path == "/health":
            self._send(200, json.dumps({"ok": True, "version": VERSION}) + "\n")
            return
        if path in ("/status", "/scan", "/env"):
            rc, out = run_script([path[1:]], State.max_timeout)
            self._send(200, out, {"X-Exit-Code": str(rc)})
            return
        if path == "/logs":
            try:
                lines = int(qs.get("lines", ["200"])[0])
            except ValueError:
                self._send(400, "farmd: lines must be an integer\n")
                return
            lines = max(1, min(lines, 10000))
            rc, out = run_script(["logs", str(lines)], State.max_timeout)
            self._send(200, out, {"X-Exit-Code": str(rc)})
            return
        if path == "/":
            self._send(200, (
                "recomp-farm serve %s\n\n"
                "GET  /health /status /scan /env /logs?lines=N\n"
                "POST /run /build /sync  (JSON or raw tar + query)\n" % VERSION
            ))
            return
        self._send(404, "farmd: not found\n")

    def do_POST(self):  # noqa: N802 - http.server API
        if not self._authorized():
            self._send(401, "farmd: unauthorized\n")
            return
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)
        if path not in ("/run", "/build", "/sync"):
            self._send(404, "farmd: not found\n")
            return

        raw = self._read_body()
        if raw is None:
            return
        ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
        body = {}
        tar_bytes = b""
        if ctype == "application/json":
            body = self._json_body(raw)
            if body is None:
                if not raw:
                    self._send(400, "farmd: empty JSON body\n")
                return
            if not isinstance(body, dict):
                self._send(400, "farmd: JSON body must be an object\n")
                return
        else:
            tar_bytes = raw

        def param(name, default=None):
            if name in body:
                return body[name]
            values = qs.get(name)
            return values[0] if values else default

        try:
            timeout = int(param("timeout", 900))
        except (TypeError, ValueError):
            self._send(400, "farmd: timeout must be an integer\n")
            return
        if timeout < 1 or timeout > State.max_timeout:
            self._send(400, "farmd: timeout must be 1..%d\n" % State.max_timeout)
            return

        hosts = str(param("hosts", "") or "")
        cwd = str(param("cwd", "") or "")
        kit = str(param("kit", "") or "").lower()
        name = str(param("name", "") or param("sync_name", "") or "kit")
        quiet = parse_bool(param("quiet", False))
        local = parse_bool(param("local", False))

        if path == "/sync":
            # /sync has no cmd.
            if not tar_bytes and body.get("sync_tar_b64"):
                try:
                    tar_bytes = base64.b64decode(body["sync_tar_b64"], validate=True)
                except (binascii.Error, ValueError, TypeError) as exc:
                    self._send(400, "farmd: bad sync_tar_b64: %s\n" % exc)
                    return
            if not tar_bytes:
                self._send(400, "farmd: /sync needs a tar body or sync_tar_b64\n")
                return
        else:
            cmd = param("cmd", "")
            if not isinstance(cmd, str) or not cmd.strip():
                self._send(400, "farmd: cmd is required\n")
                return
            if not tar_bytes and body.get("sync_tar_b64"):
                try:
                    tar_bytes = base64.b64decode(body["sync_tar_b64"], validate=True)
                except (binascii.Error, ValueError, TypeError) as exc:
                    self._send(400, "farmd: bad sync_tar_b64: %s\n" % exc)
                    return

        tmp_tar = ""
        try:
            argv = []
            if path == "/sync":
                argv.append("sync")
            else:
                argv.append(path[1:])
                if local:
                    argv.append("--local")
                if cwd:
                    argv += ["--cwd", cwd]
                if kit:
                    if path != "/run":
                        self._send(400, "farmd: --kit is only valid for /run\n")
                        return
                    if tar_bytes or body.get("sync_tar_b64"):
                        self._send(400, "farmd: use kit or sync_tar, not both\n")
                        return
                    if len(kit) != 64 or any(c not in "0123456789abcdef" for c in kit):
                        self._send(400, "farmd: kit must be a sha256\n")
                        return
                    argv += ["--kit", kit]
            if hosts:
                argv += ["--hosts", hosts]
            if quiet:
                argv.append("--quiet")
            argv += ["--timeout", str(timeout)]

            if tar_bytes:
                fd, tmp_tar = tempfile.mkstemp(prefix="farmd-sync.", suffix=".tar.gz")
                with os.fdopen(fd, "wb") as fh:
                    fh.write(tar_bytes)
                argv += ["--sync-tar", tmp_tar, "--sync-name", name]
            elif path == "/sync":
                self._send(400, "farmd: /sync needs a tar\n")
                return
            elif path == "/build":
                # Do NOT tar the daemon's cwd by accident.
                argv.append("--no-sync")

            if path != "/sync":
                argv += ["--", cmd]

            rc, out = run_script(argv, timeout + 120)
            extra = {"X-Exit-Code": str(rc)}
            if path == "/sync":
                sha = kit_sha_from_output(out)
                if sha:
                    extra["X-Kit-Sha"] = sha
            self._send(200, out, extra)
        finally:
            if tmp_tar:
                try:
                    os.unlink(tmp_tar)
                except OSError:
                    pass


def parse_listen(value):
    try:
        if ":" not in value:
            return "127.0.0.1", int(value)
        host, port = value.rsplit(":", 1)
        return host or "127.0.0.1", int(port)
    except ValueError:
        sys.exit("farmd: bad --listen '%s' (use HOST:PORT)" % value)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--script", default=os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "recomp-farm.sh"))
    parser.add_argument("--listen", default="127.0.0.1:47825")
    parser.add_argument("--token")
    parser.add_argument("--token-file")
    parser.add_argument("--max-timeout", type=int, default=7200)
    args = parser.parse_args()

    State.script = os.path.abspath(args.script)
    State.repo = os.path.dirname(State.script)
    State.max_timeout = max(1, args.max_timeout)
    State.token = resolve_token(args)
    if not os.path.isfile(State.script):
        sys.exit("farmd: script not found: %s" % State.script)
    if not os.access(State.script, os.X_OK):
        sys.exit("farmd: script is not executable: %s" % State.script)
    if not shutil.which("podman"):
        log("warning: podman is not in PATH; /status and /run will fail")
    host, port = parse_listen(args.listen)
    if host not in ("127.0.0.1", "::1", "localhost"):
        log("warning: listening on %s; the token travels in plaintext" % host)
    srv = ThreadingHTTPServer((host, port), Handler)
    log("listening on http://%s:%d (script %s)" % (host, port, State.script))
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
