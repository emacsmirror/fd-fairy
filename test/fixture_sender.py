#!/usr/bin/env python3
"""Fixture sender for the M2 asynchronous-receive tests.

Usage: fixture_sender.py SOCKET_PATH MODE [ARG...]

Modes:
  bytes SIZE
      Send SIZE bytes of the repeating pattern i % 251, in uneven chunks.
  fd PATH
      Send b"fd-payload" with PATH's descriptor attached via SCM_RIGHTS.
  text TEXT [DELAY]
      Send TEXT, optionally sleep DELAY seconds, then close.
  chunks TEXT DELAY [TEXT DELAY ...]
      Send each TEXT, sleeping DELAY between sends, then close.
  interleave TAG COUNT DELAY
      Send TAG COUNT times, sleeping DELAY between sends, then close.
  idle [SECONDS]
      Accept and stay silent for SECONDS (default 5), then close.

The server exits quietly if the client closes early (BrokenPipeError).
"""

import array
import os
import socket
import sys
import time


def send_bytes(conn: socket.socket, size: int) -> None:
    chunk_sizes = [1, 3, 4093, 7, 8191, 17, 16381, 5, 65521]
    sent = 0
    index = 0
    while sent < size:
        count = min(chunk_sizes[index % len(chunk_sizes)], size - sent)
        chunk = bytes(((sent + offset) % 251) for offset in range(count))
        conn.sendall(chunk)
        sent += count
        index += 1


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: fixture_sender.py SOCKET_PATH MODE [ARG...]", file=sys.stderr)
        return 2
    socket_path, mode = sys.argv[1], sys.argv[2]
    arguments = sys.argv[3:]

    try:
        os.unlink(socket_path)
    except FileNotFoundError:
        pass

    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(socket_path)
    server.listen(1)
    server.settimeout(10.0)
    conn, _ = server.accept()
    conn.settimeout(10.0)

    try:
        if mode == "bytes":
            send_bytes(conn, int(arguments[0]))
        elif mode == "fd":
            path = arguments[0]
            fd = os.open(path, os.O_RDONLY)
            try:
                fds = array.array("i", [fd])
                conn.sendmsg(
                    [b"fd-payload"],
                    [(socket.SOL_SOCKET, socket.SCM_RIGHTS, fds)],
                )
            finally:
                os.close(fd)
        elif mode == "text":
            conn.sendall(arguments[0].encode("latin-1"))
            time.sleep(float(arguments[1]) if len(arguments) > 1 else 0.0)
        elif mode == "chunks":
            for index in range(0, len(arguments), 2):
                conn.sendall(arguments[index].encode("latin-1"))
                time.sleep(float(arguments[index + 1]))
        elif mode == "interleave":
            tag = arguments[0].encode("latin-1")
            count = int(arguments[1])
            delay = float(arguments[2])
            for _ in range(count):
                conn.sendall(tag)
                time.sleep(delay)
        elif mode == "idle":
            time.sleep(float(arguments[0]) if arguments else 5.0)
        else:
            print(f"unknown mode: {mode}", file=sys.stderr)
            return 2
    except (BrokenPipeError, ConnectionResetError):
        pass
    finally:
        conn.close()
        server.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
