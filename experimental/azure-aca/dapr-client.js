const store = process.env.CONNECTION_STORE_COMPONENTNAME;
if (!store) throw new Error('Missing Dapr store connection');
const endpoint = `http://127.0.0.1:3500/v1.0/secrets/${encodeURIComponent(store)}`;

async function read(name) {
  return fetch(`${endpoint}/${name}`, { redirect: 'error', signal: AbortSignal.timeout(5000) });
}

async function checkAccess() {
  const allowed = await read('demo-allowed');
  if (allowed.status !== 200) return false;
  const value = (await allowed.json())?.['demo-allowed'];
  if (typeof value !== 'string' || !value) return false;

  // Dapr wraps the provider's 403 in a 500. A missing secret or component is not a denial.
  const denied = await read('demo-denied');
  if (denied.status !== 500) return false;
  const error = await denied.json();
  return error?.errorCode === 'ERR_SECRET_GET' && typeof error.message === 'string' &&
    /\b403\b/.test(error.message) && /\bForbiddenByRbac\b/i.test(error.message);
}

require('node:http').createServer(async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  if (req.method !== 'GET' || req.url !== '/check') return res.writeHead(404).end();
  try {
    if (await checkAccess()) return res.end('allowed=present denied=forbidden\n');
    res.writeHead(503).end('Access check failed\n');
  } catch {
    // Never echo provider responses, parsing errors or secret values.
    res.writeHead(503).end('Access check unavailable\n');
  }
}).listen(8080);
