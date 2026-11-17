#!/usr/bin/env python3
"""Minimal socat stand-in used by the test suite.

Only implements the address forms toolbox-distcc uses:

  socat -T N UDP4-RECVFROM:PORT,broadcast,fork,reuseaddr SYSTEM:CMD
  socat TCP4-LISTEN:PORT,fork,reuseaddr,keepalive SYSTEM:CMD
  socat -T N - UDP4-DATAGRAM:ADDR:PORT,broadcast

It is NOT a general socat replacement; it exists so the protocol can be
tested on machines without socat installed.
"""
import os
import select
import socket
import sys
import tempfile
import time


def split_addr(spec):
    parts = spec.split(",")
    head = parts[0]
    kind, _, rest = head.partition(":")
    return kind, rest, parts[1:]


def spawn(cmd, sock):
    pid = os.fork()
    if pid == 0:
        try:
            os.dup2(sock.fileno(), 0)
            os.dup2(sock.fileno(), 1)
            os.closerange(3, 256)
            os.execv("/bin/sh", ["/bin/sh", "-c", cmd])
        finally:
            os._exit(127)
    return pid


def reap():
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return
        if pid == 0:
            return


def tcp_listen(port, cmd):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", port))
    srv.listen(64)
    while True:
        conn, _ = srv.accept()
        spawn(cmd, conn)
        conn.close()
        reap()


def udp_recvfrom(port, cmd):
    srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    srv.bind(("0.0.0.0", port))
    while True:
        data, peer = srv.recvfrom(65535)
        child = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        child.connect(peer)
        fd, path = tempfile.mkstemp()
        os.write(fd, data)
        os.lseek(fd, 0, 0)
        pid = os.fork()
        if pid == 0:
            try:
                os.dup2(fd, 0)
                os.dup2(child.fileno(), 1)
                os.closerange(3, 256)
                os.execv("/bin/sh", ["/bin/sh", "-c", cmd])
            finally:
                os._exit(127)
        os.close(fd)
        os.unlink(path)
        child.close()
        reap()


def udp_datagram(addr, port, timeout):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    s.settimeout(0.2)
    payload = sys.stdin.buffer.read()
    if payload:
        try:
            s.sendto(payload, (addr, port))
        except OSError:
            pass
    deadline = time.time() + timeout
    while time.time() < deadline:
        r, _, _ = select.select([s], [], [], 0.2)
        if r:
            try:
                data, _ = s.recvfrom(65535)
            except OSError:
                break
            sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
            deadline = time.time() + timeout


def main(argv):
    timeout = 0.5
    args = []
    i = 0
    while i < len(argv):
        if argv[i] == "-T":
            timeout = float(argv[i + 1])
            i += 2
            continue
        if argv[i] in ("-u", "-U"):
            i += 1
            continue
        args.append(argv[i])
        i += 1
    if len(args) != 2:
        sys.stderr.write("fake-socat: unsupported args: %r\n" % (argv,))
        return 2
    left, right = args
    if not right.startswith("SYSTEM:"):
        sys.stderr.write("fake-socat: only SYSTEM: is supported\n")
        return 2
    cmd = right[len("SYSTEM:"):]

    kind, rest, _opts = split_addr(left)
    if kind == "TCP4-LISTEN":
        tcp_listen(int(rest), cmd)
    elif kind == "UDP4-RECVFROM":
        udp_recvfrom(int(rest), cmd)
    elif left == "-":
        kind, rest, _ = split_addr(right)
        if kind != "UDP4-DATAGRAM":
            sys.stderr.write("fake-socat: unsupported right side\n")
            return 2
        addr, _, port = rest.rpartition(":")
        udp_datagram(addr, int(port), timeout)
    else:
        sys.stderr.write("fake-socat: unsupported address %r\n" % (left,))
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
