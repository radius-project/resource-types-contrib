const store = process.env.CONNECTION_CONFIG_COMPONENTNAME;
if (!store) throw new Error('Missing Dapr configuration connection');
const key = 'radius-test-key';
const endpoint = `http://127.0.0.1:3500/v1.0/configuration/${encodeURIComponent(store)}?key=${key}`;

require('node:http').createServer(async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'GET' || req.url !== '/check') return res.writeHead(404).end();
  try {
    const reply = await fetch(endpoint, { method: 'GET', redirect: 'error', signal: AbortSignal.timeout(5000) });
    if (reply.status === 204) return res.writeHead(503).end('configuration missing\n');
    if (reply.status !== 200) return res.writeHead(503).end('configuration read failed\n');
    const items = await reply.json();
    if (!items || typeof items !== 'object' || Array.isArray(items)) return res.writeHead(502).end('invalid response\n');
    if (!Object.hasOwn(items, key)) return res.writeHead(503).end('configuration missing\n');
    if (Object.keys(items).length !== 1 || typeof items[key]?.value !== 'string') {
      return res.writeHead(502).end('invalid response\n');
    }
    if (items[key].value !== 'dapr-config-ok') return res.writeHead(503).end('configuration mismatch\n');
    res.end('configuration=verified\n');
  } catch (error) {
    if (error.name === 'TimeoutError') return res.writeHead(504).end('configuration timed out\n');
    if (error.name === 'SyntaxError') return res.writeHead(502).end('invalid response\n');
    res.writeHead(503).end('configuration unavailable\n');
  }
}).listen(8080);
