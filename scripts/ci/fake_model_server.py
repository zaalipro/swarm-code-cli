# scripts/ci/fake_model_server.py
"""pass 89a: a loopback OpenAI-compatible model for the serve smokes (stdlib only).

    python3 -I scripts/ci/fake_model_server.py PORT_FILE [RELEASE_FILE]

Every POST .../chat/completions gets one streamed "smoke-ok" reply and
GET .../models one model; the chosen port is written to PORT_FILE. With
RELEASE_FILE, a request whose body holds the word "hold-the-turn" is a held
turn (T20's TUI smoke): the server writes PORT_FILE + ".held", waits until
RELEASE_FILE exists (at most 300 s), then answers "held-ok". It never
connects anywhere.
"""
import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT_FILE = sys.argv[1]
RELEASE_FILE = sys.argv[2] if len(sys.argv) > 2 else None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, status, content_type, body):
        self.send_response(status)
        self.send_header("content-type", content_type)
        self.send_header("content-length", str(len(body)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        body = json.dumps({"object": "list", "data": [{"id": "smoke", "object": "model"}]})
        self._send(200, "application/json", body.encode())

    def _held(self):
        with open(PORT_FILE + ".held", "w") as marker:
            marker.write("held\n")
        deadline = time.monotonic() + 300
        while not os.path.exists(RELEASE_FILE) and time.monotonic() < deadline:
            time.sleep(0.1)

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        request = self.rfile.read(length)
        word = "smoke-ok"
        if RELEASE_FILE and b"hold-the-turn" in request:
            self._held()
            word = "held-ok"
        chunks = [
            {"choices": [{"index": 0, "delta": {"role": "assistant", "content": word},
                          "finish_reason": None}]},
            {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}],
             "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}},
        ]
        events = b"".join(b"data: " + json.dumps(c).encode() + b"\n\n" for c in chunks)
        self._send(200, "text/event-stream", events + b"data: [DONE]\n\n")


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    with open(PORT_FILE, "w") as port_file:
        port_file.write(str(server.server_address[1]))
    server.serve_forever()


if __name__ == "__main__":
    main()
