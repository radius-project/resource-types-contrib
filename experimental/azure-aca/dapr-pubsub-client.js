const { randomUUID } = require('node:crypto');
const { createServer } = require('node:http');
const pubsubname = process.env.CONNECTION_BROKER_COMPONENTNAME;
if (!pubsubname) throw new Error('Missing Dapr pub/sub connection');
const topic = 'radius-test';
const endpoint = `http://127.0.0.1:3500/v1.0/publish/${encodeURIComponent(pubsubname)}/${topic}?metadata.ttlInSeconds=60`;
let pending;

// Only the local Dapr sidecar needs discovery and callback access.
createServer(async (req, res) => {
  if (req.method === 'GET' && req.url === '/dapr/subscribe') {
    res.setHeader('Content-Type', 'application/json');
    return res.end(JSON.stringify([{ pubsubname, topic, routes: { default: '/messages' } }]));
  }
  if (req.method !== 'POST' || req.url !== '/messages') return res.writeHead(404).end();
  try {
    let body = '';
    for await (const chunk of req.setEncoding('utf8')) {
      body += chunk;
      if (body.length > 16384) return res.writeHead(413).end();
    }
    const event = JSON.parse(body);
    if (pending && event?.specversion === '1.0' && event.pubsubname === pubsubname &&
        event.topic === topic && event.data?.id === pending.id) {
      pending.resolve(true);
    }
    // Acknowledge stale and duplicate events on this dedicated test subscription.
    res.writeHead(204).end();
  } catch {
    res.writeHead(400).end();
  }
}).listen(8081, '127.0.0.1');

createServer(async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'POST' || req.url !== '/check') return res.writeHead(404).end();
  if (pending) return res.writeHead(409).end('check in progress\n');

  // Register before publishing: the callback may arrive before the HTTP 204.
  const id = randomUUID();
  const { promise, resolve } = Promise.withResolvers();
  pending = { id, resolve };
  const timer = setTimeout(() => resolve(false), 15000);
  try {
    const reply = await fetch(endpoint, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ id }),
      redirect: 'error', signal: AbortSignal.timeout(5000),
    });
    if (reply.status !== 204) return res.writeHead(503).end('publish failed\n');
    if (!await promise) return res.writeHead(504).end('delivery timed out\n');
    res.end('published=ok received=ok\n');
  } catch {
    res.writeHead(503).end('publish unavailable\n');
  } finally {
    clearTimeout(timer);
    pending = undefined;
  }
}).listen(8080);
