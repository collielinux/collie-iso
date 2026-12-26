#!/usr/bin/python3
"""Serve a directory over HTTP with range requests, which http.server lacks:
the stand-in for the host a net-install ISO downloads from."""

import http.server
import re
import sys
from pathlib import Path


def handler(directory):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def do_GET(self):
            path = Path(directory) / Path(self.path).name
            wanted = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
            if not path.is_file() or not wanted:
                self.send_error(404 if not path.is_file() else 400)
                return
            first, last = map(int, wanted.groups())
            with path.open("rb") as file:
                file.seek(first)
                data = file.read(last - first + 1)
            self.send_response(206)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *_):
            pass

    return Handler


if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[2])), handler(sys.argv[1])).serve_forever()
