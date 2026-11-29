#!/usr/bin/env python3
"""Tiny stand-in for llama-server's /v1/chat/completions, for deterministic handoff tests.

    fake_llama.py PORT_FILE REPLY_FILE LOG_FILE

Listens on a free localhost port (written to PORT_FILE). Each POST body is appended to LOG_FILE
(one JSON object per line) and answered with the text in REPLY_FILE as the assistant message.
A reply of "SLEEP <seconds>" waits that long first (for timeout tests).
"""
import http.server
import json
import sys
import time

port_file, reply_file, log_file = sys.argv[1], sys.argv[2], sys.argv[3]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(log_file, "ab") as f:
            f.write(body.replace(b"\n", b" ") + b"\n")
        with open(reply_file) as f:
            reply = f.read()
        if reply.startswith("SLEEP "):
            time.sleep(float(reply.split()[1]))
            reply = "Done: late reply"
        # Rough token counts, like llama-server's usage block (4 bytes per token).
        usage = {"prompt_tokens": len(body) // 4, "completion_tokens": len(reply) // 4}
        out = json.dumps({"choices": [{"index": 0, "message": {"role": "assistant", "content": reply}}], "usage": usage}).encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client gave up (timeout or cancel)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(port_file, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
