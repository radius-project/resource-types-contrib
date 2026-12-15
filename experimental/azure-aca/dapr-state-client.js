const { randomUUID } = require('node:crypto');
const store = process.env.CONNECTION_STATE_COMPONENTNAME;
if (!store) throw new Error('Missing Dapr state connection');
const endpoint = `http://127.0.0.1:3500/v1.0/state/${encodeURIComponent(store)}`;

function call(url, method, body) {
  return fetch(url, {
    method, body, headers: { 'Content-Type': 'application/json' },
    redirect: 'error', signal: AbortSignal.timeout(5000),
  });
}

require('node:http').createServer(async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'POST' || req.url !== '/check') return res.writeHead(404).end();
  const key = `radius-check-${randomUUID()}`;
  const value = randomUUID();
  const item = `${endpoint}/${key}`;
  let phase = 'write';
  try {
    const saved = await call(endpoint, 'POST', JSON.stringify([{ key, value, metadata: { ttlInSeconds: '60' } }]));
    if (saved.status !== 204) return res.writeHead(503).end('write failed\n');
    phase = 'read';
    const reply = await call(item, 'GET');
    if (reply.status !== 200) return res.writeHead(503).end('read failed\n');
    if (await reply.json() !== value) return res.writeHead(503).end('state mismatch\n');
    phase = 'cleanup';
    const removed = await call(item, 'DELETE');
    if (removed.status !== 204) return res.writeHead(503).end('cleanup failed\n');
    res.end('state=verified\n');
  } catch {
    // A timed-out write or failed check leaves only this request's short-lived test key.
    res.writeHead(503).end(`${phase} unavailable\n`);
  }
}).listen(8080);
