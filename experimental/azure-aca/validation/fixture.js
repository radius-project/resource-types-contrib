const fs = require('node:fs');
const { TARGET, MARKER, MODE, STEP, FIRST, SECOND, FAIL_UNTIL } = process.env;

// Same filename, distinct contents. Rotation must read the originals, not create replacements.
function checkShare(side) {
  const path = `/${side}/initial`;
  if (MODE === 'seed' && !fs.existsSync(path)) fs.writeFileSync(path, side, { flag: 'wx' });
  if (fs.readFileSync(path, 'utf8') !== side) throw new Error('Share mismatch');
}

if (STEP === 'first') {
  checkShare('left');
  fs.writeFileSync('/left/step', MARKER);
} else if (STEP === 'second') {
  if (fs.readFileSync('/left/step', 'utf8') !== MARKER) throw new Error('Init order mismatch');
  checkShare('right');
  fs.writeFileSync('/right/step', MARKER);
} else {
  let generation = 'none';
  if (MODE === 'seed' || MODE === 'storage') {
    const first = /^first:(first|rotated):[a-f0-9]{64}$/.exec(FIRST)?.[1];
    const second = /^second:(first|rotated):[a-f0-9]{64}$/.exec(SECOND)?.[1];
    // Report only the label both injected values agree on, never the values themselves.
    generation = first === second && fs.readFileSync('/right/step', 'utf8') === MARKER ? first : undefined;
  }
  const cutoff = Number(FAIL_UNTIL) * 1000;
  const livenessFault = MODE === 'unhealthy' && cutoff <= Date.now() + 300000;
  require('node:http').createServer((req, res) => {
    res.setHeader('Cache-Control', 'no-store');
    if (req.url === '/live') return res.writeHead(livenessFault && Date.now() < cutoff ? 503 : 200).end();
    if (MODE === 'unready' || !generation) return res.writeHead(503).end();
    res.end(`${TARGET} ${MARKER} ${generation}\n`);
  }).listen(8080);

  // A bounded pulse per replica, never triggered by HTTP requests.
  if (MODE === 'cpu' || MODE === 'memory') {
    const { Worker } = require('node:worker_threads');
    const task = MODE === 'cpu'
      ? `setInterval(() => { const end = performance.now() + 40; while (performance.now() < end) {} }, 250)`
      : `const block = Buffer.alloc(160 * 1024 * 1024, 1); setInterval(() => block[0]++, 1000)`;
    const pulse = new Worker(task, { eval: true });
    setTimeout(() => pulse.terminate(), 150000);
  }
}
