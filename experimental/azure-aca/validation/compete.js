// Two whole-resource writes, not patches. Never infer server ordering from local completion order.
const { spawn } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { setTimeout: pause } = require('node:timers/promises');
const { arm, checkScope, current, environment, matches, observe, probe, read, ready, sameId, TransientReadError } = require('./observe');

const { APP_ID, PEER_ID, WORKSPACE, GROUP, IMAGE_A, IMAGE_B } = process.env;
const scope = ['-w', WORKSPACE, '-g', GROUP];

function outcome(code, text) {
  if (code === 0) return 'accepted';
  if (code === null || /\b(timed out|timeout|deadline exceeded|unauthorized|forbidden)\b/i.test(text)) return 'uncertain';
  return /(?:^ERROR CODE:\s*(?:Conflict|AnotherOperationInProgress)\s*$|"code"\s*:\s*"(?:Conflict|AnotherOperationInProgress)"|^RESPONSE 409: 409 Conflict\s*$)/im.test(text)
    ? 'conflict' : 'failed';
}

function deploy(input) {
  return new Promise(resolve => {
    const client = spawn('rad', ['deploy', 'workload.bicep', ...scope, '-e', 'demo',
      '-p', 'target=primary', '-p', `image=${input.image}`, '-p', `marker=${input.marker}`, '-p', 'mode=fixed'],
    { cwd: __dirname, timeout: 300000, killSignal: 'SIGKILL', stdio: ['ignore', 'pipe', 'pipe'] });
    let text = '', start, end;
    const collect = chunk => {
      text = (text + chunk).slice(-65536);
      if (!start && text.includes('Deployment In Progress')) start = Date.now();
      if (!end && /Deployment Complete|^ERROR CODE:|^RESPONSE \d{3}:/m.test(text)) end = Date.now();
    };
    client.stdout.on('data', collect);
    client.stderr.on('data', collect);
    client.on('error', () => { text = ''; });
    client.on('close', code => {
      const result = { ...input, start, end: end ?? Date.now(), code, outcome: outcome(code, text),
        errorCode: text.match(/^(?:ERROR CODE:\s*|RESPONSE )([a-z0-9_.-]{1,64})\b/im)?.[1],
        trace: text.match(/TraceId:\s*([0-9a-f]{32})\b/i)?.[1],
        correlation: text.match(/Correlation ID:\s*([0-9a-f-]{36})\b/i)?.[1] };
      console.log(JSON.stringify(result));
      resolve(result);
    });
  });
}

async function fixture(deadline, target = 'primary', appId = APP_ID) {
  const resource = await read('rad', ['resource', 'show', 'Radius.Compute/containers', target, ...scope, '-o', 'json'], deadline);
  const p = resource.properties;
  const prefix = `/planes/radius/local/resourcegroups/${GROUP}/providers`;
  if (!sameId(resource.id, `${prefix}/Radius.Compute/containers/${target}`) ||
      !sameId(p.application, `${prefix}/Radius.Core/applications/aca-check`) ||
      !sameId(p.environment, `${prefix}/Radius.Core/environments/demo`) ||
      !p.status?.outputResources?.length || !p.status.outputResources.every(r => r.radiusManaged && sameId(r.id, appId)) ||
      Object.keys(p.containers).join() !== 'web' || Object.keys(p.connections ?? {}).length || Object.keys(p.volumes ?? {}).length ||
      p.containers.web.env.TARGET.value !== target || p.containers.web.env.MODE.value !== 'fixed') {
    throw new Error(`Not the dedicated fixed ${target}. Stop and check ownership.`);
  }
  return p;
}

function unchanged(p, state, expected) {
  if (p.hosts?.web !== expected.host || state.host !== expected.host || !ready(state, expected, '1')) {
    throw new Error(`Unexpected ${expected.target} inputs, revision or health.`);
  }
  winnerOf([expected], p);
}

async function checkFixture(target, appId, original) {
  const deadline = Date.now() + 300000;
  const p = await fixture(deadline, target, appId);
  const state = await current(deadline, appId);
  const web = p.containers.web;
  const expected = original ?? { target, mode: 'fixed', marker: web.env.MARKER.value, image: web.image,
    revision: state.revision, host: state.host };
  if (![IMAGE_A, IMAGE_B].includes(expected.image) || !/^[a-z0-9-]{1,48}$/i.test(expected.marker)) {
    throw new Error(`Unrecognized ${target} image or marker.`);
  }
  unchanged(p, state, expected);
  await probe(state, expected, 'none', deadline);
  unchanged(p, await current(deadline, appId), expected);
  console.log(`${target}: verified ${expected.marker} on ${expected.revision}`);
  return expected;
}

function winnerOf(results, properties) {
  const web = properties.containers.web;
  const winner = results.find(r => r.marker === web.env.MARKER.value && r.image === web.image);
  if (properties.provisioningState !== 'Succeeded' || !winner) {
    throw new Error('Radius did not converge to one complete submitted input.');
  }
  return winner;
}

function overlap(results) {
  if (results.some(r => !r.start)) return null;
  return Math.max(0, Math.min(...results.map(r => r.end)) - Math.max(...results.map(r => r.start)));
}

function classify(results, winner, history, finalRevision, firstRevision) {
  const accepted = results.filter(r => r.outcome === 'accepted');
  const serial = firstRevision !== undefined;
  if (serial) {
    if (accepted.length !== 2 || winner !== results[1] || !results[0].start || !(results[0].end <= results[1].start)) {
      throw new Error('Expected two successful serial deployments ending with the second input.');
    }
  } else if (!overlap(results)) throw new Error('No overlapping client deployment windows. Inconclusive.');
  if (!accepted.includes(winner)) throw new Error('The final state is not an accepted write.');
  for (const input of results) {
    const revisions = history.filter(r => r.properties.template.containers.some(c =>
      c.env?.some(e => e.name === 'MARKER' && e.value === input.marker)));
    if (input.outcome === 'conflict') {
      if (revisions.length) throw new Error('The conflicting write also produced a revision. Reconcile before recovery.');
      continue;
    }
    if (input.outcome !== 'accepted') throw new Error('Unexpected client failure. Inspect both operations before recovery.');
    const [revision] = revisions;
    if (revisions.length !== 1 || !revision.name || revision.name === input.previous ||
        revision.properties.template.containers.length !== 1 || !matches(revision.properties.template.containers[0], input)) {
      throw new Error('Expected one complete revision per accepted input. Possible lost update.');
    }
    if ((input === winner) !== (revision.name === finalRevision) || revision.properties.active !== (input === winner) ||
        (serial && input === results[0] && revision.name !== firstRevision)) {
      throw new Error('Revision history does not match the observed replacements.');
    }
  }
  if (serial) return 'two verified serial full replacements';
  return accepted.length === 1 ? 'explicit conflict' : 'overlapping clients: two full replacements, not simultaneous writes';
}

async function settledPrimary(deadline, lookup = fixture) {
  try {
    return await lookup(deadline);
  } catch (error) {
    if (!(error instanceof TransientReadError) || Date.now() + 1000 >= deadline) throw error;
    console.warn(`${error.message} Retrying only the final Radius read once.`);
    await pause(1000);
    return lookup(deadline);
  }
}

async function compete() {
  const serial = process.argv[3] === '--serial';
  if (process.argv[2] !== '--live' || process.argv.length !== (serial ? 4 : 3) ||
      !APP_ID || !PEER_ID || sameId(APP_ID, PEER_ID) || !WORKSPACE || !/^[a-z][a-z0-9-]+$/i.test(GROUP ?? '') ||
      ![IMAGE_A, IMAGE_B].every(image => /^[a-z0-9.-]+\/[a-z0-9_./-]+@sha256:[a-f0-9]{64}$/.test(image ?? '')) ||
      IMAGE_A === IMAGE_B) throw new Error('Use --live [--serial] with WORKSPACE, GROUP, APP_ID, PEER_ID and distinct pinned images.');
  checkScope();
  const routes = await arm(`${environment}/httpRouteConfigs`, Date.now() + 30000, '2025-07-01');
  if (routes.value.length || routes.nextLink) throw new Error('Require a private fixture with no routes.');
  const before = await checkFixture('primary', APP_ID);
  const peer = await checkFixture('peer', PEER_ID);
  const deadline = Date.now() + 90000;
  unchanged(await fixture(deadline), await current(deadline), before);
  const run = randomUUID().slice(0, 8);
  const inputs = [IMAGE_A, IMAGE_B].map((image, i) => ({
    target: 'primary', mode: 'fixed', marker: `${serial ? 'serial' : 'race'}-${run}-${i}`, image, previous: before.revision,
  }));
  let results, firstRevision;
  if (serial) {
    const first = await deploy(inputs[0]);
    if (first.outcome !== 'accepted' || !first.start) throw new Error('First deployment not confirmed. Second write not sent.');
    const until = Date.now() + 300000;
    const intermediate = await observe(first, '1', 'none', until);
    unchanged(await fixture(until), intermediate, { ...first, host: before.host });
    firstRevision = intermediate.revision;
    console.log(`First replacement: verified ${first.marker} on ${firstRevision}`);
    results = [first, await deploy({ ...inputs[1], previous: firstRevision })];
  } else {
    results = await Promise.all(inputs.map(deploy));
  }
  const until = Date.now() + 300000;
  const info = await fixture(until);
  const winner = winnerOf(results, info);
  const state = await observe(winner, 'ready', 'none', until);
  const history = await arm(`${APP_ID}/revisions`, until);
  if (history.nextLink) throw new Error('Incomplete revision history. Reconcile before recovery.');
  console.log(JSON.stringify({ revision: state.revision, marker: winner.marker, overlapMs: overlap(results),
    revisions: history.value.filter(r => results.some(input => matches(r.properties.template.containers[0], input))).map(r => r.name) }));
  const verdict = classify(results, winner, history.value, state.revision, firstRevision);
  await pause(5000);
  const final = await settledPrimary(until);
  const settled = await current(until);
  if (!ready(settled, { ...winner, revision: state.revision }, '1') || winnerOf(results, final) !== winner ||
      final.hosts?.web !== settled.host || info.hosts?.web !== state.host || settled.host !== before.host) {
    throw new Error('Stale or divergent Radius and ACA state.');
  }
  await checkFixture('peer', PEER_ID, peer);
  console.log(`${verdict}; verified ${winner.marker} on ${state.revision}`);
}

if (require.main === module) compete().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});

module.exports = { classify, outcome, settledPrimary, unchanged, winnerOf };
