"""A stand-in for the provider that refuses every request, for tests only. Usage: mock_limit_server.py PORT_FILE plan|busy [SECONDS]
plan: refuses the way a used-up 5-hour plan window does, back in SECONDS. busy: an ordinary, temporary 429.
Listens on this Mac only, on a free port it writes to PORT_FILE. It reads no header and stores nothing."""
import http.server, json, sys, time

port_file, mode, reset = sys.argv[1], sys.argv[2], int(time.time()) + int(sys.argv[3] if len(sys.argv) > 3 else 7200)
BODY = json.dumps({"type": "error", "error": {"type": "rate_limit_error", "message": "This request would exceed your account's rate limit. Please try again later."}}).encode()


class Refuse(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("content-length", 0)))
        self.send_response(429)
        self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(BODY))); self.send_header("x-should-retry", "false")
        if mode == "plan":
            for k, v in {"status": "rejected", "reset": reset, "representative-claim": "five_hour", "5h-status": "rejected", "5h-reset": reset,
                         "5h-utilization": "1.0", "overage-status": "rejected", "overage-disabled-reason": "org_level_disabled"}.items():
                self.send_header("anthropic-ratelimit-unified-" + k, str(v))
        self.end_headers(); self.wfile.write(BODY)

    def do_GET(self):
        self.send_response(404); self.send_header("content-length", "0"); self.end_headers()

    def log_message(self, *a): pass


s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Refuse)
open(port_file, "w").write(str(s.server_port))
s.serve_forever()
