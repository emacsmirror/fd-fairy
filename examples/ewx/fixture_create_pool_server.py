#!/usr/bin/env python3
"""Fixture Wayland server for the fd-passing proof of concept.

Usage: fixture_create_pool_server.py SOCKET_PATH RESULT_PATH

The client is expected to send one `wl_shm.create_pool` request.  The server
records the header, the pool id/size, and the received descriptor's contents.
"""

import array
import hashlib
import json
import os
import socket
import struct
import sys


def main() -> int:
    if len(sys.argv) != 3:
        print(
            "usage: fixture_create_pool_server.py SOCKET_PATH RESULT_PATH",
            file=sys.stderr,
        )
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

    data = bytearray()
    fds = []
    message_length = None
    while True:
        try:
            chunk, ancillary, _flags, _addr = conn.recvmsg(
                65536, socket.CMSG_SPACE(4 * 16)
            )
        except (socket.timeout, ConnectionResetError):
            break
        if not chunk:
            break
        data.extend(chunk)
        for level, kind, payload in ancillary:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                received = array.array("i")
                usable = len(payload) - (len(payload) % received.itemsize)
                received.frombytes(payload[:usable])
                fds.extend(received)
        if len(data) >= 8:
            _object_id, _opcode, size = struct.unpack_from("<IHH", data, 0)
            message_length = size
            if len(data) >= size:
                break

    conn.close()
    server.close()

    object_id, opcode, size = struct.unpack_from("<IHH", data, 0)
    pool_id, pool_size = struct.unpack_from("<II", data, 8)
    fd_contents = []
    for fd in fds:
        try:
            with os.fdopen(os.dup(fd), "rb") as stream:
                fd_contents.append(stream.read().decode("latin-1"))
        finally:
            os.close(fd)

    result = {
        "object_id": object_id,
        "opcode": opcode,
        "size": size,
        "message_length": message_length,
        "data_len": len(data),
        "data_sha256": hashlib.sha256(bytes(data)).hexdigest(),
        "pool_id": pool_id,
        "pool_size": pool_size,
        "fd_count": len(fds),
        "fd_contents": fd_contents,
    }
    temporary = result_path + ".tmp"
    with open(temporary, "w", encoding="utf-8") as stream:
        json.dump(result, stream)
    os.replace(temporary, result_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
