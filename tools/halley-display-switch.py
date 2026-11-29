#!/usr/bin/env python3
"""Allow an explicitly provisioned Quest to reopen the Halley ScreenCast chooser."""
import argparse
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import re
import secrets
import subprocess
import time


def serve(token, restart, port):
    last_request = float('-inf')

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def setup(self):
            super().setup()
            self.connection.settimeout(3)

        def do_POST(self):
            nonlocal last_request
            if self.path != '/choose-display':
                self.send_error(404)
                return
            authorization = self.headers.get('Authorization', '').encode('utf-8')
            if not secrets.compare_digest(authorization, ('Bearer ' + token).encode()):
                self.send_error(403)
                return
            now = time.monotonic()
            if now - last_request < 12:
                self.send_error(429)
                return
            try:
                restart()
            except (OSError, subprocess.SubprocessError):
                self.send_error(503)
                return
            last_request = now
            self.send_response(202)
            self.send_header('Content-Length', '0')
            self.end_headers()

    with HTTPServer(('127.0.0.1', port), Handler) as server:
        print(f'Nightfall Display Switch ready on loopback port {server.server_port}', flush=True)
        server.serve_forever()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--token-file', type=Path, required=True)
    args = parser.parse_args()
    if args.token_file.stat().st_mode & 0o077:
        parser.error('token file must not be readable by other users')
    token = args.token_file.read_text(encoding='ascii').strip()
    if not re.fullmatch(r'[a-fA-F0-9]{64}', token):
        parser.error('expected a 32-byte hex token')

    def restart():
        subprocess.run(['systemctl', '--user', 'restart', '--no-block', 'nightfall-meteor.service'],
                       check=True, timeout=2, stdout=subprocess.DEVNULL)

    serve(token, restart, 47952)


if __name__ == '__main__':
    main()
