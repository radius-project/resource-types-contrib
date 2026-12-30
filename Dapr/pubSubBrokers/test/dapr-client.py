# Loaded after the common test client.
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Subscribe to a topic, publish a message through the Dapr pub/sub API, and
# wait until the subscriber receives it.
STORE = os.environ['CONNECTION_PUBSUB_COMPONENTNAME']
TOPIC = 'radius-test'
ROLE = os.environ['PUBSUB_ROLE']
EXPECTED = os.environ['TEST_MESSAGE'] if ROLE != 'both' else 'dapr-pubsub-' + os.urandom(8).hex()
received = threading.Event()


class Subscriber(BaseHTTPRequestHandler):
    def reply(self, status, body):
        payload = json.dumps(body).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        if self.path == '/dapr/subscribe':
            self.reply(200, [{'pubsubname': STORE, 'topic': TOPIC, 'route': '/messages'}])
        else:
            self.reply(404, {})

    def do_POST(self):
        length = int(self.headers.get('Content-Length', '0'))
        event = json.loads(self.rfile.read(length) or b'{}')
        if self.path == '/messages':
            data = event.get('data')
            if isinstance(data, dict) and data.get('id') == EXPECTED:
                received.set()
            self.reply(200, {'status': 'SUCCESS'})
        else:
            self.reply(404, {})

    def log_message(self, *args):
        pass


if ROLE != 'publish':
    server = ThreadingHTTPServer(('0.0.0.0', int(os.environ.get('APP_PORT', '3000'))), Subscriber)
    threading.Thread(target=server.serve_forever, daemon=True).start()

wait_for_sidecar()
while not received.is_set():
    if ROLE != 'subscribe':
        status, body = call('POST', f'/v1.0/publish/{STORE}/{TOPIC}', {'id': EXPECTED})
        if status == 204 and ROLE == 'publish':
            break
        if status != 204:
            print(f'Publish is not complete: {status} {body}', flush=True)
    received.wait(5)
mark_ready(f'Dapr pub/sub {ROLE} check passed through {STORE}.')
