#!/usr/bin/env python3
"""Fixture server for the M1 fd-passing tests.

Usage: fixture_server.py SOCKET_PATH RESULT_PATH

Accepts one AF_UNIX stream connection, reads until EOF, and records:
  - the total number of bytes received,
  - the SHA-256 of the byte stream,
  - the number of file descriptors received via SCM_RIGHTS,
  - the content of each received fd (read through a dup).

The result is written as JSON to RESULT_PATH (atomically) after the client
closes the connection.  This server is intentionally dependency-free.
"""

import array
import hashlib
import json
import os
import socket
import sys


def main() -> int:
    if len(sys.argv) != 3:
        print("usage: fixture_server.py SOCKET_PATH RESULT_PATH", file=sys.stderr)
        return 2
    socket_path, result_path = sys.argv[1], sys.argv[2]

    try:
        os.unlink(socket_path)
    except FileNotFoundError:
        pass

    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(socket_path)
    server.listen(1)
    server.settimeout(10.0)

    conn, _ = server.accept()
    conn.settimeout(5.0)

    digest = hashlib.sha256()
    total = 0
    fd_count = 0
    fd_contents = []

    while True:
        try:
            data, ancillary, _flags, _addr = conn.recvmsg(
                65536, socket.CMSG_SPACE(4 * 4096)
            )
        except (socket.timeout, ConnectionResetError):
            break
        if not data:
            break
        digest.update(data)
        total += len(data)
        for level, kind, payload in ancillary:
            if level != socket.SOL_SOCKET or kind != socket.SCM_RIGHTS:
                continue
            fds = array.array("i")
            usable = len(payload) - (len(payload) % fds.itemsize)
            fds.frombytes(payload[:usable])
            for fd in fds:
                fd_count += 1
                try:
                    with os.fdopen(os.dup(fd), "rb") as stream:
                        fd_contents.append(
                            stream.read().decode("latin-1")
                        )
                finally:
                    os.close(fd)

    conn.close()
    server.close()

    result = {
        "bytes": total,
        "sha256": digest.hexdigest(),
        "fd_count": fd_count,
        "fd_contents": fd_contents,
    }
    tmp_path = result_path + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as stream:
        json.dump(result, stream)
    os.replace(tmp_path, result_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
