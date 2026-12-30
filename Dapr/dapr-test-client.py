import json
import os
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

DAPR = 'http://127.0.0.1:' + os.environ.get('DAPR_HTTP_PORT', '3500')


def call(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(
        DAPR + path, data=data, method=method, headers={'Content-Type': 'application/json'}
    )
    try:
        with urllib.request.urlopen(request, timeout=10) as response:
            return response.status, response.read().decode()
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode()
    except OSError as error:
        return 0, str(error)


def wait_for_sidecar():
    while call('GET', '/v1.0/healthz/outbound')[0] != 204:
        time.sleep(2)


class Readiness(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200 if self.path == '/ready' else 404)
        self.end_headers()

    def log_message(self, *_):
        pass


def mark_ready(message):
    print(message, flush=True)
    HTTPServer(('0.0.0.0', 8080), Readiness).serve_forever()
