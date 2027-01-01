const { on } = require('node:events');

async function vote(origin) {
  const request = async (path, options) => {
    const response = await fetch(new URL(path, origin), { ...options, redirect: 'error', signal: AbortSignal.timeout(10000) });
    if (response.status !== 200) throw new Error('Unexpected HTTP status');
    return response;
  };
  const page = await request('/');
  const cookie = page.headers.getSetCookie().find(value => value.startsWith('voter_id='))?.split(';')[0];
  if (!cookie || cookie === 'voter_id=' || !(await page.text()).includes('name="vote"')) throw new Error('Vote form unavailable');
  if (!(await (await request('/results')).text()).includes('socket.io.js')) throw new Error('Results unavailable');

  const socket = new WebSocket(`wss://${origin.host}/socket.io/?EIO=4&transport=websocket`);
  const controller = new AbortController();
  socket.addEventListener('error', () => controller.abort());
  const signal = AbortSignal.any([controller.signal, AbortSignal.timeout(60000)]);
  let step = 0;
  const scores = ['0:0', '1:0', '0:1'];
  try {
    for await (const [message] of on(socket, 'message', { signal, close: ['close'] })) {
      const packet = message.data;
      if (packet.startsWith('0')) socket.send('40');
      if (packet === '2') socket.send('3');
      if (!packet.startsWith('42')) continue;
      const [event, data] = JSON.parse(packet.slice(2));
      if (event !== 'scores') continue;
      const { a, b } = JSON.parse(data);
      const score = `${a}:${b}`;
      if (score === scores[step - 1]) continue;
      if (score !== scores[step]) throw new Error('Unexpected score');
      console.log(`Socket.IO ${score}`);
      if (step === 2) return;
      // One POST per choice. Reuse the same Flask voter even if the response is delayed.
      const response = await request('/', {
        method: 'POST', headers: { Cookie: cookie }, body: new URLSearchParams({ vote: step === 0 ? 'a' : 'b' }),
      });
      await response.body.cancel();
      step++;
    }
    throw new Error('Socket closed before the final score');
  } finally {
    socket.close();
  }
}

async function order(url, id, submit) {
  if (!/^[a-f0-9]{32}$/.test(id)) throw new Error('Invalid run ID');
  const item = `check-${id}`;
  const price = `${1 + parseInt(id.slice(0, 4), 16) % 100}.37`;
  const browser = await require('playwright').chromium.launch();
  try {
    const page = await browser.newPage({ locale: 'en-US' });
    page.setDefaultTimeout(30000);
    const [response] = await Promise.all([
      page.goto(url.href, { waitUntil: 'domcontentloaded' }),
      page.waitForEvent('websocket', { predicate: ws => new URL(ws.url()).pathname === '/_blazor' })
        .then(ws => ws.waitForEvent('framereceived')),
    ]);
    if (response.status() !== 200 || new URL(page.url()).origin !== url.origin) throw new Error('Unexpected UI');
    await page.locator('#itemInput').waitFor();
    await page.getByText('Loading...', { exact: true }).waitFor({ state: 'hidden' });
    const rows = page.locator('li.list-group-item');
    if (await page.locator('pre').count()) throw new Error('Order read failed');
    if (submit) {
      if (await rows.filter({ hasText: item }).count()) throw new Error('Duplicate run ID');
      await page.locator('#itemInput').fill(item);
      await page.locator('#priceInput').fill(price);
      await page.locator('#priceInput').blur();
      // The server-side EditForm marks inputs modified only after handling their change events.
      await page.locator('#itemInput.modified').waitFor();
      await page.locator('#priceInput.modified').waitFor();
      await page.getByRole('button', { name: 'Place Order', exact: true }).click();
    }
    const row = rows.filter({ hasText: item });
    await row.waitFor();
    if ((await row.innerText()).trim() !== `${item}: ${price}`) throw new Error('Order mismatch');
    console.log(submit ? 'Order submitted and displayed' : 'Order verified in a fresh browser');
  } finally {
    await browser.close();
  }
}

async function verifyTcp(host, active) {
  if (!/^ca-[a-f0-9]{16}\.internal\.[a-z0-9.-]+\.azurecontainerapps\.io$/.test(host) ||
      !['6379,9000', '6380,9000', '9000', ''].includes(active.join(','))) throw new Error('Expected private TCP fixture.');
  for (const port of [6379, 6380, 9000]) {
    const expected = active.includes(String(port));
    const marker = port === 9000 ? 'queue-9000' : `cache-${port}`;
    await new Promise((resolve, reject) => {
      const socket = require('node:net').createConnection({ host, port: port === 9000 ? port : port + 10000 });
      let value = '';
      socket.setTimeout(10000, () => socket.destroy(new Error('TCP fixture timeout.')));
      socket.setEncoding('utf8');
      socket.on('data', chunk => {
        value += chunk;
        if (!expected || !marker.startsWith(value)) socket.destroy(new Error('Unexpected TCP response.'));
      });
      socket.once('end', () => expected && value === marker ? resolve() : reject(new Error('TCP fixture mismatch.')));
      socket.once('error', err => {
        if (!expected && !value && (['ECONNREFUSED', 'ECONNRESET'].includes(err.code) ||
          (!active.length && err.code === 'ENOTFOUND'))) resolve();
        else reject(err);
      });
    });
  }
  console.log('TCP fixture verified');
}

async function verify([mode, address, ...args]) {
  const url = new URL(address);
  if (mode === 'tcp' && address === `tcp://${url.hostname}/`) return verifyTcp(url.hostname, args);
  if (url.protocol !== 'https:' || url.username || url.password || url.search || url.hash) throw new Error('Expected HTTPS');
  if (mode === 'fixture' && args.length === 3) {
    const response = await fetch(url, { redirect: 'error', signal: AbortSignal.timeout(90000) });
    if (response.status !== 200 || await response.text() !== `${args.join(' ')}\n`) throw new Error('Fixture mismatch');
    console.log('Fixture verified');
    return;
  }
  if (url.pathname !== '/') throw new Error('Expected frontend root');
  if (mode === 'voting' && !args.length) return vote(url);
  if (['dapr-submit', 'dapr-read'].includes(mode) && args.length === 1) return order(url, args[0], mode === 'dapr-submit');
  throw new Error('Unknown check or arguments');
}

if (require.main === module) {
  verify(process.argv.slice(2)).catch(() => {
    // Browser errors and provider responses can contain request data.
    console.error('Validation failed. Check the arguments, app readiness and last confirmed step. Do not retry an uncertain submission.');
    process.exitCode = 1;
  });
}

module.exports = verify;
