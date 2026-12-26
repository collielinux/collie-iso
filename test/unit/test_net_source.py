#!/usr/bin/env python3
"""collie-net-source: reads across parts, and a server that drops requests."""

import http.server
import importlib.machinery
import importlib.util
import os
import socket
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
MIB = 1 << 20


def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(name, loader))
    write_bytecode, sys.dont_write_bytecode = sys.dont_write_bytecode, True
    try:
        loader.exec_module(module)
    finally:
        sys.dont_write_bytecode = write_bytecode
    return module


net = load("collie_net_source", ROOT / "configs/airootfs/usr/local/bin/collie-net-source")
net_serve = load("net_serve", ROOT / "test/net-serve.py")


class NetSourceTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.data = os.urandom(11 * MIB)
        Path(directory.name, "00").write_bytes(self.data[:5 * MIB])
        Path(directory.name, "01").write_bytes(self.data[5 * MIB:])
        self.parts = [{"name": "00", "size": 5 * MIB}, {"name": "01", "size": 6 * MIB}]
        self.failures = failures = [0]

        class Flaky(net_serve.handler(directory.name)):
            """Fails the first requests, then redirects like a release download."""

            def do_GET(self):
                if failures[0] > 0:
                    failures[0] -= 1
                    self.send_error(503)
                elif not self.path.startswith("/real/"):
                    self.send_response(302)
                    self.send_header("Location", "/real/" + Path(self.path).name)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                else:
                    super().do_GET()

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Flaky)
        server.daemon_threads = True
        server.block_on_close = False
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"

    def test_reads_cross_parts_and_survive_dropped_requests(self):
        self.failures[0] = 3
        remote = net.Remote(self.url, self.parts, retry_seconds=20)
        kernel, server = socket.socketpair()
        self.addCleanup(server.close)
        self.addCleanup(kernel.close)
        threading.Thread(target=net.answer_requests, args=(server, remote), daemon=True).start()
        size = len(self.data)
        for handle, (offset, length) in enumerate([
            (0, 4096),
            (5 * MIB - 4096, 8192),
            (4 * MIB - 4096, 5 * MIB),
            (size - 4096, 4096),
        ]):
            kernel.sendall(net.NBD_REQUEST.pack(net.NBD_REQUEST_MAGIC, 0, net.NBD_CMD_READ, handle, offset, length))
            reply = net.NBD_REPLY.unpack(net.receive(kernel, net.NBD_REPLY.size))
            self.assertEqual(reply, (net.NBD_REPLY_MAGIC, 0, handle))
            self.assertTrue(net.receive(kernel, length) == self.data[offset:offset + length], (offset, length))
        self.assertEqual(self.failures[0], 0)

    def test_missing_part_is_an_error(self):
        remote = net.Remote(self.url, [{"name": "missing", "size": 4096}], retry_seconds=0)
        with self.assertRaisesRegex(OSError, "404"):
            remote.read(0, 4096)


if __name__ == "__main__":
    unittest.main()
