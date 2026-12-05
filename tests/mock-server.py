#!/usr/bin/env python3
"""A stand-in server for the lets-claude tests: /v1/models, /v1/messages
(plain and streamed, enough for `claude -p`) and the two GitHub routes
`lets-claude update` reads. Behaviour comes from files in the state
directory, so a test changes it between requests without a restart:

  models.json   the /v1/models answer (default: one model, 131072 tokens)
  token         when present, the only token accepted (else 401)
  messages      an HTTP status for /v1/messages (default 200)
  script        the file served as main's lets-claude

Usage: mock-server.py <state-dir>   (prints the port it listens on)
"""
import json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = sys.argv[1]
SHA = "abc1234def5678abc1234def5678abc1234def56"


def state(name, default=None):
    p = os.path.join(STATE, name)
    return open(p).read().strip() if os.path.exists(p) else default


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorised(self):
        want = state("token")
        got = self.headers.get("x-api-key") or self.headers.get("authorization", "").replace("Bearer ", "")
        return want is None or got == want

    def do_GET(self):
        if self.path == "/v1/models":
            if not self.authorised():
                return self.send(401, {"error": "bad token"})
            return self.send(200, json.loads(state("models.json", '{"data":[{"id":"m1","max_model_len":131072}]}')))
        if self.path == "/repos/Umutayb/lets-claude/commits/main":
            return self.send(200, {"sha": SHA})
        if self.path == "/Umutayb/lets-claude/%s/lets-claude" % SHA:
            return self.send(200, open(os.path.join(STATE, "script"), "rb").read(), "text/plain")
        self.send(404, {"error": "not found"})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if not self.path.startswith("/v1/messages"):
            return self.send(404, {"error": "not found"})
        if not self.authorised():
            return self.send(401, {"type": "error", "error": {"type": "authentication_error", "message": "bad token"}})
        code = int(state("messages", "200"))
        if code != 200:
            return self.send(code, {"error": {"message": "POST /v1/messages is not supported by the Rust frontend yet. Set VLLM_USE_RUST_FRONTEND=0 to use the Python frontend.", "type": "NotImplementedError"}})
        if self.path.startswith("/v1/messages/count_tokens"):
            return self.send(200, {"input_tokens": 10})
        model, text = body.get("model", "m1"), "pong"
        msg = {"id": "msg_1", "type": "message", "role": "assistant", "model": model, "stop_reason": "end_turn",
               "stop_sequence": None, "usage": {"input_tokens": 10, "output_tokens": 1}}
        if not body.get("stream"):
            return self.send(200, dict(msg, content=[{"type": "text", "text": text}]))
        events = [
            ("message_start", {"type": "message_start", "message": dict(msg, content=[], stop_reason=None)}),
            ("content_block_start", {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}),
            ("content_block_delta", {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}),
            ("content_block_stop", {"type": "content_block_stop", "index": 0}),
            ("message_delta", {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None},
                               "usage": {"output_tokens": 1}}),
            ("message_stop", {"type": "message_stop"}),
        ]
        data = "".join("event: %s\ndata: %s\n\n" % (e, json.dumps(d)) for e, d in events).encode()
        self.send(200, data, "text/event-stream")


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
