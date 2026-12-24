#!/usr/bin/env python3
"""Yasaboy HomeCloud — Lightweight Profile Switcher Daemon
Runs on 127.0.0.1:6084, providing the profile switching API to localhost/Nginx.
"""
import http.server
import json
import os
import subprocess
import sys
from urllib.parse import urlparse

HOST = "127.0.0.1"
PORT = 6084
SCRIPT_PATH = "${HOMECLOUD_BIN_DIR:-/usr/local/bin}/homecloud-profile"

class ProfileHandler(http.server.BaseHTTPRequestHandler):
    def _send_json(self, status_code, data):
        body = json.dumps(data).encode("utf-8")
        self.send_response(status_code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _validate_origin(self):
        origin = self.headers.get("Origin") or self.headers.get("Referer") or ""
        allowed = ["192.168.1.", "localhost", "127.0.0.1", "${HOMECLOUD_LAN_HOST}", "${HOMECLOUD_HOSTNAME}"]
        if origin and not any(a in origin for a in allowed):
            self._send_json(403, {"error": "Forbidden Origin"})
            return False
        return True

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/api/profile/status":
            try:
                res = subprocess.run([SCRIPT_PATH, "status-json"], capture_output=True, text=True, timeout=5)
                if res.returncode == 0:
                    data = json.loads(res.stdout.strip())
                    self._send_json(200, data)
                else:
                    self._send_json(500, {"error": res.stderr.strip()})
            except Exception as e:
                self._send_json(500, {"error": str(e)})
        else:
            self._send_json(404, {"error": "Not Found"})

    def do_POST(self):
        if not self._validate_origin():
            return

        parsed = urlparse(self.path)
        action_map = {
            "/api/profile/fhd": "fhd-arm",
            "/api/profile/hd": "revert",
            "/api/profile/confirm": "confirm",
            "/api/profile/revert": "revert"
        }

        cmd_arg = action_map.get(parsed.path)
        if not cmd_arg:
            self._send_json(404, {"error": "Not Found"})
            return

        try:
            res = subprocess.run([SCRIPT_PATH, cmd_arg], capture_output=True, text=True, timeout=10)
            if res.returncode == 0:
                status_res = subprocess.run([SCRIPT_PATH, "status-json"], capture_output=True, text=True, timeout=5)
                data = json.loads(status_res.stdout.strip()) if status_res.returncode == 0 else {"status": "ok"}
                self._send_json(200, data)
            else:
                self._send_json(500, {"error": res.stderr.strip()})
        except Exception as e:
            self._send_json(500, {"error": str(e)})

    def log_message(self, format, *args):
        # Silent logger to stderr
        sys.stderr.write(f"[profile-daemon] {args[0]} - {args[1]}\n")

def run():
    server = http.server.ThreadingHTTPServer((HOST, PORT), ProfileHandler)
    print(f"[profile-daemon] Listening on http://{HOST}:{PORT}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()

if __name__ == "__main__":
    run()
