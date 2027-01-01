const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

const bicep = process.env.BICEP_CLI || path.join(os.homedir(), '.rad', 'bin', process.platform === 'win32' ? 'bicep.exe' : 'bicep');
const subscription = '00000000-0000-0000-0000-000000000000';
const scope = `/subscriptions/${subscription}/resourceGroups/test/providers`;
const acaEnvironmentId = `${scope}/Microsoft.App/managedEnvironments/shared`;
const options = { acaEnvironmentId, acaLocation: 'eastus', recipeRepository: 'example.invalid/demo', recipeTag: 'v1' };
const clientId = '11111111-1111-4111-8111-111111111111';
const defaultsFile = require('./azure-aca.parameters.json');
const picture = require('./validation/picture');

test('Picture Analysis requires a reserved environment and one matching private submission, not just HTTP 202', async t => {
  const input = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'picture-fixture-')), 'cat.jpg');
  t.after(() => fs.rmSync(path.dirname(input), { recursive: true, force: true }));
  const image = Buffer.from([0xff, 0xd8, 0xff, 0xd9]);
  fs.writeFileSync(input, image);
  const platform = { reservedDaprEnvironmentId: acaEnvironmentId };
  assert.throws(() => picture.checkIsolation([{ name: 'foreign' }], [], [], platform, true), /Never adopt/);
  assert.throws(() => picture.checkIsolation([], [], [{}], platform, true), /routes/);
  const topics = ['message-received', 'notification-received'].map(name => ({ name,
    properties: { status: 'Active', subscriptionCount: 1, countDetails: { scheduledMessageCount: 0 } } }));
  const subscription = { status: 'Active', messageCount: 0, countDetails: {
    activeMessageCount: 0, deadLetterMessageCount: 0, transferMessageCount: 0, transferDeadLetterMessageCount: 0,
  } };
  const receivers = name => [{ name: name === 'message-received' ? 'computervision' : 'notification', properties: subscription }];
  assert.equal(picture.checkQueues(topics, receivers), true);
  subscription.messageCount = 1;
  assert.equal(picture.checkQueues(topics, receivers), false);
  subscription.messageCount = 0;
  subscription.countDetails.deadLetterMessageCount++;
  assert.throws(() => picture.checkQueues(topics, receivers), /Dead-lettered/);
  subscription.countDetails.deadLetterMessageCount--;
  assert.throws(() => picture.checkQueues(topics, () => [{ name: 'gateway', properties: subscription }]), /expected active/i);
  const blobs = [[{ name: `${randomUUID()}.jpg`, etag: 'a' }], [{ name: randomUUID(), etag: 'b' }]];
  const text = Buffer.from('The submitted picture probably contains a cat');
  const download = name => name === 'file-entry' ? image : text;
  const host = 'private.invalid';
  let calls = 0;
  const post = async (url, { body, method, redirect }) => {
    calls++;
    assert.equal(url, `https://${host}/api/v1.0/Gateway`);
    assert.equal(method, 'POST');
    assert.equal(redirect, 'error');
    assert.equal(JSON.parse(body).base64, image.toString('base64'));
    return new Response(null, { status: 202 });
  };
  const fresh = () => {
    let empty = true;
    return () => { if (empty) { empty = false; return [[], []]; } return blobs; };
  };
  await assert.rejects(picture.verify(input, host, () => blobs, download, post), /empty/);
  assert.equal(calls, 0);
  const deadlines = [];
  await picture.verify(input, host, fresh(), download, post, deadline => {
    deadlines.push(deadline);
    return deadlines.length === 2;
  });
  assert.equal(calls, 1);
  assert.equal(deadlines.length, 2);
  assert.equal(deadlines[0], deadlines[1]);
  await assert.rejects(picture.verify(input, host, fresh(), download, post, () => {
    blobs[1][0].etag = 'changed';
    return true;
  }), /inventory changed/);
  await assert.rejects(picture.verify(input, host, fresh(), () => text, post), /Original bytes/);
  await assert.rejects(picture.verify(input, host, fresh(), () => image, post), /Notification differs/);
  blobs[1].push({ name: randomUUID() });
  await assert.rejects(picture.verify(input, host, fresh(), download, post), /Ambiguous/);
  assert.equal(calls, 5);
  await assert.rejects(picture.verify(input, host, fresh(), download, async () => { calls++; throw new Error('timeout'); }), /timeout/);
  assert.equal(calls, 6);
});

function fixtureRevision({ target, image, marker, mode }) {
  const env = Object.entries({ TARGET: target, MARKER: marker, MODE: mode }).map(([name, value]) => ({ name, value }));
  return { properties: { template: { containers: [{ name: 'web', image, env }], scale: { minReplicas: 0 } } } };
}

test('a successful deployment cannot stand in for the intended active and ready revision', () => {
  const { ready } = require('./validation/observe');
  const expected = { target: 'primary', image: 'test:v1', marker: 'wake', mode: 'http', previous: 'old' };
  const latest = { ...fixtureRevision(expected).properties, active: true, provisioningState: 'Provisioned', replicas: 1, healthState: 'Healthy' };
  const app = { ...fixtureRevision(expected).properties, provisioningState: 'Succeeded', latestReadyRevisionName: 'new' };
  const state = { app, latest, host: 'private.invalid', revision: 'new' };
  assert.ok(ready(state, expected, '1'));
  for (const change of [{ image: 'other' }, { mode: 'fixed' }, { target: 'peer' }, { marker: 'old' },
    { revision: 'old' }, { previous: 'new' }]) assert.ok(!ready(state, { ...expected, ...change }, 'ready'));
  app.latestReadyRevisionName = 'old';
  assert.ok(!ready(state, expected, 'ready'));
  app.latestReadyRevisionName = 'new';
  latest.template.containers[0].image = 'stale';
  assert.ok(!ready(state, expected, 'ready'));
  latest.template.containers[0].image = expected.image;
  latest.healthState = 'Unhealthy';
  assert.ok(!ready(state, expected, 'ready'));
  latest.replicas = 0;
  assert.ok(!ready(state, expected, '0'));
  latest.healthState = 'None';
  assert.ok(ready(state, expected, '0'));
  assert.ok(!ready(state, expected, 'ready'));
  latest.active = false;
  assert.ok(!ready(state, expected, '0'));
});

test('private verification requires the exact response and never follows redirects', async t => {
  const verify = require('./validation/verify');
  const args = ['fixture', 'https://private.invalid', 'primary', 'persisted', 'rotated'];
  let response = 'primary persisted first\n';
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(options.redirect, 'error');
    return new Response(response);
  });
  await assert.rejects(verify(args), /Fixture mismatch/);
  response = 'primary persisted rotated\n';
  await verify(args);
});

test('negative cases require specific system evidence on the intended non-ready revision', () => {
  const { failureEvent, expectedFault } = require('./validation/observe');
  const image = 'example.invalid/check:missing';
  const state = { host: 'private.invalid', revision: 'bad', app: { latestReadyRevisionName: 'old' }, latest: { healthState: 'None' } };
  const event = (Reason, Msg, RevisionName = 'bad') => ({ Reason, Msg, RevisionName });
  const failure = (...events) => failureEvent(events, 'bad', image);
  const missing = event('ImagePullFail', `pull "${image}": MANIFEST_UNKNOWN`);
  assert.ok(expectedFault(state, 'missing', failure(missing)));
  assert.ok(!expectedFault(state, 'missing', failure({ ...missing, RevisionName: 'old' })));
  for (const detail of [`${image}2 MANIFEST_UNKNOWN`, `${image} unauthorized MANIFEST_UNKNOWN`, 'quota', 'timeout']) {
    assert.ok(!expectedFault(state, 'missing', failure(missing, event('ImagePullFail', detail))));
  }
  const readiness = failure(event('ProbeFailed', 'Readiness probe failed: 503'));
  assert.ok(!expectedFault(state, 'unready', readiness));
  state.latest.healthState = 'Unhealthy';
  assert.ok(expectedFault(state, 'unready', readiness));
  assert.ok(!expectedFault(state, 'unready', failure(event('ProbeFailed', 'Liveness probe failed: 503'))));
  state.app.latestReadyRevisionName = 'bad';
  assert.ok(!expectedFault(state, 'unready', readiness));
});

test('competing writes require overlap, whole inputs, distinct evidence and an accepted winner', () => {
  const { classify, outcome, winnerOf } = require('./validation/compete');
  const a = { target: 'primary', mode: 'fixed', image: 'a', marker: 'a1', start: 10, end: 30, outcome: outcome(0, '') };
  const b = { ...a, image: 'b', marker: 'b2', start: 20, end: 40 };
  const history = [a, b].map(input => {
    const { properties } = fixtureRevision(input);
    return { name: `rev-${input.marker}`, properties: { ...properties, active: input === a } };
  });
  const [first, second] = history;
  const web = { image: 'a', env: { MARKER: { value: 'a1' } } };
  const properties = { provisioningState: 'Succeeded', containers: { web } };
  assert.equal(winnerOf([a, b], properties), a);
  web.image = 'b';
  assert.throws(() => winnerOf([a, b], properties), /complete submitted/);
  assert.match(classify([a, b], a, history, first.name), /overlapping clients: two full replacements/);
  assert.throws(() => classify([a, { ...b, start: 30 }], a, history, first.name), /overlapping/);
  assert.throws(() => classify([a, b], a, [first], first.name), /lost update/);
  assert.throws(() => classify([a, b], a, history, second.name), /history/);
  assert.throws(() => classify([a, b], a, [...history, second], first.name), /lost update/);
  const rejected = { ...b, outcome: outcome(1, 'RESPONSE 409: 409 Conflict\nERROR CODE: Conflict') };
  assert.equal(classify([a, rejected], a, [first], first.name), 'explicit conflict');
  assert.throws(() => classify([a, rejected], a, history, first.name), /also produced/);
  assert.throws(() => classify([a, rejected], rejected, history, first.name), /accepted write/);
  for (const result of [outcome(null, 'ERROR CODE: Conflict'), outcome(1, 'conflict in parameters'), outcome(1, 'timeout')]) {
    assert.throws(() => classify([a, { ...b, outcome: result }], a, history, first.name), /client failure/);
  }
});

test('serial replacements require the exact intermediate revision and a distinct active second revision', () => {
  const { classify } = require('./validation/compete');
  const a = { target: 'primary', mode: 'fixed', image: 'a', marker: 'one', start: 10, end: 20, outcome: 'accepted' };
  const b = { ...a, image: 'b', marker: 'two', start: 30, end: 40, previous: 'first' };
  const first = { name: 'first', properties: { ...fixtureRevision(a).properties, active: false } };
  const last = { name: 'last', properties: { ...fixtureRevision(b).properties, active: true } };
  const history = [last, first];
  assert.match(classify([a, b], b, history, 'last', 'first'), /serial full replacements/);
  assert.throws(() => classify([a, b], b, history, 'last'), /overlapping/);
  assert.throws(() => classify([a, b], a, history, 'first', 'first'), /serial deployments/);
  assert.throws(() => classify([a, b], b, history, 'last', 'unrelated'), /history/);
  assert.throws(() => classify([a, b], b, [last], 'last', 'first'), /lost update/);
  first.properties.active = true;
  assert.throws(() => classify([a, b], b, history, 'last', 'first'), /history/);
  first.properties.active = false;
  first.properties.template.containers[0].image = b.image;
  assert.throws(() => classify([a, b], b, history, 'last', 'first'), /lost update/);
});

test('the peer must retain the same Radius inputs, private host and ready revision', () => {
  const { unchanged } = require('./validation/compete');
  const peer = { target: 'peer', mode: 'fixed', marker: 'control', image: 'a', host: 'peer.invalid', revision: 'original' };
  const p = { hosts: { web: peer.host }, provisioningState: 'Succeeded', containers: { web: {
    image: peer.image, env: { MARKER: { value: peer.marker } },
  } } };
  const { properties } = fixtureRevision(peer);
  const state = { host: peer.host, revision: peer.revision,
    app: { ...properties, latestReadyRevisionName: peer.revision, provisioningState: 'Succeeded' },
    latest: { ...properties, provisioningState: 'Provisioned', active: true, replicas: 1, healthState: 'Healthy' } };
  unchanged(p, state, peer);
  assert.throws(() => unchanged(p, { ...state, host: 'other.invalid' }, peer), /peer/);
  assert.throws(() => unchanged(p, { ...state, revision: 'changed' }, peer), /peer/);
  p.containers.web.env.MARKER.value = 'changed';
  assert.throws(() => unchanged(p, state, peer), /complete submitted/);
});

test('only the final transient Radius read gets one visible retry within its original deadline', async t => {
  const { settledPrimary } = require('./validation/compete');
  const { TransientReadError } = require('./validation/observe');
  const warn = t.mock.method(console, 'warn', () => {});
  const deadline = Date.now() + 30000;
  const transient = new TransientReadError('connection reset');
  const denied = new Error('access denied');
  const retry = t.mock.fn(async () => { throw transient; });
  retry.mock.mockImplementationOnce(async () => 'settled', 1);
  assert.equal(await settledPrimary(deadline, retry), 'settled');
  assert.deepEqual(retry.mock.calls.map(c => c.arguments), [[deadline], [deadline]]);
  const persistent = t.mock.fn(async () => { throw transient; });
  await assert.rejects(settledPrimary(deadline, persistent), transient);
  assert.equal(persistent.mock.callCount(), 2);
  await assert.rejects(settledPrimary(Date.now(), persistent), transient);
  assert.equal(persistent.mock.callCount(), 3);
  const unauthorized = t.mock.fn(async () => { throw denied; });
  await assert.rejects(settledPrimary(deadline, unauthorized), denied);
  assert.equal(unauthorized.mock.callCount(), 1);
  assert.equal(warn.mock.callCount(), 2);
});

test('automatic rotation cannot change revision, key mapping, identity or versionless URLs', () => {
  const { unchanged, references } = require('./validation/rotation');
  const input = { target: 'primary', mode: 'storage', image: 'a', marker: 'persisted', revision: 'same' };
  const app = fixtureRevision(input).properties;
  const secrets = ['first', 'second'].map(name => ({ name, keyVaultUrl: `https://example.vault.azure.net/secrets/${name}`, identity: 'reader' }));
  app.configuration = { secrets };
  const env = app.template.containers[0].env;
  env.push({ name: 'FIRST', secretRef: 'first' }, { name: 'SECOND', secretRef: 'second' });
  const state = { app, latest: app, revision: 'same' };
  const refs = references(app);
  secrets.reverse();
  unchanged(state, input, refs);
  assert.throws(() => unchanged({ ...state, revision: 'new' }, input, refs), /not an automatic/);
  secrets[0].identity = 'other';
  assert.throws(() => unchanged(state, input, refs), /not an automatic/);
  secrets[0].identity = 'reader';
  secrets[0].keyVaultUrl += '/version';
  assert.throws(() => references(app), /versionless/);
});

test('a missing Azure Files child alone never proves cleanup', () => {
  const { ids, reconcile, shareError } = require('./validation/files');
  const recorded = ids('0123456789abcdef');
  const gone = { value: [] };
  const error = { code: 1, stderr: 'ERROR: Not Found({"error":{"code":"AccountNotFound"}})' };
  reconcile(recorded, shareError(error), gone, gone);
  assert.throws(() => reconcile(recorded, 'AccountNotFound', { value: [{ id: recorded.account.toUpperCase() }] }, gone));
  assert.throws(() => reconcile(recorded, 'AccountNotFound', gone, { value: [{ id: recorded.binding }] }));
  assert.throws(() => reconcile(recorded, 'ParentResourceNotFound', { value: [], nextLink: 'more' }, gone));
  for (const code of ['AuthorizationFailed', undefined, shareError({ ...error, killed: true }),
    shareError({ ...error, stderr: error.stderr.replace('Not Found', 'Forbidden') })]) {
    assert.throws(() => reconcile(recorded, code, gone, gone), /Unexpected share/);
  }
});

test('Voting requires the actual score transition for a single voter and never retries a failed POST', async () => {
  const posts = [];
  let scores, failPost;
  class Socket extends EventTarget {
    constructor(url) {
      super();
      assert.equal(url, 'wss://test.invalid/socket.io/?EIO=4&transport=websocket');
      queueMicrotask(() => this.receive('0{}'));
    }
    receive(data) { this.dispatchEvent(new MessageEvent('message', { data })); }
    send(data) {
      assert.equal(data, '40');
      for (const [a, b] of scores) this.receive('42' + JSON.stringify(['scores', JSON.stringify({ a, b })]));
      this.close();
    }
    close() { this.dispatchEvent(new Event('close')); }
  }
  const module = {};
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, 'validation/verify.js'), 'utf8'), {
    module, require, URL, URLSearchParams, AbortSignal, AbortController, WebSocket: Socket,
    fetch: async (url, options) => {
      if (url.pathname === '/results') return new Response('socket.io.js');
      assert.equal(url.pathname, '/');
      if (options.method === 'POST') {
        posts.push([options.headers.Cookie, options.body.toString()]);
        return new Response('vote', { status: failPost ? 500 : 200 });
      }
      return new Response('<button name="vote">', { headers: { 'Set-Cookie': 'voter_id=one; Path=/' } });
    },
  });
  const run = () => module.exports(['voting', 'https://test.invalid']);
  scores = [[0, 0], [0, 0], [1, 0], [0, 1]];
  await run();
  assert.deepEqual(posts, [['voter_id=one', 'vote=a'], ['voter_id=one', 'vote=b']]);
  scores = [[0, 0], [1, 0], [1, 1]];
  await assert.rejects(run, /Unexpected score/);
  scores = [[0, 0], [1, 0]];
  await assert.rejects(run, /Socket closed/);
  posts.length = 0;
  failPost = true;
  await assert.rejects(run, /HTTP status/);
  assert.equal(posts.length, 1);
});

test('the fixture reports only matching received generations and fails on missing files or incorrect init order', () => {
  const files = new Map();
  const script = new vm.Script(fs.readFileSync(path.join(__dirname, 'validation/fixture.js'), 'utf8'));
  const env = { TARGET: 'primary', MODE: 'seed', MARKER: 'initial' };
  function run(step, url = '/') {
    let status = 200, body;
    const share = {
      existsSync: file => files.has(file),
      readFileSync(file) {
        if (!files.has(file)) throw new Error('Missing file');
        return files.get(file);
      },
      writeFileSync: (file, value) => files.set(file, value),
    };
    const http = { createServer: handler => ({ listen() {
      handler({ url }, { setHeader() {}, writeHead(code) { status = code; return this; }, end(value) { body = value; } });
    } }) };
    script.runInNewContext({ process: { env: { ...env, STEP: step } }, require: name => name === 'node:fs' ? share : http });
    return { status, body };
  }
  assert.throws(() => run('second'), /Missing file/);
  run('first');
  run('second');
  const random = () => randomUUID().replaceAll('-', '').repeat(2);
  env.FIRST = `first:first:${random()}`;
  env.SECOND = `second:first:${random()}`;
  assert.deepEqual(run(), { status: 200, body: 'primary initial first\n' });
  env.MODE = 'storage';
  env.MARKER = 'next';
  assert.throws(() => run('second'), /Init order/);
  run('first');
  run('second');
  assert.equal(run().body, 'primary next first\n');
  env.FIRST = `first:rotated:${random()}`;
  assert.deepEqual(run(), { status: 503, body: undefined });
  env.SECOND = `second:rotated:${random()}`;
  assert.equal(run().body, 'primary next rotated\n');
  files.delete('/left/initial');
  assert.throws(() => run('first'), /Missing file/);
  env.MODE = 'unready';
  assert.equal(run(null, '/ready').status, 503);
  assert.equal(run(null, '/live').status, 200);
  env.MODE = 'unhealthy';
  env.FAIL_UNTIL = Math.floor(Date.now() / 1000) + 60;
  assert.equal(run(null, '/ready').status, 200);
  assert.equal(run(null, '/live').status, 503);
  env.FAIL_UNTIL -= 120;
  assert.equal(run(null, '/live').status, 200);
});

test('render the ACA pack, recipes and three samples without publishing or deploying', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'radius-aca-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const run = (...args) => execFileSync(bicep, args, { cwd: dir, encoding: 'utf8', stdio: 'pipe' });
  const extensions = { radius: 'br:ghcr.io/radius-project/bicep-types-radius:0.63' };
  if (process.env.ACA_RADIUS_EXTENSION) {
    fs.copyFileSync(process.env.ACA_RADIUS_EXTENSION, path.join(dir, 'radius.tgz'));
    extensions.radius = './radius.tgz';
  }
  for (const type of ['stateStores', 'secretStores', 'pubSubBrokers', 'blobBindings', 'containers']) {
    const schema = type === 'blobBindings' ? 'types/blobBindings.yml'
      : `../../${type === 'containers' ? 'Compute' : 'Dapr'}/${type}/${type}.yaml`;
    execFileSync(process.env.RAD_CLI || 'rad', ['bicep', 'publish-extension', '-f', path.resolve(__dirname, schema),
      '--target', path.join(dir, `${type}.tgz`)], { cwd: dir, stdio: 'pipe' });
    extensions[type] = `./${type}.tgz`;
  }
  for (const file of ['dapr.bicep', 'ingress.bicep']) {
    fs.copyFileSync(path.join(__dirname, 'modules', file), path.join(dir, file));
    fs.cpSync(path.join(dir, file), path.join(dir, 'modules', file));
  }
  fs.copyFileSync(path.join(__dirname, 'validation/fixture.js'), path.join(dir, 'fixture.js'));
  fs.writeFileSync(path.join(dir, 'bicepconfig.json'), JSON.stringify({
    experimentalFeaturesEnabled: { ociEnabled: true }, extensions,
  }));
  const components = ['secretstores', 'statestores', 'pubsubbrokers', 'blobbindings'];
  for (const file of ['samples/voting', 'samples/radius-dapr', 'samples/picture-analysis', 'frontend-route', 'azure-aca',
    'validation/setup', 'validation/workload', 'validation/route', 'validation/tcp', 'validation/tcp-route', 'validation/portable',
    '../../Compute/containers/recipes/kubernetes/bicep/kubernetes-containers', '../../Compute/routes/recipes/kubernetes/bicep/kubernetes-routes',
    'modules/containers', 'modules/persistentvolumes',
    'modules/secrets', 'modules/routes', ...components.map(name => `modules/${name}`)]) {
    const name = path.basename(file);
    const source = fs.readFileSync(path.join(__dirname, `${file}.bicep`), 'utf8');
    const copy = path.join(dir, `${name}.bicep`);
    fs.writeFileSync(copy, source);
    // Let Bicep restore missing types on the first build and reuse its cache on subsequent runs.
    const template = JSON.parse(run('build', copy, '--stdout'));
    if (name === 'azure-aca') {
      const { bootstrap } = require('./validation/live');
      const { modules } = require('./validation/platform');
      const pins = Object.fromEntries(modules.map((key, i) => [key, `sha256:${String(i).repeat(64)}`]));
      fs.writeFileSync(path.join(dir, 'bootstrap.bicep'), bootstrap(source, pins));
      const { demo } = JSON.parse(run('build', 'bootstrap.bicep', '--no-restore', '--stdout')).resources;
      // rad 0.63 injects the shared default pack unless this is a nonempty literal array.
      assert.equal(demo.import, 'radius');
      assert.deepEqual(demo.properties.properties.recipePacks, ["[reference('pack').id]"]);
      assert.equal(demo.properties.properties.bicepSettings, "[parameters('validationSettings')]");
      assert.deepEqual(demo.dependsOn, ['pack']);
      // rad 0.63 checks defaultValue, but Bicep forbids defaults on nullable parameters (BCP326).
      const missing = Object.keys(template.parameters).filter(key => !Object.hasOwn(template.parameters[key], 'defaultValue') &&
        !Object.hasOwn(options, key));
      assert.deepEqual(Object.keys(defaultsFile.parameters).sort(), missing.sort());
      for (const key of missing) {
        assert.equal(template.parameters[key].nullable, true);
        assert.deepEqual(defaultsFile.parameters[key], { value: null });
      }
    }
    if (name === 'voting') assert.equal(template.parameters.postgresPassword.type, 'securestring');
    if (name === 'setup') {
      assert.equal(template.parameters.firstKey.type, 'securestring');
      assert.equal(template.parameters.secondKey.type, 'securestring');
    }
    // Snapshots omit existing resources, but Radius looks them up unless the resource itself is conditional.
    if (name === 'workload') {
      for (const key of ['pair', 'left', 'right']) {
        assert.equal(template.resources[key].condition, "[variables('storage')]", key);
      }
    }
    if (name === 'route') assert.equal(template.resources.peer.condition, "[parameters('includePeer')]");
    if (['tcp', 'tcp-route', 'portable'].includes(name)) {
      for (const entry of Object.values(template.resources)) {
        const local = name !== 'tcp-route' && entry.type.startsWith('Radius.Compute/containers@');
        assert.equal(entry.import, local ? 'containers' : 'radius');
      }
    }
    if (name === 'tcp' || name === 'tcp-route') {
      assert.equal(template.resources.cache.properties.properties.rules[0].destinationContainer.resourceId, "[reference('server').id]");
      if (name === 'tcp') {
        assert.equal(template.resources.paths.properties.properties.rules.length, 2);
        assert.equal(template.resources.defaultHttp.properties.properties.kind, undefined);
        assert.match(template.resources.primary.properties.properties.containers.web.env.CACHE_HOST.value, /reference\('cache'\).*listener.hostname/);
      } else assert.equal(template.resources.server.existing, true);
    }
    if (name === 'radius-dapr') assert.equal(template.resources.orders.import, 'stateStores');
    if (name === 'picture-analysis') {
      for (const [key, alias] of Object.entries({ files: 'blobBindings', notifications: 'blobBindings', bus: 'pubSubBrokers', vault: 'secretStores' })) {
        assert.equal(template.resources[key].import, alias);
      }
    }
    if (name === 'frontend-route') {
      assert.ok(template.resources.app.existing && template.resources.frontend.existing);
      assert.match(template.resources.frontend.properties.name, /\{0\}-frontend/);
    }
    if (name === 'containers' || name === 'secrets' || components.includes(name)) {
      assert.equal(template.parameters.context.type, 'secureObject');
      // Snapshots leave secure inputs unevaluated. Use synthetic data only in this temporary copy.
      let synthetic = source.replace(/^@secure\(\)\r?\n/m, '');
      if (name === 'secrets') {
        assert.match(template.outputs.result.value.values, /\.vaultUri/);
        synthetic = synthetic.replaceAll('vault.properties.vaultUri', "'https://${vault.name}.vault.azure.net/'");
      } else if (components.includes(name)) {
        const { reader, environment, component } = template.resources;
        assert.ok(reader.existing && environment.existing);
        assert.match(JSON.stringify(component.properties.metadata), /reference\('reader'\).clientId/);
        synthetic = synthetic.replace('reader.properties.clientId', `'${clientId}'`);
        if (name === 'blobbindings') {
          assert.ok(template.resources.account.existing && template.resources.container.existing);
          assert.match(JSON.stringify(component.properties.metadata), /reference\('container'\).publicAccess/);
          synthetic = 'param blobAccess string\n' + synthetic.replace('container.properties.publicAccess', 'blobAccess');
        }
        if (name === 'pubsubbrokers') {
          const { bus, entities, subscriptions } = template.resources;
          assert.ok(bus.existing && entities.existing && subscriptions.existing);
          assert.equal(subscriptions.condition, "[not(empty(variables('subscriptionTopics')[copyIndex()]))]");
          assert.equal(entities.condition, subscriptions.condition);
          assert.match(subscriptions.name, /variables\('scopes'\)\[copyIndex\(\)\]/);
          assert.match(component.properties.copy[0].input, /reference\(format\('subscriptions\[/);
          synthetic = 'param serviceBus object\n' + synthetic
            .replace('bus.sku.name', 'serviceBus.sku')
            .replace('entities[i]!.properties.status!', 'serviceBus.topicStatus')
            .replace('subscriptions[i]!.properties', 'serviceBus.subscriptions[id]');
        }
        if (name === 'statestores') {
          assert.ok(template.resources.redis.existing && template.resources.database.existing);
          const metadata = component.properties.metadata;
          assert.match(metadata.find(m => m.name === 'redisHost').value, /reference\('redis'\).hostName/);
          assert.match(metadata.find(m => m.name === 'redisType').value, /reference\('database'\).clusteringPolicy/);
          synthetic = synthetic.replace('var host = redis.properties.hostName', 'param host string')
            .replace('var db = database.properties', 'param db object');
        }
      } else {
        assert.match(JSON.stringify(template.outputs.result), /reference\(.*\.configuration\.ingress\.fqdn/);
        // Headless output must resolve without substituting a provider FQDN.
        fs.writeFileSync(path.join(dir, 'containers-output.bicep'), synthetic);
        synthetic = synthetic.replace('app.properties.configuration.ingress.fqdn', "'${app.name}.internal.example.invalid'");
      }
      fs.writeFileSync(copy, synthetic);
    }
    if (name === 'routes') {
      const { apps, environment, route } = template.resources;
      assert.ok(apps.existing && environment.existing);
      assert.equal(apps.type, 'Radius.Compute/containers@2025-08-01-preview');
      assert.match(route.properties.copy[0].input.targets[0].containerApp, /reference\(format\('apps\[/);
      // Only replace the two provider reads. Exercise the real lookup, validation and path ordering.
      fs.writeFileSync(copy, source
        .replace(/resource apps .*? existing = /, 'param fixtures object\nvar apps = ')
        .replace(/\{\s*name: last\(split\(id, '\/'\)\)\s*\}\]/, "fixtures[last(split(id, '/'))]]")
        .replace('environment.properties.defaultDomain', "'example.invalid'"));
    }
  }

  function snapshot(name, params) {
    fs.writeFileSync(path.join(dir, 'inputs.json'), JSON.stringify(params));
    fs.writeFileSync(path.join(dir, 'test.bicepparam'), `using './${name}.bicep'\n` +
      Object.keys(params).map(key => `param ${key} = loadJsonContent('./inputs.json', '$.${key}')\n`).join(''));
    const log = run('snapshot', 'test.bicepparam', '--mode', 'Overwrite', '--subscription-id', subscription, '--resource-group', 'test');
    const result = JSON.parse(fs.readFileSync(path.join(dir, 'test.snapshot.json'), 'utf8'));
    assert.deepEqual(result.diagnostics, [], log);
    return result;
  }

  const pack = params => snapshot('azure-aca', params).predictedResources[0].properties.properties.recipes;
  const recipes = pack(options);
  const cliDefaults = Object.fromEntries(Object.entries(defaultsFile.parameters).map(([key, param]) => [key, param.value]));
  assert.deepEqual(pack({ ...options, ...cliDefaults }), recipes);
  const token = randomUUID();
  const prefix = '/planes/radius/local/resourceGroups/test/providers';
  const environment = `${prefix}/Radius.Core/environments/test`;
  const applicationId = `${prefix}/Radius.Core/applications/fixture`;
  const configType = 'Radius.Dapr/configurationStores';
  const resource = (type, name, properties) => ({ type, name, id: `${prefix}/${type}/${name}`, properties });
  const workload = (name, properties) => resource('Radius.Compute/containers', name, { environment, application: applicationId, ...properties });
  const http = { image: 'example.invalid/web:v1', ports: { http: { containerPort: 8080 } } };
  const secret = resource('Radius.Security/secrets', 'credentials', { kind: 'generic', data: { token: { value: token } } });
  const disk = resource('Radius.Compute/persistentVolumes', 'disk', { sizeInGib: 1, allowedAccessModes: 'ReadWriteMany' });
  const web = workload('web', {
    connections: {
      credentials: { source: secret.id, disableDefaultEnvVars: true },
      files: { source: disk.id, disableDefaultEnvVars: true },
    },
    volumes: { data: { persistentVolume: { resourceId: disk.id, accessMode: 'ReadWriteMany' } } },
    containers: { web: {
      ...structuredClone(http), resources: { requests: { cpu: '0.25', memoryInMib: 512 } },
      readinessProbe: { httpGet: { path: '/', port: 8080 }, periodSeconds: 5 },
      livenessProbe: { tcpSocket: { port: 8080 }, initialDelaySeconds: 10 },
      env: { RELEASE: { value: 'v1' }, TOKEN: { valueFrom: { secretKeyRef: { secretName: secret.name, key: 'token' } } } },
      volumeMounts: [{ volumeName: 'data', mountPath: '/data' }],
    } },
  });
  const frontend = workload('fixture-frontend', {
    connections: { backend: { source: web.id } },
    containers: { frontend: { ...http, env: { FRONTEND_RELEASE: { value: 'v1' } } } },
  });
  function componentPair(type, alias, appId, appPort = 8080) {
    const component = resource(type, alias, { environment, application: applicationId, scopes: [appId] });
    return [component, workload('client', {
      extensions: { daprSidecar: { appId, appPort } },
      connections: { [alias]: { source: component.id } },
      containers: { client: structuredClone(http) },
    })];
  }
  const recipe = (resource, entries = recipes, hash = resource === frontend ? 'fedcba9876543210' : '0123456789abcdef') => {
    const { source, parameters } = entries[resource.type];
    const name = resource.type === configType ? 'statestores' : resource.type.split('/')[1].toLowerCase();
    assert.equal(source, `${options.recipeRepository}/${name}:${options.recipeTag}`);
    const context = { azure: { resourceNameHash: hash }, resource,
      environment: { id: resource.properties.environment }, application: { id: resource.properties.application } };
    return snapshot(name, { ...parameters, context });
  };

  await t.test('two apps use the same port policy and unchanged declarations on Kubernetes and ACA', () => {
    const entries = pack({ ...options, tcpIngress: [{ targetPort: 9000 }] });
    const ids = new Set();
    for (const [applicationName, hash] of [['first', '1111111111111111'], ['second', '2222222222222222']]) {
      const declarations = snapshot('portable', { applicationName, environment, image: http.image }).predictedResources;
      const [app, target, source] = declarations.map(({ type, properties }) =>
        resource(type.split('@')[0], properties.name, properties.properties));
      for (const r of [target, source]) {
        assert.equal(r.properties.application, "[reference('app').id]");
        r.properties.application = app.id;
      }
      const destination = source.properties.rules[0].destinationContainer;
      assert.equal(destination.resourceId, "[reference('server').id]");
      destination.resourceId = target.id;
      const kube = r => snapshot(`kubernetes-${r.type.split('/')[1]}`, { context: {
        application: { id: app.id, name: app.name }, environment: { id: environment },
        resource: r, runtime: { kubernetes: { namespace: 'demo' } },
      } });
      const workload = kube(target);
      const service = workload.predictedResources.find(r => r.type === 'core/Service@v1').properties;
      assert.equal(service.spec.type, 'ClusterIP');
      assert.deepEqual(service.spec.ports.map(p => [p.port, p.protocol, p.appProtocol]), [[9000, 'TCP', undefined], [8080, 'TCP', 'http']]);
      const [tcp] = kube(source).predictedResources;
      assert.equal(tcp.type, 'gateway.networking.k8s.io/TCPRoute@v1alpha2');
      assert.deepEqual(tcp.properties.spec.rules[0].backendRefs, [{ name: service.metadata.name, port: 9000 }]);
      const member = { ...source, revision: 'one', apiVersion: '2025-08-01-preview' };
      const result = recipe({ ...target, incomingReferences: [member] }, entries, hash);
      assert.equal(result.predictedResources.length, 1);
      const [owner] = result.predictedResources;
      const ingress = owner.properties.configuration.ingress;
      assert.equal(ingress.transport, 'auto');
      assert.equal(ingress.targetPort, 8080);
      assert.equal(ingress.external, false);
      assert.deepEqual(ingress.additionalPortMappings, [{ targetPort: 9000, exposedPort: 9000, external: false }]);
      assert.equal(result.outputs.result.delegatedOutputs[0].id, source.id);
      const [after] = recipe({ ...target, incomingReferences: [] }, entries, hash).predictedResources;
      assert.equal(after.id, owner.id);
      assert.deepEqual(after.properties.configuration.ingress, { ...ingress, additionalPortMappings: [] });
      ids.add(owner.id);
    }
    assert.equal(ids.size, 2);
  });

  await t.test('one pack delegates only TCP and reconciles the complete owner without changing HTTP', () => {
    const type = 'Radius.Compute/routes';
    const server = workload('tcp-server', { containers: {
      cache: { image: http.image, ports: { main: { containerPort: 6379 }, other: { containerPort: 6380 } } },
      queue: { image: http.image, ports: { main: { containerPort: 9000 } } },
    } });
    const policy = [
      { targetPort: 6379, exposedPort: 16379 },
      { targetPort: 6380, exposedPort: 16380 },
      { targetPort: 9000 },
    ];
    const params = { ...options, allowHttpRoutes: true, tcpIngress: policy };
    const entries = pack(params);
    assert.equal(recipes[type].delegateWhen, undefined);
    assert.equal(recipes[server.type].acceptsDelegationFrom, undefined);
    assert.deepEqual(entries[type].delegateWhen, { property: 'kind', equals: 'TCP', delegatesTo: server.type });
    assert.equal(entries[type].source, recipes[type].source);
    assert.deepEqual(entries[server.type].acceptsDelegationFrom, [type]);
    assert.deepEqual(entries[type].parameters.tcpIngress, entries[server.type].parameters.tcpIngress);
    assert.throws(() => pack({ ...params, tcpIngress: [...policy, { targetPort: 6379, exposedPort: 1234 }] }), /unique/);
    const member = (name, containerName, containerPort) => ({
      ...resource(type, name, { kind: 'TCP', environment, application: applicationId, rules: [{
        matches: [], destinationContainer: { resourceId: server.id, containerName, containerPort },
      }] }), revision: `revision-${name}`, apiVersion: '2025-08-01-preview',
    });
    const cache = member('cache', 'cache', 6379);
    const queue = member('queue', 'queue', 9000);
    const alias = member('alias', 'cache', 6379);
    const render = (incomingReferences, overrides = entries) => recipe({ ...server, incomingReferences }, overrides);
    const sharedPort = pack({ ...params, tcpIngress: [{ targetPort: 6379, exposedPort: 9000 }, { targetPort: 9000 }] });
    assert.equal(render([cache, alias], sharedPort).predictedResources[0].properties.configuration.ingress.exposedPort, 9000);
    assert.throws(() => render([cache, queue], sharedPort), /unique exposed ports/);
    assert.throws(() => recipe(server, entries), /requires incomingReferences/);
    assert.throws(() => recipe({ ...workload('no-policy', { containers: { cache: { image: http.image } } }), incomingReferences: [cache] }), /not enabled/);
    assert.throws(() => render([cache], pack({ ...params, allowHttpRoutes: false, externalIngressContainerId: server.id })), /internal/);
    assert.throws(() => render([cache], pack({ ...params, tcpIngress: [{ targetPort: 9000 }] })), /rules\[0\].*6379.*not allowed/);
    assert.throws(() => render([{ ...cache, id: cache.id.replace('/test/', '/other/') }]), /target Radius group/);
    assert.throws(() => render([{ ...cache, properties: { ...cache.properties, application: `${applicationId}-other` } }]), /target application/);
    const initial = render([queue, cache, alias]);
    const [app] = initial.predictedResources;
    const host = `${app.name}.internal.example.invalid`;
    assert.deepEqual(initial.outputs.result.resources, [app.id]);
    assert.deepEqual(initial.outputs.result.values.hosts, { cache: host, queue: host });
    assert.deepEqual(initial.outputs.result.delegatedOutputs, [queue, cache, alias].map(({ id, revision }, i) => ({
      id, revision, values: { listener: { hostname: host, port: i ? 16379 : 9000, protocol: 'TCP' } },
    })));
    assert.deepEqual(app.properties.configuration.ingress, {
      transport: 'tcp', external: false, targetPort: 6379, exposedPort: 16379,
      additionalPortMappings: [{ external: false, targetPort: 9000, exposedPort: 9000 }],
    });
    assert.deepEqual(render([cache, queue]).predictedResources, [app]);
    const updated = render([member('cache', 'cache', 6380), queue]);
    assert.equal(updated.outputs.result.delegatedOutputs[0].values.listener.port, 16380);
    assert.deepEqual(updated.predictedResources[0].properties.template, app.properties.template);
    assert.equal(render([queue]).predictedResources[0].properties.configuration.ingress.targetPort, 9000);
    const last = render([]);
    assert.equal(last.predictedResources[0].id, app.id);
    assert.equal(last.predictedResources[0].properties.configuration.ingress, null);
    assert.deepEqual(last.outputs.result.values.hosts, {});
    assert.deepEqual(last.outputs.result.delegatedOutputs, []);
    const ordinary = workload('plain', { containers: { web: { ...http, ports: { api: { containerPort: 8080, appProtocol: 'http' } } } } });
    const [httpOnly] = recipe(ordinary).predictedResources;
    httpOnly.properties.configuration.ingress.additionalPortMappings = [];
    assert.deepEqual(recipe({ ...ordinary, incomingReferences: [] }, entries).predictedResources, [httpOnly]);
    const single = workload('single', { containers: { cache: { image: http.image, ports: { http: { containerPort: 6379 } } } } });
    assert.equal(recipe({ ...single, incomingReferences: [] }, entries).predictedResources[0].properties.configuration.ingress, null);
    for (const [mutate, error] of [
      [r => { r.matches = [{ httpPath: '/' }]; }, /cache rules\[1\].*matches/],
      [r => { r.destinationContainer.resourceId += '-other'; }, /cache rules\[1\].*another/],
      [r => { r.destinationContainer.containerPort = 6380; }, /cache rules\[1\].*different/],
    ]) {
      const invalid = structuredClone(cache);
      invalid.properties.rules.push(structuredClone(invalid.properties.rules[0]));
      mutate(invalid.properties.rules[1]);
      assert.throws(() => render([invalid]), error);
    }
    assert.throws(() => render([member('other', 'cache', 9000)]), /declared TCP port/);
    assert.throws(() => render([{ ...cache, revision: '' }]), /revision/);
    assert.throws(() => render([{ ...cache, properties: { ...cache.properties, environment: 'other' } }]), /target application/);
    const ports = entries[server.type].parameters.tcpIngress;
    for (const exposedPort of [0, 80, 443, 36985, 65536, 9000]) {
      ports[0].exposedPort = exposedPort;
      assert.throws(() => render([cache, queue]), /reserved|unique/);
    }
    ports[0].exposedPort = 16379;
    const members = [];
    for (let i = 0; i < 7; i++) {
      const targetPort = 10000 + i;
      server.properties.containers.cache.ports[`p${i}`] = { containerPort: targetPort };
      ports.push({ targetPort });
      members.push(member(`alias-${i}`, 'cache', targetPort));
    }
    assert.equal(render(members.slice(0, 6)).predictedResources[0].properties.configuration.ingress.additionalPortMappings.length, 5);
    assert.throws(() => render(members), /six distinct/);
    server.properties.containers.cache.ports.http = { containerPort: 8080, appProtocol: 'http' };
    for (const count of [0, 1, 5]) {
      const mixed = render(members.slice(0, count));
      const ingress = mixed.predictedResources[0].properties.configuration.ingress;
      assert.equal(ingress.transport, 'auto');
      assert.equal(ingress.targetPort, 8080);
      assert.equal(ingress.external, false);
      assert.equal(ingress.additionalPortMappings.length, count);
      assert.deepEqual(mixed.outputs.result.values.hosts, { cache: host });
    }
    assert.throws(() => render(members.slice(0, 6)), /five extra/);
    server.properties.replicas = 0;
    assert.throws(() => render([cache]), /at least one replica/);
    delete server.properties.replicas;
    ports.push({ targetPort: 8080 });
    assert.throws(() => render([member('web', 'cache', 8080)]), /not its HTTP port/);
    server.properties.containers.queue.ports.web = { containerPort: 8081, appProtocol: 'http' };
    assert.throws(() => render([cache]), /at most one HTTP/);
  });

  const serviceBus = { sku: 'Standard', topicStatus: 'Active', subscriptions: { subscriber: { status: 'Active', requiresSession: false } } };
  const brokerType = 'Radius.Dapr/pubSubBrokers';
  const withBus = (entries, reads = serviceBus) => ({
    ...entries, [brokerType]: { ...entries[brokerType], parameters: { ...entries[brokerType].parameters, serviceBus: reads } },
  });
  await t.test('scope an opt-in Service Bus component to one topic, existing subscriptions and approved clients', () => {
    assert.equal(recipes[brokerType], undefined);
    assert.equal(recipes[web.type].parameters.daprPubSub, undefined);
    const [broker, client] = componentPair(brokerType, 'broker', 'subscriber', 8081);
    const binding = {
      environmentId: environment, applicationId, brokerId: broker.id, consumers: { subscriber: client.id },
      namespaceName: 'fixture-bus', topicName: 'radius-test', identityName: 'bus-client',
    };
    const entries = pack({ ...options, daprPubSub: binding });
    assert.equal(Object.keys(entries).length, 5);
    const render = (props = {}, reads = serviceBus) => recipe({ ...broker, properties: { ...broker.properties, ...props } }, withBus(entries, reads));
    const result = render();
    const { values, resources } = result.outputs.result;
    const [component] = result.predictedResources;
    assert.equal(result.predictedResources.length, 1);
    assert.deepEqual(resources, [`${acaEnvironmentId}/daprComponents/${values.componentName}`]);
    assert.equal(component.id, resources[0]);
    assert.deepEqual(component.properties, {
      componentType: 'pubsub.azure.servicebus.topics', version: 'v1', ignoreErrors: false, scopes: ['subscriber'],
      metadata: [
        { name: 'namespaceName', value: 'fixture-bus.servicebus.windows.net' },
        { name: 'azureClientId', value: clientId }, { name: 'disableEntityManagement', value: 'true' },
        { name: 'allowedTopics', value: binding.topicName },
      ],
    });
    assert.deepEqual(render({}, { ...serviceBus, sku: 'Premium' }).outputs, result.outputs);
    const two = pack({ ...options, daprPubSub: { ...binding, consumers: { ...binding.consumers, worker: web.id } } });
    const subscriptions = { ...serviceBus.subscriptions, worker: { status: 'Active', requiresSession: false } };
    const multiple = () => recipe({ ...broker, properties: { ...broker.properties, scopes: ['worker', 'subscriber'] } },
      withBus(two, { ...serviceBus, subscriptions }));
    assert.deepEqual(multiple().predictedResources[0].properties.scopes, ['subscriber', 'worker']);
    subscriptions.worker.status = 'Disabled';
    assert.throws(multiple, /active, non-session subscription/);
    for (const [changes, error] of [
      [{ sku: 'Basic' }, /Standard or Premium/],
      [{ topicStatus: 'Disabled' }, /topic must be active/],
      [{ subscriptions: { subscriber: { status: 'Active', requiresSession: true } } }, /non-session/],
      [{ subscriptions: { subscriber: { status: 'Active', forwardTo: 'other' } } }, /without forwarding/],
    ]) assert.throws(() => render({}, { ...serviceBus, ...changes }), error);
    for (const [changes, error] of [
      [{ topicName: 'demo,other' }, /single Service Bus topic/],
      [{ topicName: '*' }, /single Service Bus topic/],
      [{ namespaceName: 'sb://fixture-bus' }, /namespace name/],
      [{ brokerId: `${broker.id}-other` }, /platform binding/],
    ]) {
      const invalid = withBus(entries);
      invalid[brokerType].parameters.daprPubSub = { ...binding, ...changes };
      assert.throws(() => recipe(broker, invalid), error);
    }
    assert.throws(() => render({ scopes: [] }), /distinct Dapr scopes/);
    assert.throws(() => render({ scopes: ['another'] }), /distinct Dapr scopes/);
    assert.throws(() => render({ metadata: { disableEntityManagement: { value: 'false' } } }), /platform-managed/);
    assert.throws(() => render({ componentType: 'pubsub.redis' }), /platform-managed/);

    broker.properties.componentName = values.componentName;
    broker.properties.status = { computedValues: values };
    client.connections = { broker };
    const consumer = () => recipe(client, entries).predictedResources[0];
    const app = consumer();
    const name = 'CONNECTION_BROKER_COMPONENTNAME';
    const { configuration, template } = app.properties;
    assert.deepEqual(app.identity.userAssignedIdentities, { [`${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/bus-client`]: {} });
    assert.deepEqual(template.containers[0].env, [{ name, value: values.componentName }]);
    assert.deepEqual(template.scale, { minReplicas: 1, maxReplicas: 1 });
    assert.equal(configuration.ingress.external, false);
    assert.equal(configuration.ingress.targetPort, 8080);
    assert.equal(configuration.dapr.appPort, 8081);
    delete client.properties.containers.client.ports;
    const subscriber = consumer();
    assert.equal(subscriber.properties.configuration.ingress, null);
    assert.deepEqual(subscriber.properties.configuration.dapr, configuration.dapr);
    assert.deepEqual(subscriber.identity, app.identity);
    assert.deepEqual(subscriber.properties.template, template);
    client.properties.connections.broker.disableDefaultEnvVars = true;
    assert.deepEqual(consumer().properties.template.containers[0].env, []);
    client.properties.connections.broker.disableDefaultEnvVars = false;
    client.properties.containers.client.env = { [name]: { value: 'override' } };
    assert.deepEqual(consumer().properties.template.containers[0].env, [{ name, value: 'override' }]);
    for (const [object, key, value, error] of [
      [client.properties, 'extensions', {}, /enabled sidecar/],
      [client, 'id', `${client.id}-other`, /platform-approved/],
      [client.properties, 'recipe', { parameters: { daprPubSub: {} } }, /cannot override/],
      [values, 'topicName', 'another', /backing service/],
      [values, 'namespaceName', 'other-bus', /backing service/],
      [values, 'userAssignedIdentityId', 'other', /identity/],
      [values, 'acaEnvironmentId', 'elsewhere', /ACA environment/],
      [values, 'scopes', ['another'], /deployed Dapr scopes/],
    ]) {
      const original = object[key];
      object[key] = value;
      assert.throws(consumer, error);
      if (original === undefined) delete object[key];
      else object[key] = original;
    }
  });

  const db = { port: 10000, clientProtocol: 'Encrypted', clusteringPolicy: 'EnterpriseCluster' };
  const host = 'amr-demo.eastus.redis.azure.net';
  const withRedis = (entries, type, reads = {}) => ({
    ...entries, [type]: { ...entries[type], parameters: { ...entries[type].parameters, host, db, ...reads } },
  });

  function sample(name, params = {}) {
    const [app, ...resources] = snapshot(name, { environment, ...params }).predictedResources.map(r =>
      resource(r.type.split('@')[0], r.properties.name, r.properties.properties));
    assert.equal(app.type, 'Radius.Core/applications');
    assert.equal(app.properties.environment, environment);
    for (const r of resources) {
      assert.equal(r.properties.application, "[reference('app').id]");
      r.properties.application = app.id;
      assert.equal(r.properties.environment, environment);
      assert.notEqual(r.type, 'Radius.Compute/routes');
    }
    return [app, ...resources];
  }

  function checkFrontend(app, target, entries) {
    assert.equal(target.name, `${app.name}-frontend`);
    const result = recipe(target, entries, 'fedcba9876543210');
    const [deployed] = result.predictedResources;
    assert.equal(deployed.properties.configuration.ingress.external, false);
    assert.equal(deployed.properties.configuration.ingress.targetPort, 8080);
    assert.deepEqual(result.outputs.result.values.hosts, { frontend: `${deployed.name}.internal.example.invalid` });
    return deployed;
  }

  await t.test('Picture Analysis renders four isolated apps, two scoped Blob bindings and directional Service Bus access', () => {
    const blobType = 'Radius.Dapr/blobBindings';
    const env = { GROUP: 'test', SUBSCRIPTION: subscription, AZURE_RG: 'test', ACA_ENV: 'shared', ACR: 'example.azurecr.io',
      PULL_ID: `${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/pull`, STORAGE_ACCOUNT: 'imagestore',
      FILE_IDENTITY: 'files', NOTIFICATION_IDENTITY: 'notices', BUS_IDENTITY: 'events', VAULT_IDENTITY: 'reader',
      BUS_NAMESPACE: 'events-test', VAULT_NAME: 'vision-test' };
    const inputs = { acrLoginServer: env.ACR, visionAccountName: 'vision-test',
      images: Object.fromEntries(['gateway', 'computerVision', 'fileService', 'notification']
        .map((key, index) => [key, `private/${key.toLowerCase()}@sha256:${String(index).repeat(64)}`])) };
    const [app, ...resources] = sample('picture-analysis', inputs);
    const approved = picture.bindings(env);
    for (const binding of [approved.daprStore, approved.daprPubSub, ...approved.daprBlobBindings]) binding.environmentId = environment;
    assert.equal(approved.daprStore.applicationId, app.id);
    assert.equal(recipes[blobType], undefined);
    const config = { ...options, ...cliDefaults, ...approved };
    const entries = pack(config);
    const broker = resources.find(r => r.type === brokerType);
    const subscriptions = { computervision: { status: 'Active' }, notification: { status: 'Active' } };
    const scoped = withBus(entries, { ...serviceBus, subscriptions });
    scoped[blobType].parameters.blobAccess = 'None';
    const symbols = {};
    const deployedComponents = [];
    const deployedApps = [];
    const names = { 'file-entry-storage-binding': 'files', 'notification-storage': 'notifications', messagebus: 'bus',
      secretstore: 'vault', 'file-service': 'fileService', notification: 'notification', computervision: 'vision', gateway: 'gateway' };
    for (const r of resources) symbols[names[r.name]] = r;
    assert.equal(resources.length, 8);
    for (const component of resources.filter(r => r.type.startsWith('Radius.Dapr/'))) {
      const result = recipe(component, scoped);
      const [deployed] = result.predictedResources;
      // ARM snapshots include the parent in the child name; the ACA list returns the leaf.
      deployedComponents.push({ ...deployed, name: deployed.name.split('/').pop() });
      assert.equal(result.predictedResources.length, 1);
      assert.deepEqual(result.outputs.result.resources, [`${acaEnvironmentId}/daprComponents/${component.name}`]);
      const values = result.outputs.result.values;
      const metadata = Object.fromEntries(deployed.properties.metadata.map(m => [m.name, m.value]));
      assert.equal(values.componentName, component.name);
      assert.deepEqual(deployed.properties.scopes.toSorted(), component.properties.scopes.toSorted());
      assert.equal(metadata.azureClientId, clientId);
      if (component.type === blobType) {
        const file = component === symbols.files;
        assert.equal(deployed.properties.componentType, 'bindings.azure.blobstorage');
        assert.deepEqual(metadata, { accountName: 'imagestore', containerName: file ? 'file-entry' : 'notification-storage',
          decodeBase64: String(file), disableEntityManagement: 'true', azureClientId: clientId });
      } else if (component === broker) {
        assert.equal(metadata.allowedTopics, 'message-received,notification-received');
        assert.equal(metadata.protectedTopics, metadata.allowedTopics);
        assert.equal(metadata.publishingScopes, 'computervision=notification-received;gateway=message-received;notification=');
        assert.equal(metadata.subscriptionScopes, 'computervision=message-received;gateway=;notification=notification-received');
        assert.equal(metadata.disableEntityManagement, 'true');
      } else {
        assert.equal(metadata.vaultName, 'vision-test');
        assert.deepEqual(deployed.properties.scopes, ['computervision']);
      }
      component.properties.componentName = values.componentName;
      component.properties.status = { computedValues: values };
    }
    const roles = { gateway: ['events'], 'file-service': ['files'], computervision: ['events', 'reader'], notification: ['events', 'notices'] };
    for (const client of resources.filter(r => r.type === web.type)) {
      client.connections = {};
      for (const [alias, connection] of Object.entries(client.properties.connections)) {
        const target = symbols[connection.source.match(/reference\('(\w+)'\)/)[1]];
        assert.ok(connection.disableDefaultEnvVars);
        connection.source = target.id;
        client.connections[alias] = target;
      }
      const hash = require('./validation/ownership').suffix({
        c: { rg: scope.split('/providers')[0] }, appId: app.id, envId: environment, prefix,
      }, client.type, client.name);
      const result = recipe(client, scoped, hash);
      const [aca] = result.predictedResources;
      const { configuration, template } = aca.properties;
      const [service] = template.containers;
      assert.deepEqual(Object.keys(aca.identity.userAssignedIdentities).map(id => id.split('/').pop()).sort(), ['pull', ...roles[client.name]].sort());
      assert.deepEqual(configuration.identitySettings, [{ identity: env.PULL_ID, lifecycle: 'None' }]);
      assert.deepEqual(configuration.registries, [{ server: env.ACR, identity: env.PULL_ID }]);
      assert.deepEqual(configuration.dapr, { enabled: true, appId: client.name, appProtocol: 'http', appPort: 8080 });
      if (client.name === 'gateway') {
        assert.equal(configuration.ingress.external, false);
        assert.equal(configuration.ingress.targetPort, 8080);
        configuration.ingress.fqdn = `${aca.name}.internal.private.example.azurecontainerapps.io`;
      } else {
        assert.equal(configuration.ingress, null);
        assert.deepEqual(result.outputs.result.values.hosts, {});
      }
      assert.equal(template.containers.length, 1);
      assert.deepEqual(template.scale, { minReplicas: 1, maxReplicas: 1 });
      assert.deepEqual(service.volumeMounts, []);
      assert.deepEqual(template.volumes, []);
      assert.ok(service.image.startsWith(`${env.ACR}/private/`));
      assert.deepEqual(service.probes.map(p => [p.type, p.httpGet.path, p.httpGet.port]),
        [['Readiness', '/health', 8080], ['Liveness', '/health', 8080]]);
      assert.deepEqual(Object.fromEntries(service.env.map(v => [v.name, v.value])), { ASPNETCORE_HTTP_PORTS: '8080',
        ...(client === symbols.vision ? { COGNITIVE_SERVICE_URL: 'https://vision-test.cognitiveservices.azure.com/' } : {}) });
      assert.deepEqual(result.outputs.result.resources, [aca.id]);
      deployedApps.push({ ...aca, properties: { ...aca.properties, provisioningState: 'Succeeded',
        latestRevisionName: `${aca.name}--first`, latestReadyRevisionName: `${aca.name}--first` } });
    }
    const inspect = () => picture.checkIsolation(deployedComponents, deployedApps, [], approved, false, () => clientId);
    assert.match(inspect(), /^ca-[a-f0-9]{16}\.internal\./);
    const topicScope = deployedComponents.find(c => c.name === 'messagebus').properties.metadata.find(m => m.name === 'publishingScopes');
    const original = topicScope.value;
    topicScope.value = 'notification=message-received';
    assert.throws(inspect, /Component settings/);
    topicScope.value = original;
    const worker = deployedApps.find(a => a.properties.configuration.dapr.appId === 'file-service');
    worker.identity.userAssignedIdentities[`${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/reader`] = {};
    assert.throws(inspect, /owned, ready/);
    delete worker.identity.userAssignedIdentities[`${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/reader`];
    worker.properties.configuration.ingress = { external: true };
    assert.throws(inspect, /listener/);
    assert.throws(() => sample('picture-analysis', { ...inputs, images: { ...inputs.images, gateway: 'repo:latest' } }), /SHA-256/);
    assert.throws(() => sample('picture-analysis', { ...inputs, visionAccountName: 'https://example.invalid' }), /Vision account/);
    assert.throws(() => pack({ ...config, reservedDaprEnvironmentId: '' }), /reserved private/);
    assert.throws(() => pack({ ...config, allowHttpRoutes: true }), /reserved private/);
    assert.throws(() => pack({ ...config, daprStore: { ...approved.daprStore, componentName: 'messagebus' } }), /distinct/);
    assert.throws(() => pack({ ...config, daprBlobBindings: [approved.daprBlobBindings[0], approved.daprBlobBindings[0]] }), /distinct/);
    assert.throws(() => picture.bindings({ ...env, BUS_IDENTITY: env.FILE_IDENTITY }), /distinct/);
    const invalid = structuredClone(scoped);
    invalid[blobType].parameters.blobAccess = 'Blob';
    assert.throws(() => recipe(symbols.files, invalid), /private Blob/);
    for (const [object, key, value, target, error] of [
      [symbols.files.properties, 'scopes', ['gateway'], symbols.files, /distinct Dapr scopes/],
      [symbols.files.properties, 'recipe', { parameters: { daprBlobBindings: [] } }, symbols.files, /overrides/],
      [symbols.files.properties.status.computedValues, 'decodeBase64', false, symbols.fileService, /backing service/],
      [symbols.files.properties.status.computedValues, 'componentName', 'other', symbols.files, /rename/],
      [symbols.notification.properties, 'recipe', { parameters: { daprBlobBindings: [] } }, symbols.notification, /override/],
      [symbols.gateway.properties, 'recipe', { parameters: { externalIngressContainerId: symbols.gateway.id } }, symbols.gateway, /override/],
      [subscriptions.notification, 'status', 'Disabled', broker, /active, non-session/],
      [scoped[brokerType].parameters.daprPubSub, 'topicName', 'extra', broker, /either topicName/],
      [scoped[brokerType].parameters.daprPubSub.topics['message-received'], 'publishers', ['other'], broker, /distinct approved/],
    ]) {
      const saved = object[key];
      object[key] = value;
      assert.throws(() => recipe(target, scoped), error);
      if (saved === undefined) delete object[key];
      else object[key] = saved;
    }
  });

  await t.test('Voting uses one replica and one HTTP entry point, with database credentials limited to three containers', () => {
    const [app, dbSecret, target] = sample('voting', { postgresPassword: token });
    assert.equal(dbSecret.properties.data.password.value, "[parameters('postgresPassword')]");
    dbSecret.properties.data.password.value = token;
    const { values } = recipe(dbSecret).outputs.result;
    assert.equal(target.properties.connections.credentials.source, "[reference('credentials').id]");
    target.properties.connections.credentials.source = dbSecret.id;
    target.connections = { credentials: { ...dbSecret, properties: { status: { computedValues: values } } } };
    const deployed = checkFrontend(app, target, recipes);
    const { configuration, template } = deployed.properties;
    assert.deepEqual(template.scale, { minReplicas: 1, maxReplicas: 1 });
    assert.equal(configuration.secrets.length, 1);
    assert.equal(configuration.secrets[0].keyVaultUrl, values.keyVaultUrls.password);
    assert.ok(!JSON.stringify(deployed).includes(token));
    const services = Object.fromEntries(template.containers.map(c => [c.name, c]));
    assert.deepEqual(Object.keys(services).sort(), ['db', 'frontend', 'redis', 'result', 'vote', 'worker']);
    for (const c of template.containers) {
      const refs = c.env.filter(e => e.secretRef);
      assert.deepEqual(refs, ['db', 'result', 'worker'].includes(c.name)
        ? [{ name: 'POSTGRES_PASSWORD', secretRef: configuration.secrets[0].name }] : []);
    }
    const env = (service, key) => services[service].env.find(e => e.name === key)?.value;
    for (const service of ['vote', 'worker']) assert.ok(['localhost', '127.0.0.1'].includes(env(service, 'REDIS_HOST')));
    for (const service of ['worker', 'result']) assert.equal(env(service, 'POSTGRES_HOST'), '127.0.0.1');
    assert.ok(services.db.args.includes('listen_addresses=127.0.0.1'));
    assert.deepEqual(services.redis.args.slice(-2), ['--bind', '127.0.0.1']);
    const [proxy] = services.frontend.args;
    assert.match(proxy, /@vote path \/ \/static\/\*[\s\S]+reverse_proxy 127\.0\.0\.1:80\b/);
    assert.match(proxy, /@results path \/results \/results\/\s+rewrite @results \/index\.html/);
    assert.ok(proxy.includes(`reverse_proxy 127.0.0.1:${env('result', 'PORT')}`));
  });

  await t.test('Radius Dapr invokes the backend by app ID and grants only the backend access to orders', () => {
    const [app, orders, backend, ui] = sample('radius-dapr');
    const entries = pack({ ...options, ...cliDefaults, daprStateStore: {
      environmentId: environment, applicationId: app.id, storeId: orders.id, consumers: { 'dapr-backend': backend.id },
      redisName: 'amr-demo', identityName: 'state-writer',
    } });
    assert.equal(Object.keys(entries).length, 5);
    const { values } = recipe(orders, withRedis(entries, orders.type)).outputs.result;
    assert.deepEqual(values.scopes, ['dapr-backend']);
    assert.equal(backend.properties.connections.orders.source, "[reference('orders').id]");
    backend.properties.connections.orders.source = orders.id;
    orders.properties.status = { computedValues: values };
    orders.properties.componentName = values.componentName;
    backend.connections = { orders };
    const result = recipe(backend, entries);
    const [service] = result.predictedResources;
    const { configuration, template } = service.properties;
    assert.deepEqual(configuration.dapr, { enabled: true, appId: 'dapr-backend', appPort: 3000, appProtocol: 'http' });
    assert.equal(configuration.ingress.external, false);
    assert.equal(configuration.ingress.targetPort, 3000);
    assert.deepEqual(template.containers[0].env, [
      { name: 'DAPR_HTTP_PORT', value: '3500' }, { name: 'CONNECTION_ORDERS_COMPONENTNAME', value: values.componentName },
    ]);
    assert.deepEqual(Object.keys(service.identity.userAssignedIdentities), [values.userAssignedIdentityId]);
    assert.equal(ui.properties.connections.backend.source, "[reference('backend').id]");
    ui.properties.connections.backend.source = backend.id;
    backend.properties.hosts = result.outputs.result.values.hosts;
    ui.connections = { backend };
    const front = checkFrontend(app, ui, entries);
    assert.equal(front.identity.type, 'None');
    assert.deepEqual(front.properties.configuration.dapr, { enabled: true, appId: 'dapr-frontend', appPort: 8080, appProtocol: 'http' });
    assert.deepEqual(front.properties.template.containers[0].env, [
      { name: 'ASPNETCORE_URLS', value: 'http://*:8080' }, { name: 'CONNECTION_BACKEND_APPID', value: configuration.dapr.appId },
    ]);
    ui.properties.connections.orders = { source: orders.id };
    ui.connections.orders = orders;
    assert.throws(() => recipe(ui, entries), /platform-approved/);
  });

  await t.test('live fixtures isolate the two targets, scaling rules, probes, and optional storage', () => {
    const setup = snapshot('setup', { environment }).predictedResources;
    assert.deepEqual(setup.map(r => r.properties.name), ['aca-check']);
    const storage = snapshot('setup', { environment, firstKey: randomUUID(), secondKey: randomUUID() }).predictedResources;
    assert.deepEqual(storage.map(r => r.properties.name), ['aca-check', 'check-keys', 'check-left', 'check-right']);
    const image = 'example.invalid/node:24';
    function fixture(mode, target = 'primary') {
      const [rendered] = snapshot('workload', { environment, image, target, mode, failUntil: 123 }).predictedResources;
      return rendered.properties.properties;
    }
    const peer = fixture('fixed', 'peer');
    assert.equal(peer.connections, undefined);
    assert.deepEqual(Object.keys(peer.containers), ['web']);
    for (const mode of ['cpu', 'memory', 'http', 'headless', 'unhealthy', 'unready']) {
      const properties = fixture(mode);
      const app = recipe(workload('primary', properties)).predictedResources[0].properties;
      assert.equal(app.configuration.ingress === null, mode === 'headless');
      assert.equal(app.template.scale.minReplicas, mode === 'http' ? 0 : 1);
      if (['cpu', 'memory', 'http'].includes(mode)) {
        assert.equal(app.template.scale.maxReplicas, 2);
        assert.deepEqual(app.template.scale.rules.map(r => r.name), [mode]);
      }
      assert.deepEqual(app.template.containers[0].probes.map(p => p.httpGet.path), ['/ready', '/live']);
    }
    const mounted = fixture('storage');
    assert.deepEqual(Object.keys(mounted.volumes).sort(), ['left', 'right']);
    assert.equal(mounted.connections.keys.disableDefaultEnvVars, true);
    assert.deepEqual(Object.keys(mounted.containers).sort(), ['init-10', 'init-20', 'web']);
    for (const spec of Object.values(mounted.containers)) {
      assert.deepEqual(spec.volumeMounts.map(m => m.mountPath), ['/left', '/right']);
      assert.equal(Boolean(spec.env.FIRST && spec.env.SECOND), !spec.initContainer);
    }
    assert.throws(() => fixture('seed', 'peer'), /on primary only/);
    const [route] = snapshot('route', { environment, routeName: 'check-one', includePeer: true }).predictedResources;
    assert.deepEqual(route.properties.properties.rules.map(r => [r.matches[0].httpPath, r.destinationContainer.resourceId]), [
      ['/', "[reference('primary').id]"], ['/peer', "[reference('peer').id]"],
    ]);
  });

  await t.test('bind a scoped, private configuration reader without enabling state or exposing Redis settings', () => {
    assert.equal(recipes[configType], undefined);
    assert.equal(recipes[web.type].parameters.daprConfigurationStore, undefined);
    const [store, client] = componentPair(configType, 'config', 'config-reader');
    const binding = {
      environmentId: environment, applicationId, storeId: store.id, consumers: { 'config-reader': client.id },
      redisName: 'amr-demo', identityName: 'config-reader',
    };
    const entries = pack({ ...options, daprConfigurationStore: binding });
    assert.equal(Object.keys(entries).length, 5);
    assert.equal(entries['Radius.Dapr/stateStores'], undefined);
    const render = (changes = {}, reads = {}) => recipe({ ...store, properties: { ...store.properties, ...changes } },
      withRedis(entries, configType, reads));
    const result = render();
    const { values, resources } = result.outputs.result;
    const [component] = result.predictedResources;
    assert.equal(result.predictedResources.length, 1);
    assert.deepEqual(resources, [`${acaEnvironmentId}/daprComponents/${values.componentName}`]);
    assert.equal(component.id, resources[0]);
    assert.match(values.componentName, /^cfg-/);
    assert.deepEqual(component.properties, {
      componentType: 'configuration.redis', version: 'v1', ignoreErrors: false, scopes: ['config-reader'],
      metadata: [
        { name: 'redisHost', value: `${host}:10000` }, { name: 'redisType', value: 'node' },
        { name: 'enableTLS', value: 'true' }, { name: 'insecureSkipTLSVerify', value: 'false' },
        { name: 'useEntraID', value: 'true' }, { name: 'azureClientId', value: clientId },
      ],
    });
    assert.deepEqual(render({}, { db: { ...db, clusteringPolicy: 'NoCluster' } }).outputs, result.outputs);
    assert.throws(() => render({}, { db: { ...db, clusteringPolicy: 'OSSCluster' } }), /EnterpriseCluster or NoCluster/);
    assert.throws(() => render({}, { db: { ...db, clientProtocol: 'Plaintext' } }), /TLS on port/);
    assert.throws(() => render({}, { daprStateStore: binding }), /exactly the platform binding/);
    assert.throws(() => render({}, { daprConfigurationStore: { ...binding, storeId: `${prefix}/Radius.Dapr/stateStores/config` } }), /configurationStores/);
    assert.throws(() => render({ componentType: 'state.redis' }), /platform-managed/);
    assert.throws(() => render({ metadata: { enableTLS: { value: 'false' } } }), /platform-managed/);
    assert.throws(() => render({ scopes: [] }), /distinct Dapr scopes/);
    assert.throws(() => render({ application: 'another' }), /platform binding/);

    store.properties.componentName = values.componentName;
    store.properties.status = { computedValues: values };
    client.connections = { config: store };
    const consumer = () => recipe(client, entries).predictedResources[0];
    const app = consumer();
    const name = 'CONNECTION_CONFIG_COMPONENTNAME';
    assert.deepEqual(app.identity.userAssignedIdentities, { [`${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/config-reader`]: {} });
    assert.equal(app.properties.configuration.ingress.external, false);
    assert.deepEqual(app.properties.template.containers[0].env, [{ name, value: values.componentName }]);
    client.properties.connections.config.disableDefaultEnvVars = true;
    assert.deepEqual(consumer().properties.template.containers[0].env, []);
    client.properties.connections.config.disableDefaultEnvVars = false;
    client.properties.containers.client.env = { [name]: { value: 'explicit' } };
    assert.deepEqual(consumer().properties.template.containers[0].env, [{ name, value: 'explicit' }]);
    for (const [object, field, value, message] of [
      [client.properties, 'extensions', {}, /enabled sidecar/],
      [client, 'id', `${client.id}-other`, /platform-approved/],
      [client.properties, 'recipe', { parameters: { daprConfigurationStore: {} } }, /cannot override/],
      [values, 'userAssignedIdentityId', 'other', /identity/],
      [values, 'acaEnvironmentId', 'other', /ACA environment/],
      [values, 'scopes', ['other'], /deployed Dapr scopes/],
      [values, 'redisName', 'other', /backing service/],
    ]) {
      const original = object[field];
      object[field] = value;
      assert.throws(consumer, message);
      if (original === undefined) delete object[field];
      else object[field] = original;
    }
  });

  await t.test('use only an approved single-endpoint Managed Redis over verified TLS and Entra ID', () => {
    const type = 'Radius.Dapr/stateStores';
    assert.equal(recipes[type], undefined);
    assert.equal(recipes[web.type].parameters.daprStateStore, undefined);
    const [state, client] = componentPair(type, 'state', 'state-writer');
    const binding = {
      environmentId: environment, applicationId, storeId: state.id, consumers: { 'state-writer': client.id },
      redisName: 'amr-demo', identityName: 'state-writer',
    };
    const entries = pack({ ...options, daprStateStore: binding });
    assert.equal(Object.keys(entries).length, 5);
    assert.equal(entries['Radius.Dapr/secretStores'], undefined);
    const render = (props = {}, reads = {}) => recipe({ ...state, properties: { ...state.properties, ...props } },
      withRedis(entries, type, reads));
    const result = render();
    const [component] = result.predictedResources;
    const { values, resources } = result.outputs.result;
    const identity = `${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/${binding.identityName}`;
    assert.equal(result.predictedResources.length, 1);
    assert.deepEqual(resources, [`${acaEnvironmentId}/daprComponents/${values.componentName}`]);
    assert.equal(component.id, resources[0]);
    assert.equal(values.userAssignedIdentityId, identity);
    assert.deepEqual(component.properties, {
      componentType: 'state.redis', version: 'v1', ignoreErrors: false, scopes: ['state-writer'],
      metadata: [
        { name: 'redisHost', value: `${host}:10000` }, { name: 'redisType', value: 'node' },
        { name: 'enableTLS', value: 'true' }, { name: 'insecureSkipTLSVerify', value: 'false' },
        { name: 'useEntraID', value: 'true' }, { name: 'azureClientId', value: clientId },
      ],
    });
    assert.deepEqual(render({}, { db: { ...db, clusteringPolicy: 'NoCluster' } }).outputs, result.outputs);
    for (const [reads, error] of [
      [{ db: { ...db, clusteringPolicy: 'OSSCluster' } }, /EnterpriseCluster or NoCluster/],
      [{ db: { ...db, port: 6379 } }, /TLS on port/],
      [{ db: { ...db, clientProtocol: 'Plaintext' } }, /TLS on port/],
      [{ host: 'amr-demo.eastus.redis.azure.net.example.invalid' }, /regional redis/],
    ]) assert.throws(() => render({}, reads), error);
    for (const props of [{ componentType: 'state.other' }, { metadata: { enableTLS: { value: 'false' } } },
      { auth: { secretStore: 'untrusted' } }, { recipe: { parameters: { daprStateStore: {} } } }]) {
      assert.throws(() => render(props), /platform-managed/);
    }
    assert.throws(() => render({ scopes: [] }), /distinct Dapr scopes/);
    assert.throws(() => render({ environment: 'other' }), /platform binding/);
    assert.throws(() => render({}, { daprStateStore: { ...binding, storeId: `${state.id}-other` } }), /platform binding/);

    const connected = structuredClone(state);
    connected.properties.componentName = values.componentName;
    connected.properties.status = { computedValues: values };
    client.connections = { state: connected };
    const consumer = (pack = entries) => recipe(client, pack).predictedResources[0];
    const app = consumer();
    const name = 'CONNECTION_STATE_COMPONENTNAME';
    assert.deepEqual(app.identity.userAssignedIdentities, { [identity]: {} });
    assert.equal(app.properties.configuration.ingress.external, false);
    assert.deepEqual(app.properties.template.containers[0].env, [{ name, value: values.componentName }]);
    client.properties.connections.state.disableDefaultEnvVars = true;
    assert.deepEqual(consumer().properties.template.containers[0].env, []);
    client.properties.connections.state.disableDefaultEnvVars = false;
    client.properties.containers.client.env = { [name]: { value: 'explicit' } };
    assert.deepEqual(consumer().properties.template.containers[0].env, [{ name, value: 'explicit' }]);
    delete client.properties.containers.client.env;
    for (const [object, field, value, error] of [
      [client.properties, 'extensions', {}, /enabled sidecar/],
      [client, 'id', `${client.id}-other`, /platform-approved/],
      [client.properties, 'recipe', { parameters: { daprStateStore: {} } }, /cannot override/],
      [values, 'userAssignedIdentityId', `${identity}-other`, /identity/],
      [values, 'redisName', 'another-cache', /backing service/],
      [values, 'componentName', 'another-store', /component name/],
      [values, 'scopes', ['not-approved'], /deployed Dapr scopes/],
    ]) {
      const original = object[field];
      object[field] = value;
      assert.throws(consumer, error);
      if (original === undefined) delete object[field];
      else object[field] = original;
    }

    const vault = { ...binding, storeId: `${prefix}/Radius.Dapr/secretStores/second`, vaultName: 'kv-demo' };
    delete vault.redisName;
    const both = pack({ ...options, daprStateStore: binding, daprStore: vault });
    assert.equal(Object.keys(both).length, 6);
    const other = { ...structuredClone(state), id: vault.storeId, type: 'Radius.Dapr/secretStores', name: 'second' };
    const output = recipe(other, both).outputs.result.values;
    other.properties.status = { computedValues: output };
    other.properties.componentName = output.componentName;
    client.properties.connections.secrets = { source: other.id };
    client.connections.secrets = other;
    const combined = consumer(both);
    assert.deepEqual(combined.identity, app.identity);
    assert.deepEqual(combined.properties.template.containers[0].env, [
      { name: 'CONNECTION_SECRETS_COMPONENTNAME', value: output.componentName }, { name, value: values.componentName },
    ]);
    vault.identityName = 'vault-reader';
    const separate = pack({ ...options, daprStateStore: binding, daprStore: vault });
    other.properties.status.computedValues = recipe(other, separate).outputs.result.values;
    const separateApp = consumer(separate);
    assert.deepEqual(Object.keys(separateApp.identity.userAssignedIdentities).sort(),
      [identity, other.properties.status.computedValues.userAssignedIdentityId].sort());

    const brokerId = `${prefix}/${brokerType}/events`;
    const daprPubSub = { environmentId: environment, applicationId, brokerId, consumers: binding.consumers,
      namespaceName: 'fixture-bus', topicName: 'radius-test', identityName: binding.identityName };
    const all = pack({ ...options, daprStore: vault, daprStateStore: binding, daprPubSub });
    assert.equal(Object.keys(all).length, 7);
    const broker = { ...structuredClone(state), id: brokerId, name: 'events', type: brokerType };
    const bus = withBus(all, { ...serviceBus, subscriptions: { 'state-writer': { status: 'Active' } } });
    const brokerValues = recipe(broker, bus).outputs.result.values;
    broker.properties.componentName = brokerValues.componentName;
    broker.properties.status = { computedValues: brokerValues };
    client.properties.connections.events = { source: broker.id };
    client.connections.events = broker;
    const joined = consumer(all);
    assert.deepEqual(joined.identity, separateApp.identity);
    assert.deepEqual(joined.properties.template.containers[0].env, [
      ...combined.properties.template.containers[0].env,
      { name: 'CONNECTION_EVENTS_COMPONENTNAME', value: brokerValues.componentName },
    ]);

    const configId = `${prefix}/${configType}/${state.name}`;
    const four = pack({ ...options, daprStore: vault, daprStateStore: binding, daprPubSub,
      daprConfigurationStore: { ...binding, storeId: configId } });
    assert.equal(Object.keys(four).length, 8);
    const unchanged = recipe(state, withRedis(four, type));
    assert.deepEqual(unchanged.outputs, result.outputs);
    assert.deepEqual(unchanged.predictedResources, result.predictedResources);
    const config = { ...structuredClone(state), id: configId, type: configType };
    const configValues = recipe(config, withRedis(four, configType)).outputs.result.values;
    assert.match(values.componentName, /^st-/);
    assert.notEqual(configValues.componentName, values.componentName);
    client.properties.connections.config = { source: config.id };
    client.connections.config = config;
    config.properties.componentName = configValues.componentName;
    config.properties.status = { computedValues: configValues };
    const full = consumer(four);
    assert.deepEqual(full.identity, joined.identity);
    assert.deepEqual(full.properties.template.containers[0].env, [
      ...joined.properties.template.containers[0].env,
      { name: 'CONNECTION_CONFIG_COMPONENTNAME', value: configValues.componentName },
    ]);
    config.properties.componentName = values.componentName;
    config.properties.status.computedValues = values;
    assert.throws(() => consumer(four), /component name/);
  });

  await t.test('opt in to one owned Key Vault component and bind only the approved Dapr workload', () => {
    const type = 'Radius.Dapr/secretStores';
    assert.equal(Object.keys(recipes).length, 4);
    assert.equal(recipes[type], undefined);
    assert.equal(recipes[web.type].parameters.daprStore, undefined);
    const [store, client] = componentPair(type, 'store', 'vault-reader');
    const binding = {
      environmentId: environment, applicationId, storeId: store.id, consumers: { 'vault-reader': client.id },
      vaultName: 'kv-test', identityName: 'dapr-reader',
    };
    const entries = pack({ ...options, daprStore: binding });
    assert.equal(Object.keys(entries).length, 5);
    const result = recipe(store, entries);
    const [component] = result.predictedResources;
    const { resources, values } = result.outputs.result;
    assert.equal(result.predictedResources.length, 1);
    assert.deepEqual(resources, [`${acaEnvironmentId}/daprComponents/${values.componentName}`]);
    assert.equal(component.id, resources[0]);
    assert.deepEqual(component.properties, {
      componentType: 'secretstores.azure.keyvault', version: 'v1', ignoreErrors: false, scopes: ['vault-reader'],
      metadata: [{ name: 'vaultName', value: binding.vaultName }, { name: 'azureClientId', value: clientId }],
    });
    const identity = `${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/${binding.identityName}`;
    assert.equal(values.userAssignedIdentityId, identity);
    const connected = structuredClone(store);
    connected.properties.componentName = values.componentName;
    connected.properties.status = { computedValues: values };
    client.connections = { store: connected };
    const render = () => recipe(client, entries).predictedResources[0];
    const consumer = render();
    assert.deepEqual(consumer.identity.userAssignedIdentities, { [identity]: {} });
    assert.equal(consumer.properties.configuration.dapr.appId, 'vault-reader');
    const name = 'CONNECTION_STORE_COMPONENTNAME';
    assert.deepEqual(consumer.properties.template.containers[0].env, [{ name, value: values.componentName }]);
    assert.deepEqual(consumer.properties.configuration.secrets, []);
    assert.equal(consumer.properties.configuration.ingress.external, false);
    client.properties.connections.store.disableDefaultEnvVars = true;
    assert.deepEqual(render().properties.template.containers[0].env, []);
    client.properties.connections.store.disableDefaultEnvVars = false;
    client.properties.containers.client.env = { [name]: { value: 'override' } };
    assert.deepEqual(render().properties.template.containers[0].env, [{ name, value: 'override' }]);
    delete client.properties.containers.client.env;

    for (const [object, key, value, message] of [
      [client.properties, 'extensions', {}, /enabled sidecar/],
      [client.properties, 'connections', {}, /exactly one approved/],
      [client.properties.extensions.daprSidecar, 'appId', 'unapproved', /platform-approved/],
      [client, 'id', `${client.id}-other`, /platform-approved/],
      [client.properties, 'environment', 'another', /approved Radius application/],
      [client.properties, 'recipe', { parameters: { daprStore: {} } }, /cannot override/],
      [connected.properties, 'application', 'unrelated', /approved Radius application/],
      [connected.properties, 'scopes', [], /deployed Dapr scopes/],
      [values, 'scopes', ['other'], /deployed Dapr scopes/],
      [values, 'acaEnvironmentId', `${acaEnvironmentId}2`, /ACA environment/],
      [values, 'userAssignedIdentityId', `${identity}2`, /ACA environment and identity/],
      [values, 'componentName', 'unrelated', /component name/],
    ]) {
      const original = object[key];
      object[key] = value;
      assert.throws(render, message);
      if (original === undefined) delete object[key];
      else object[key] = original;
    }
    assert.throws(() => recipe(client), /platform-approved/);
    const invalid = changes => recipe({ ...store, properties: { ...store.properties, ...changes } }, entries);
    for (const scopes of [undefined, [], ['vault-reader', 'vault-reader'], ['unapproved']]) {
      assert.throws(() => invalid({ scopes }), /distinct Dapr scopes/);
    }
    for (const input of [{ componentType: 'secretstores.kubernetes' }, { version: 'v2' },
      { metadata: { vaultName: { value: 'other' } } }, { recipe: { parameters: { daprStore: {} } } }]) {
      assert.throws(() => invalid(input), /platform-managed/);
    }
    assert.throws(() => invalid({ application: 'unrelated' }), /platform binding/);
    const bad = pack({ ...options, daprStore: { ...binding, consumers: { 'bad.id': client.id } } });
    assert.throws(() => recipe(store, bad), /approved Dapr app ID/);
    const duplicate = pack({ ...options, daprStore: { ...binding, consumers: { ...binding.consumers, second: client.id } } });
    assert.throws(() => recipe(store, duplicate), /distinct Radius containers/);

    // Resolve a generated app ID and an explicitly named app against the same platform policy.
    const defaultId = 'ca-0123456789abcdef';
    const allowed = { ...binding, consumers: { ...binding.consumers, [defaultId]: web.id } };
    const combined = pack({ ...options, daprStore: allowed, acrLoginServer: 'example.azurecr.io', acrPullIdentityId: identity.toUpperCase() });
    store.properties.scopes.push(defaultId);
    const expanded = recipe(store, combined).outputs.result;
    assert.deepEqual(expanded.resources, resources);
    assert.deepEqual(expanded.values.scopes.sort(), store.properties.scopes.slice().sort());
    const extra = structuredClone(client);
    extra.id = web.id;
    extra.properties.extensions.daprSidecar = {};
    extra.properties.connections.store.disableDefaultEnvVars = true;
    extra.properties.containers.client.image = 'example.azurecr.io/demo:v1';
    extra.connections.store.properties.scopes = store.properties.scopes;
    extra.connections.store.properties.status.computedValues = expanded.values;
    const shared = recipe(extra, combined).predictedResources[0];
    assert.deepEqual(shared.identity.userAssignedIdentities, { [identity]: {} });
    assert.deepEqual(shared.properties.configuration.registries, [{ server: 'example.azurecr.io', identity }]);
    assert.deepEqual(shared.properties.template.containers[0].env, []);
    extra.properties.extensions.daprSidecar.appId = 'vault-reader';
    assert.throws(() => recipe(extra, combined), /platform-approved/);
  });

  const vault = recipe(secret);
  const [store, value, reader, role] = vault.predictedResources;
  assert.ok(value.properties.value === token);
  assert.ok(!JSON.stringify(vault.outputs).includes(token));
  assert.deepEqual(vault.outputs.result.resources.sort(), vault.predictedResources.map(r => r.id).sort());
  assert.ok(role.id.startsWith(`${store.id}/providers/Microsoft.Authorization/roleAssignments/`));
  assert.ok(role.properties.roleDefinitionId.endsWith('/4633458b-17de-408a-b874-0445c86b69e6'));
  const volume = recipe(disk);
  const [account, share, binding] = volume.predictedResources;
  assert.equal(share.properties.shareQuota, disk.properties.sizeInGib);
  assert.equal(binding.properties.azureFile.accountName, account.name);
  assert.match(binding.properties.azureFile.accountKey, /listKeys/);
  assert.doesNotMatch(JSON.stringify(volume.outputs), /listKeys|accountKey/i);
  assert.deepEqual(volume.outputs.result.resources.sort(), [account.id, share.id, binding.id].sort());

  // An existing producer may still have only the original single-key outputs.
  const keyVaultUrl = `https://${store.name}.vault.azure.net/secrets/value`;
  const credentials = { secretKey: 'token', keyVaultUrl, userAssignedIdentityId: reader.id };
  assert.deepEqual(vault.outputs.result.values, { ...credentials, keyVaultUrls: { token: keyVaultUrl } });
  web.connections = {
    credentials: { ...secret, properties: { status: { computedValues: credentials } } },
    files: { ...disk, properties: { ...disk.properties, status: { computedValues: volume.outputs.result.values } } },
  };
  const deployment = recipe(web);
  const [aca] = deployment.predictedResources;
  const { configuration, template } = aca.properties;
  assert.equal(aca.properties.environmentId, acaEnvironmentId);
  assert.equal(aca.location, options.acaLocation);
  assert.deepEqual(configuration.dapr, { enabled: false });
  assert.equal(configuration.ingress.external, false);
  assert.equal(configuration.ingress.allowInsecure, false);
  assert.equal(configuration.ingress.targetPort, 8080);
  assert.deepEqual(template.scale, { minReplicas: 1, maxReplicas: 1 });
  assert.deepEqual(template.initContainers, []);
  const [container] = template.containers;
  assert.deepEqual(container.resources, { cpu: 0.25, memory: '0.5Gi' });
  assert.deepEqual(container.env, [{ name: 'RELEASE', value: 'v1' }, { name: 'TOKEN', secretRef: 'credential' }]);
  assert.deepEqual(configuration.secrets, [{ name: 'credential', identity: reader.id, keyVaultUrl }]);
  assert.deepEqual(Object.keys(aca.identity.userAssignedIdentities), [reader.id]);
  assert.equal(container.volumeMounts[0].volumeName, template.volumes[0].name);
  assert.equal(`${acaEnvironmentId}/storages/${template.volumes[0].storageName}`, binding.id);
  assert.deepEqual(deployment.outputs.result.resources, [aca.id]);
  assert.deepEqual(deployment.outputs.result.values.hosts, { web: `${aca.name}.internal.example.invalid` });
  assert.deepEqual(container.probes, [
    { type: 'Readiness', httpGet: { path: '/', port: 8080, scheme: 'HTTP' }, periodSeconds: 5, timeoutSeconds: 1, failureThreshold: 3, successThreshold: 1 },
    { type: 'Liveness', tcpSocket: { port: 8080 }, initialDelaySeconds: 10, periodSeconds: 10, timeoutSeconds: 1, failureThreshold: 3, successThreshold: 1 },
  ]);

  const bare = { ...web, properties: { containers: { api: { image: container.image, ports: { api: { containerPort: 3000 } } } } } };
  delete bare.connections;
  const direct = pack({ ...options, externalIngressContainerId: web.id });
  const updated = recipe(bare, direct).predictedResources[0];
  assert.equal(updated.id, aca.id);
  assert.equal(updated.properties.configuration.ingress.external, true);
  assert.equal(updated.properties.configuration.ingress.targetPort, 3000);
  assert.deepEqual(updated.properties.configuration.secrets, []);
  assert.deepEqual(updated.properties.template.volumes, []);
  assert.equal(updated.properties.template.containers[0].probes, undefined);

  await t.test('removing the listener clears ingress and hosts but preserves the app and its dependencies', () => {
    const worker = structuredClone(web);
    const spec = worker.properties.containers.web;
    worker.properties.status = { computedValues: deployment.outputs.result.values };
    delete spec.ports;
    const headless = snapshot('containers-output', {
      ...recipes[web.type].parameters,
      context: { resource: worker, azure: { resourceNameHash: '0123456789abcdef' } },
    });
    const expected = structuredClone(aca);
    expected.properties.configuration.ingress = null;
    assert.deepEqual(headless.predictedResources, [expected]);
    assert.deepEqual(headless.outputs.result, {
      resources: [aca.id], values: { ...deployment.outputs.result.values, hosts: {} },
    });
    spec.ports = {};
    const empty = recipe(worker);
    assert.deepEqual(empty.predictedResources, headless.predictedResources);
    assert.deepEqual(empty.outputs, headless.outputs);
    assert.throws(() => recipe(worker, direct), /Direct external ingress requires an HTTP listener/);

    worker.properties.status.computedValues = headless.outputs.result.values;
    spec.ports = web.properties.containers.web.ports;
    const restored = recipe(worker);
    assert.deepEqual(restored.predictedResources, deployment.predictedResources);
    assert.deepEqual(restored.outputs, deployment.outputs);
  });

  await t.test('headless replicas support outbound Dapr and CPU scaling, not HTTP activation', () => {
    const worker = workload('worker', {
      containers: { job: { image: http.image }, agent: { image: http.image, ports: {} } },
      extensions: { daprSidecar: { appId: 'worker' } },
      autoScaling: { metrics: [{ kind: 'cpu', target: { averageUtilization: 60 } }] },
    });
    const renderWorker = () => recipe(worker, direct, '5555555555555555');
    const result = renderWorker();
    const { configuration, template } = result.predictedResources[0].properties;
    assert.equal(configuration.ingress, null);
    assert.deepEqual(result.outputs.result.values.hosts, {});
    assert.deepEqual(configuration.dapr, { enabled: true, appId: 'worker', appProtocol: 'http' });
    assert.equal(template.scale.minReplicas, 1);
    assert.equal(template.scale.rules[0].name, 'cpu');
    worker.properties.extensions.daprSidecar.appPort = 3500;
    assert.throws(renderWorker, /Dapr reserves/);
    worker.properties.extensions.daprSidecar.appPort = 8081;
    worker.properties.autoScaling.metrics.push({ kind: 'custom', customMetric: 'httpConcurrency', target: { averageValue: 5 } });
    assert.throws(renderWorker, /require an HTTP listener/);
    worker.properties.autoScaling.metrics.shift();
    worker.properties.replicas = 0;
    assert.throws(renderWorker, /require an HTTP listener/);
  });

  await t.test('normalize equivalent regular and init CPU decimals without rounding or changing allocation policy', () => {
    const spec = (cpu, memoryInMib) => ({ image: http.image, resources: { requests: { cpu, memoryInMib } } });
    const worker = workload('decimal', {
      containers: { main: spec('1', 2048), agent: spec('0.5', 1024), setup: { ...spec('2', 4096), initContainer: true } },
    });
    const renderWorker = () => recipe(worker).predictedResources;
    const original = renderWorker();
    const { main, agent, setup } = worker.properties.containers;
    main.resources.requests.cpu = '1.00';
    agent.resources.requests.cpu = '0.50';
    setup.resources.requests.cpu = '2.0000';
    assert.deepEqual(renderWorker(), original);
    for (const cpu of ['0.5000000000000000001', '0.51', '0.5.0', '0.5e0', '0.5 ', '1.', '0.25']) {
      agent.resources.requests.cpu = cpu;
      assert.throws(renderWorker, /CPU/);
    }
    agent.resources.requests.cpu = '0.5000';
    setup.resources.requests.cpu = '2.001';
    assert.throws(renderWorker, /CPU/);
    setup.resources.requests.cpu = '2.0';
    main.resources.limits = main.resources.requests;
    assert.throws(renderWorker, /limits/);
    delete main.resources.limits;
    assert.deepEqual(renderWorker(), original);
  });

  await t.test('enable and remove managed Dapr without changing ingress, workload or ownership', () => {
    const copy = structuredClone(web);
    copy.properties.extensions = { daprSidecar: { appId: 'orders-api2', appPort: 9090 } };
    const enabled = recipe(copy);
    const [app] = enabled.predictedResources;
    assert.equal(enabled.predictedResources.length, 1);
    assert.deepEqual(enabled.outputs, deployment.outputs);
    assert.deepEqual(app.properties.template, template);
    assert.deepEqual(app.properties.configuration, {
      ...configuration,
      dapr: { enabled: true, appId: 'orders-api2', appPort: 9090, appProtocol: 'http' },
    });
    copy.properties.extensions.daprSidecar = {};
    copy.properties.containers.web.ports.http.containerPort = 8123;
    const defaults = recipe(copy).predictedResources[0].properties.configuration.dapr;
    assert.deepEqual(defaults, { enabled: true, appId: aca.name, appPort: 8123, appProtocol: 'http' });
    copy.properties.containers.web.ports.http.containerPort = 8080;
    delete copy.properties.extensions;
    assert.deepEqual(recipe(copy).predictedResources, deployment.predictedResources);
  });

  await t.test('reject unsupported Dapr settings and reserve sidecar ports only when enabled', () => {
    const copy = structuredClone(bare);
    const render = extensions => {
      copy.properties.extensions = extensions;
      return recipe(copy).predictedResources[0].properties.configuration;
    };
    assert.throws(() => render({ daprSidecar: {}, other: {} }), /only the daprSidecar extension/);
    for (const [settings, message] of [
      [{ config: 'custom' }, /Dapr config/],
      [{ appProtocol: 'grpc' }, /only appId and appPort/],
      [{ appId: '' }, /Dapr appId/],
      [{ appId: 'Wrong.id' }, /Dapr appId/],
      [{ appId: 'orders--api' }, /Dapr appId/],
      [{ appId: 'a'.repeat(33) }, /Dapr appId/],
      [{ appPort: 0 }, /Dapr appPort/],
      [{ appPort: 65536 }, /Dapr appPort/],
    ]) {
      assert.throws(() => render({ daprSidecar: settings }), message);
    }
    const listener = copy.properties.containers.api.ports.api;
    for (const port of [3500, 50001]) {
      listener.containerPort = 3000;
      assert.throws(() => render({ daprSidecar: { appPort: port } }), /Dapr reserves/);
      listener.containerPort = port;
      assert.throws(() => render({ daprSidecar: { appPort: 3000 } }), /Dapr reserves/);
      const ordinary = render({});
      assert.deepEqual(ordinary.dapr, { enabled: false });
      assert.equal(ordinary.ingress.targetPort, port);
    }
  });

  await t.test('share one ACA app across sidecars and ordered init steps without leaking explicit settings', () => {
    const copy = structuredClone(web);
    const p = copy.properties;
    const server = 'example.azurecr.io';
    const identity = `${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/pull`;
    const entries = pack({ ...options, acrLoginServer: server, acrPullIdentityId: identity });
    const webApi = p.containers.web;
    const secretRef = webApi.env.TOKEN;
    delete webApi.env.TOKEN;
    p.connections.files.disableDefaultEnvVars = false;
    p.replicas = 2;
    p.extensions = { daprSidecar: {} };
    const mount = { volumeName: 'data', mountPath: '/data' };
    p.containers = {
      webApi,
      'init-20': { initContainer: true, image: container.image, command: ['true'] },
      agent: {
        image: container.image, command: ['sleep'], args: ['3600'],
        env: { CONNECTION_FILES_SIZEINGIB: { value: 'local' } },
        resources: { requests: { cpu: '1.75', memoryInMib: 3584 } },
        volumeMounts: [mount],
      },
      'init-10': {
        initContainer: true, image: `${server}/team/setup:v1`,
        command: ['sh', '-ec'], args: ['test -n "$SETUP_TOKEN"'],
        env: { SETUP_TOKEN: secretRef }, volumeMounts: [mount],
        resources: { requests: { cpu: '2', memoryInMib: 4096 } },
      },
    };
    const result = recipe(copy, entries);
    const [app] = result.predictedResources;
    assert.equal(result.predictedResources.length, 1);
    assert.deepEqual(result.outputs.result.resources, [aca.id]);
    assert.deepEqual(result.outputs.result.values.hosts, { webApi: `${aca.name}.internal.example.invalid` });
    const { configuration: config, template: pod } = app.properties;
    assert.deepEqual(config.ingress, configuration.ingress);
    assert.deepEqual(config.dapr, { enabled: true, appId: aca.name, appPort: 8080, appProtocol: 'http' });
    assert.deepEqual(pod.scale, { minReplicas: 2, maxReplicas: 2 });
    assert.deepEqual(pod.containers.map(c => c.name), ['agent', 'webapi']);
    assert.deepEqual(pod.initContainers.map(c => c.name), ['init-10', 'init-20']);
    const [agent, api] = pod.containers;
    const [setup, check] = pod.initContainers;
    assert.deepEqual(setup.command, ['sh', '-ec']);
    assert.deepEqual(setup.args, ['test -n "$SETUP_TOKEN"']);
    assert.equal(setup.image, `${server}/team/setup:v1`);
    assert.deepEqual(setup.resources, { cpu: 2, memory: '4Gi' });
    assert.deepEqual(agent.resources, { cpu: 1.75, memory: '3.5Gi' });
    assert.deepEqual(api.probes, container.probes);
    assert.deepEqual(pod.volumes, template.volumes);
    for (const c of [setup, agent, api]) assert.deepEqual(c.volumeMounts, [mount]);
    assert.deepEqual(check.volumeMounts, []);
    for (const c of [setup, check, agent]) {
      assert.equal(c.probes, undefined);
      assert.ok(!c.env.some(e => e.name === 'RELEASE'));
    }
    const variable = (c, key) => c.env.find(e => e.name === key);
    assert.equal(variable(agent, 'CONNECTION_FILES_SIZEINGIB').value, 'local');
    for (const c of [setup, check, api]) assert.equal(variable(c, 'CONNECTION_FILES_SIZEINGIB').value, '1');
    assert.equal(variable(setup, 'SETUP_TOKEN').secretRef, 'credential');
    for (const c of [agent, api, check]) assert.ok(!c.env.some(e => e.secretRef));
    assert.deepEqual(config.secrets, configuration.secrets);
    assert.deepEqual(config.registries, [{ server, identity }]);
    assert.deepEqual(config.identitySettings, [{ identity, lifecycle: 'None' }]);
    assert.deepEqual(Object.keys(app.identity.userAssignedIdentities).sort(), [reader.id, identity].sort());

    p.containers.agent.image = p.containers['init-10'].image;
    p.containers['init-10'].image = container.image;
    p.connections.credentials.disableDefaultEnvVars = false;
    webApi.env.CONNECTION_CREDENTIALS_TOKEN = { value: 'override' };
    const shared = recipe(copy, entries).predictedResources[0].properties;
    assert.deepEqual(shared.configuration.registries, config.registries);
    assert.deepEqual(shared.configuration.secrets, config.secrets);
    const key = 'CONNECTION_CREDENTIALS_TOKEN';
    assert.equal(variable(shared.template.containers[1], key).value, 'override');
    for (const c of [shared.template.containers[0], ...shared.template.initContainers]) {
      assert.equal(variable(c, key).secretRef, 'credential');
    }
  });

  await t.test('reject invalid siblings, init handlers, ambiguous listeners and oversized replicas', () => {
    const sibling = { image: container.image };
    const init = { ...sibling, initContainer: true };
    const { api } = bare.properties.containers;
    for (const [containers, message] of [
      [{ setup: init }, /at least one regular/],
      [{ api, API: init }, /unique after lowercasing/],
      [{ worker: { ...sibling, ports: { http: {} } } }, /requires containerPort/],
      [{ worker: { ...sibling, ports: { http: { containerPort: 0 } } } }, /between 1 and 65535/],
      [{ worker: { ...sibling, ports: { ...api.ports, extra: { containerPort: 8000 } } } }, /one HTTP port/],
      [{ api, other: api }, /one HTTP port/],
      [{ api, setup: { ...init, ports: api.ports } }, /Init containers cannot/],
      [{ api, setup: { ...init, livenessProbe: { tcpSocket: { port: 80 } } } }, /Init containers cannot/],
      [{ api, setup: { ...init, readinessProbe: { httpGet: { path: '/', port: 80 } } } }, /Init containers cannot/],
      [{ api, setup: { ...init, workingDir: '/tmp' } }, /workingDir/],
      [{ api, agent: { ...sibling, resources: { requests: { cpu: '2', memoryInMib: 4096 } } } }, /together must not exceed/],
      [{ api, setup: { ...init, resources: { requests: { cpu: '2.25', memoryInMib: 4608 } } } }, /matching CPU/],
    ]) {
      assert.throws(() => recipe({ ...bare, properties: { containers } }), message);
    }
    const conflict = structuredClone(web);
    const mount = conflict.properties.containers.web.volumeMounts[0];
    conflict.properties.containers.setup = { ...init, volumeMounts: [mount, mount] };
    assert.throws(() => recipe(conflict), /absolute mount paths/);
  });

  await t.test('pin replicas or scale on CPU, memory and HTTP concurrency without changing ingress', () => {
    const render = settings => recipe({ ...bare, properties: { ...bare.properties, ...settings } }).predictedResources[0].properties;
    assert.deepEqual(updated.properties.template.scale, { minReplicas: 1, maxReplicas: 1 });
    assert.deepEqual(render({ replicas: 3 }).template.scale, { minReplicas: 3, maxReplicas: 3 });
    const cpu = { kind: 'cpu', target: { averageUtilization: 65 } };
    const memory = { kind: 'memory', target: { averageValue: 268435456 } };
    const http = { kind: 'custom', customMetric: 'httpConcurrency', target: { averageValue: 20 } };
    const running = render({ replicas: 2, autoScaling: { maxReplicas: 8, metrics: [cpu, memory] } });
    assert.deepEqual(running.template.scale, {
      minReplicas: 2, maxReplicas: 8,
      rules: [
        { name: 'cpu', custom: { type: 'cpu', metadata: { type: 'Utilization', value: '65' } } },
        { name: 'memory', custom: { type: 'memory', metadata: { type: 'AverageValue', value: '268435456' } } },
      ],
    });
    const idle = render({ replicas: 0, autoScaling: { metrics: [http] } });
    assert.deepEqual(idle.template.scale, {
      minReplicas: 0, maxReplicas: 10,
      rules: [{ name: 'http', http: { metadata: { concurrentRequests: '20' } } }],
    });
    assert.equal(idle.configuration.ingress.external, false);
    assert.equal(idle.configuration.ingress.targetPort, 3000);
    assert.equal(render({ autoScaling: { metrics: [cpu] } }).template.scale.minReplicas, 1);
    for (const [replicas, autoScaling, message] of [
      [0, undefined, /maxReplicas/],
      [-1, { metrics: [http] }, /maxReplicas/],
      [3, { maxReplicas: 2, metrics: [cpu] }, /maxReplicas/],
      [1, { maxReplicas: 1001, metrics: [cpu] }, /maxReplicas/],
      [0, { metrics: [cpu] }, /at least one replica/],
      [0, { metrics: [http, memory] }, /at least one replica/],
      [1, { metrics: [] }, /at least one scaling metric/],
      [1, { metrics: [cpu, cpu] }, /at most one/],
      [1, { metrics: [{ ...cpu, target: { averageUtilization: 101 } }] }, /averageUtilization/],
      [1, { metrics: [{ ...memory, target: { value: 42 } }] }, /averageValue/],
      [1, { metrics: [{ ...cpu, target: { averageValue: 1, averageUtilization: 50 } }] }, /exactly one/],
      [0, { metrics: [{ ...http, target: { averageValue: 0 } }] }, /positive averageValue/],
      [0, { metrics: [{ ...http, target: { value: 20 } }] }, /positive averageValue/],
      [0, { metrics: [{ ...http, customMetric: 'queue' }] }, /httpConcurrency/],
    ]) {
      assert.throws(() => render({ replicas, autoScaling }), message);
    }
  });

  await t.test('select the exact ACR host, isolate pull access and preserve Key Vault references and ownership', () => {
    const server = 'example-abc123.azurecr.io';
    const identity = `${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/pull`;
    const registry = { acrLoginServer: server.toUpperCase(), acrPullIdentityId: identity };
    const entries = pack({ ...options, ...registry });
    const image = `${server}/team/web@sha256:${'1'.repeat(64)}`;
    const privateWeb = structuredClone(web);
    privateWeb.properties.containers.web.image = image;
    const result = recipe(privateWeb, entries);
    const [app] = result.predictedResources;
    assert.equal(result.predictedResources.length, 1);
    assert.deepEqual(result.outputs.result.resources, [aca.id]);
    assert.deepEqual(app.properties.configuration.registries, [{ server, identity }]);
    assert.deepEqual(app.properties.configuration.identitySettings, [{ identity, lifecycle: 'None' }]);
    assert.deepEqual(app.properties.configuration.secrets, configuration.secrets);
    assert.equal(app.properties.template.containers[0].image, image);
    assert.deepEqual(Object.keys(app.identity.userAssignedIdentities).sort(), [reader.id, identity].sort());

    const shared = pack({ ...options, ...registry, acrPullIdentityId: reader.id.toUpperCase() });
    const same = recipe(privateWeb, shared).predictedResources[0];
    assert.deepEqual(same.identity, aca.identity);
    assert.deepEqual(same.properties.configuration.identitySettings, [{ identity: reader.id, lifecycle: 'None' }]);
    const publicWeb = recipe(web, entries).predictedResources[0];
    assert.deepEqual(publicWeb.identity, aca.identity);
    assert.deepEqual(publicWeb.properties.configuration.registries, []);
    const plain = structuredClone(bare);
    plain.properties.containers.api.image = `${server}/team/api:v1`;
    const pulled = recipe(plain, entries).predictedResources[0];
    assert.deepEqual(Object.keys(pulled.identity.userAssignedIdentities), [identity]);
    assert.deepEqual(pulled.properties.configuration.secrets, []);
    for (const publicImage of [container.image, `${server}.example.invalid/api:v1`, `ghcr.io/${server}/api:v1`]) {
      plain.properties.containers.api.image = publicImage;
      const publicApp = recipe(plain, entries).predictedResources[0];
      assert.deepEqual(publicApp.identity, { type: 'None' });
      assert.deepEqual(publicApp.properties.configuration.registries, []);
      assert.deepEqual(publicApp.properties.configuration.identitySettings, []);
    }
    assert.throws(() => pack({ ...options, acrLoginServer: server }), /together/);
    assert.throws(() => pack({ ...options, acrPullIdentityId: identity }), /together/);
    for (const invalid of [{ acrLoginServer: `https://${server}` }, { acrPullIdentityId: 'system' }]) {
      const bad = pack({ ...options, ...registry, ...invalid });
      assert.throws(() => recipe(privateWeb, bad), /ACR login server/);
    }
  });

  await t.test('grow a legacy vault without reassigning value, then rotate and reject key removal', () => {
    const data = { 'api.key': { value: randomUUID() }, token: { value: token } };
    const grow = computedValues => recipe({ ...secret, properties: { data, status: { computedValues } } });
    const grown = grow(credentials);
    const values = grown.outputs.result.values;
    assert.equal(values.keyVaultUrl, keyVaultUrl);
    assert.equal(values.secretKey, 'token');
    assert.equal(values.keyVaultUrls.token, keyVaultUrl);
    assert.match(values.keyVaultUrls['api.key'], /\/secrets\/key-[a-z0-9]+$/);
    assert.deepEqual(grown.outputs.result.resources.sort(), grown.predictedResources.map(r => r.id).sort());
    for (const [key, entry] of Object.entries(data)) {
      const url = values.keyVaultUrls[key];
      assert.ok(grown.predictedResources.some(r => r.id === `${store.id}/secrets/${url.split('/').pop()}` && r.properties.value === entry.value));
      assert.ok(!JSON.stringify(grown.outputs).includes(entry.value));
    }
    data.token.value = randomUUID();
    data.aaa = { value: randomUUID() };
    const rotated = grow(values).outputs.result.values;
    for (const key of ['token', 'api.key']) assert.equal(rotated.keyVaultUrls[key], values.keyVaultUrls[key]);
    delete data['api.key'];
    assert.throws(() => grow(rotated), /Removing or renaming/);
    delete data.token;
    assert.throws(() => grow(credentials), /Removing or renaming/);
    data.aaa.encoding = 'base64';
    assert.throws(() => grow({}), /nonempty string/);
  });

  await t.test('resolve identical keys across vaults, deduplicate references and attach only used identities', () => {
    const other = { ...secret, name: 'other', id: `${prefix}/Radius.Security/secrets/other`,
      properties: { data: { token: { value: randomUUID() }, password: { value: randomUUID() }, unused: { value: randomUUID() } } } };
    const second = recipe(other, recipes, '76543210fedcba98').outputs.result.values;
    const multi = structuredClone(web);
    const spec = multi.properties.containers.web;
    multi.properties.status = { computedValues: deployment.outputs.result.values };
    multi.properties.connections.auth = { source: other.id };
    multi.connections.auth = { ...other, properties: { status: { computedValues: second } } };
    spec.env.REPEAT = spec.env.TOKEN;
    spec.env.OTHER = { valueFrom: { secretKeyRef: { secretName: other.name, key: 'token' } } };
    spec.env.CONNECTION_AUTH_UNUSED = { value: 'override' };
    const render = () => recipe(multi).predictedResources[0];
    const result = render();
    const entries = result.properties.configuration.secrets;
    const vars = Object.fromEntries(result.properties.template.containers[0].env.map(e => [e.name, e.secretRef ?? e.value]));
    assert.equal(entries.length, 3);
    assert.equal(new Set(entries.map(e => e.name)).size, 3);
    assert.equal(vars.REPEAT, vars.TOKEN);
    assert.equal(vars.TOKEN, 'credential');
    assert.equal(vars.OTHER, vars.CONNECTION_AUTH_TOKEN);
    assert.notEqual(vars.OTHER, vars.TOKEN);
    assert.equal(vars.CONNECTION_AUTH_UNUSED, 'override');
    assert.equal(vars.CONNECTION_CREDENTIALS_TOKEN, undefined);
    assert.deepEqual(Object.keys(result.identity.userAssignedIdentities).sort(), [reader.id, second.userAssignedIdentityId].sort());
    for (const key of ['password', 'token']) {
      const name = vars[`CONNECTION_AUTH_${key.toUpperCase()}`];
      assert.match(name, /^s-[a-z0-9]+$/);
      assert.deepEqual(entries.find(e => e.name === name), { name, identity: second.userAssignedIdentityId, keyVaultUrl: second.keyVaultUrls[key] });
    }
    multi.properties.connections.auth.disableDefaultEnvVars = true;
    delete spec.env.OTHER;
    assert.deepEqual(render().identity, aca.identity);
    multi.connections.auth.name = secret.name;
    assert.throws(render, /Ambiguous secret/);
  });

  await t.test('resolve out-of-order mounts by declaration and resource ID, not connection alias', () => {
    const copy = structuredClone(web);
    const p = copy.properties;
    const extra = structuredClone(copy.connections.files);
    extra.id = `${prefix}/Radius.Compute/persistentVolumes/another`;
    const storage = extra.properties.status.computedValues;
    storage.storageName = 'files-second';
    copy.connections.archive = extra;
    p.connections.archive = { source: extra.id };
    p.volumes['logs.dir'] = { persistentVolume: { resourceId: extra.id.toUpperCase(), accessMode: 'ReadWriteMany' } };
    const mounts = p.containers.web.volumeMounts;
    mounts.unshift({ volumeName: 'logs.dir', mountPath: '/logs' });
    const render = () => recipe(copy).predictedResources[0].properties.template;
    const result = render();
    const volumes = Object.fromEntries(result.volumes.map(v => [v.name, v.storageName]));
    assert.deepEqual(result.containers[0].volumeMounts.map(m => [m.mountPath, volumes[m.volumeName]]),
      [['/logs', 'files-second'], ['/data', volume.outputs.result.values.storageName]]);
    assert.equal(result.volumes.length, 2);
    for (const path of ['/data', '/data/subdir', '/logs/../data', 'relative']) {
      mounts[0].mountPath = path;
      assert.throws(render, /absolute mount paths/);
    }
    mounts[0].mountPath = '/logs';
    storage.acaEnvironmentId = `${acaEnvironmentId}-other`;
    assert.throws(render, /this ACA environment/);
    storage.acaEnvironmentId = acaEnvironmentId;
    p.connections.duplicate = { source: extra.id };
    copy.connections.duplicate = extra;
    assert.throws(render, /unique and mounted/);
  });

  await t.test('map HTTP and TCP probes and reject incompatible handlers and ACA limits', () => {
    const copy = structuredClone(bare);
    const spec = copy.properties.containers.api;
    const readiness = spec.readinessProbe = { tcpSocket: { port: 8123 }, successThreshold: 2, failureThreshold: 10 };
    const liveness = spec.livenessProbe = {
      httpGet: { path: '/health', port: 8443, scheme: 'https' },
      initialDelaySeconds: 60, periodSeconds: 240, timeoutSeconds: 5, terminationGracePeriodSeconds: 30,
    };
    const render = () => recipe(copy).predictedResources[0].properties.template.containers[0].probes;
    assert.deepEqual(render(), [
      { type: 'Readiness', ...readiness, periodSeconds: 10, timeoutSeconds: 1 },
      { type: 'Liveness', ...liveness, httpGet: { ...liveness.httpGet, scheme: 'HTTPS' }, successThreshold: 1, failureThreshold: 3 },
    ]);
    for (const [target, key, value, message] of [
      [spec, 'readinessProbe', { exec: { command: ['test'] } }, /exactly one/],
      [readiness, 'httpGet', liveness.httpGet, /exactly one/],
      [readiness.tcpSocket, 'port', 65536, /probe port/],
      [readiness, 'failureThreshold', 11, /failureThreshold/],
      [readiness, 'terminationGracePeriodSeconds', 5, /Readiness probes/],
      [liveness, 'successThreshold', 2, /successThreshold/],
      [liveness, 'initialDelaySeconds', 0, /initialDelaySeconds/],
      [liveness, 'periodSeconds', 241, /periodSeconds/],
      [liveness, 'timeoutSeconds', 0, /timeoutSeconds/],
      [liveness.httpGet, 'scheme', 'ftp', /scheme/],
      [liveness.httpGet, 'httpHeaders', [{ value: 'nameless' }], /both name and value/],
    ]) {
      const original = target[key];
      target[key] = value;
      assert.throws(render, message);
      if (original === undefined) delete target[key];
      else target[key] = original;
    }
  });

  const hosts = { web: `${aca.name}.internal.example.invalid` };
  frontend.connections = { backend: { ...web, properties: { ...web.properties, hosts, status: { sensitive: token } } } };
  const front = recipe(frontend, direct).predictedResources[0];
  assert.notEqual(front.id, aca.id);
  assert.deepEqual(front.properties.configuration.dapr, { enabled: false });
  assert.equal(front.properties.configuration.ingress.external, false);
  const [client] = front.properties.template.containers;
  const hostVar = 'CONNECTION_BACKEND_HOSTS';
  assert.deepEqual(client.env, [
    { name: 'FRONTEND_RELEASE', value: 'v1' }, { name: hostVar, value: JSON.stringify(hosts) },
  ]);
  const variables = () => recipe(frontend).predictedResources[0].properties.template.containers[0].env;
  frontend.properties.connections.backend.disableDefaultEnvVars = true;
  assert.deepEqual(variables(), [client.env[0]]);
  frontend.properties.connections.backend.disableDefaultEnvVars = false;
  frontend.properties.containers.frontend.env[hostVar] = { value: 'override' };
  assert.deepEqual(variables().filter(e => e.name === hostVar), [{ name: hostVar, value: 'override' }]);
  delete frontend.properties.containers.frontend.env[hostVar];
  delete frontend.connections.backend.properties.hosts;
  assert.throws(variables, /one nonempty host/);
  frontend.connections.backend.properties.status.computedValues = { hosts, private: token };
  assert.deepEqual(variables(), client.env);
  const peer = frontend.connections.backend.properties;
  const originalContainers = peer.containers;
  peer.containers = { web: { image: http.image } };
  assert.throws(variables, /one nonempty host/);
  peer.hosts = {};
  assert.throws(variables, /one nonempty host/);
  frontend.properties.connections.backend.disableDefaultEnvVars = true;
  assert.deepEqual(variables(), [client.env[0]]);
  frontend.properties.connections.backend.disableDefaultEnvVars = false;
  peer.containers = originalContainers;
  delete peer.hosts;
  frontend.connections.backend.id = disk.id;
  assert.throws(variables, /declared source/);
  frontend.connections.backend.id = web.id;
  frontend.properties.connections.BACKEND = { source: web.id };
  frontend.connections.BACKEND = frontend.connections.backend;
  assert.throws(variables, /names collide/);
  delete frontend.properties.connections.BACKEND;
  delete frontend.connections.BACKEND;

  const [example] = snapshot('frontend-route', { environment, applicationName: 'fixture' }).predictedResources;
  const route = resource('Radius.Compute/routes', example.properties.name, example.properties.properties);
  const [rule] = route.properties.rules;
  assert.equal(route.name, 'fixture-route');
  assert.deepEqual(rule.matches, [{ httpPath: '/' }]);
  assert.equal(rule.destinationContainer.resourceId, "[reference('frontend').id]");
  rule.destinationContainer.resourceId = frontend.id;
  route.properties.application = applicationId;
  const second = { ...frontend, name: 'second', id: `${prefix}/Radius.Compute/containers/second` };
  const fixtures = Object.fromEntries([frontend, second].map((r, i) => [r.name, {
    id: r.id,
    properties: { ...r.properties, hosts: { frontend: `${i ? 'ca-2222222222222222' : front.name}.internal.example.invalid` } },
  }]));
  const context = { resource: route, application: { id: applicationId }, environment: { id: environment }, azure: { resourceNameHash: '3333333333333333' } };
  const routed = pack({ ...options, allowHttpRoutes: true });
  const render = (pack = routed, request = context, targets = fixtures) =>
    snapshot('routes', { ...pack[route.type].parameters, context: request, fixtures: targets });
  assert.equal(routed[route.type].source, `${options.recipeRepository}/routes:v1`);
  assert.throws(() => render(recipes), /allowHttpRoutes/);
  assert.throws(() => pack({ ...options, allowHttpRoutes: true, externalIngressContainerId: web.id }), /not both/);
  const first = render();
  const [config] = first.predictedResources;
  assert.equal(config.id, `${acaEnvironmentId}/httpRouteConfigs/route3333333333333333`);
  assert.equal(config.properties.rules[0].targets[0].containerApp, front.name);
  assert.match(first.outputs.result, /'listener', createObject\('hostname', reference\(.*\.fqdn, 'port', 443, 'protocol', 'HTTPS'/);
  assert.ok(first.outputs.result.includes(`createArray('${config.id}')`));

  await t.test('keep two route owners independent of image changes, route changes and unrelated peers', () => {
    const other = structuredClone(context);
    other.resource.name = 'other-route';
    other.resource.id = `${prefix}/Radius.Compute/routes/other-route`;
    other.azure.resourceNameHash = '4444444444444444';
    const otherRule = other.resource.properties.rules[0];
    otherRule.matches = [{ httpPath: '/other' }];
    const sibling = render(routed, other);
    const [otherConfig] = sibling.predictedResources;
    assert.equal(otherConfig.id, `${acaEnvironmentId}/httpRouteConfigs/route4444444444444444`);
    assert.equal(otherConfig.properties.rules[0].targets[0].containerApp, front.name);
    for (const rendered of [first, sibling]) {
      assert.equal(rendered.predictedResources.length, 1);
      assert.ok(rendered.outputs.result.startsWith(`[createObject('resources', createArray('${rendered.predictedResources[0].id}'), 'values',`));
    }

    const original = recipe(frontend, routed);
    assert.deepEqual(original.predictedResources, [front]);
    assert.deepEqual(original.outputs.result.resources, [front.id]);
    const revision = structuredClone(frontend);
    revision.properties.containers.frontend.image = 'example.invalid/web:v2';
    const next = recipe(revision, routed, 'fedcba9876543210');
    const expected = structuredClone(front);
    expected.properties.template.containers[0].image = revision.properties.containers.frontend.image;
    assert.deepEqual(next.predictedResources, [expected]);
    assert.deepEqual(next.outputs, original.outputs);
    const targets = { [revision.name]: {
      id: revision.id, properties: { ...revision.properties, hosts: next.outputs.result.values.hosts },
    } };
    assert.deepEqual(render(routed, context, targets).predictedResources, [config]);
    assert.deepEqual(render(routed, other, targets).predictedResources, [otherConfig]);

    otherRule.destinationContainer.resourceId = second.id;
    const redirected = render(routed, other);
    assert.equal(redirected.predictedResources[0].id, otherConfig.id);
    assert.equal(redirected.predictedResources[0].properties.rules[0].targets[0].containerApp, 'ca-2222222222222222');
    assert.deepEqual(redirected.outputs, sibling.outputs);
    assert.deepEqual(render().predictedResources, [config]);
    assert.deepEqual(recipe(frontend).predictedResources, [front]);

    // The target still reports its old host after removing the port.
    otherRule.destinationContainer.resourceId = frontend.id;
    delete targets[frontend.name].properties.containers.frontend.ports;
    assert.throws(() => render(routed, other, targets), /container name and HTTP port/);
    const corrected = render(routed, other);
    assert.deepEqual(corrected.predictedResources, sibling.predictedResources);
    assert.deepEqual(corrected.outputs, sibling.outputs);
  });

  rule.matches.push({ httpPath: '/demo' });
  route.properties.rules.push({
    matches: [{ httpPath: '/demo/items/ ' }, { httpPath: '/help' }],
    destinationContainer: { ...rule.destinationContainer, resourceId: second.id },
  });
  const [changed] = render().predictedResources;
  const tcpPack = pack({ ...options, allowHttpRoutes: true, tcpIngress: [{ targetPort: 6379 }] });
  const mixedTargets = Object.fromEntries(Object.entries(fixtures).map(([name, value]) => [name, structuredClone(value)]));
  for (const target of Object.values(mixedTargets)) target.properties.containers.frontend.ports.http.appProtocol = 'http';
  assert.deepEqual(render(tcpPack, context, mixedTargets).predictedResources, [changed]);
  const invalidSecond = structuredClone(context);
  invalidSecond.resource.properties.rules[1].matches[0].httpMethod = 'POST';
  assert.throws(() => render(tcpPack, invalidSecond, mixedTargets), /fixture-route rules\[1\].*method/);
  const secondPort = mixedTargets[second.name].properties.containers.frontend.ports.http;
  delete secondPort.appProtocol;
  assert.throws(() => render(tcpPack, context, mixedTargets), /fixture-route rules\[1\].*HTTP port/);
  secondPort.appProtocol = 'http';
  mixedTargets[second.name].properties.containers.frontend.ports.tcp = { containerPort: 6379 };
  assert.deepEqual(render(tcpPack, context, mixedTargets).predictedResources, [changed]);
  const toTcp = structuredClone(context);
  toTcp.resource.properties.rules[1].destinationContainer.containerPort = 6379;
  assert.throws(() => render(tcpPack, toTcp, mixedTargets), /rules\[1\].*HTTP port/);
  assert.equal(changed.id, config.id);
  assert.deepEqual(changed.properties.rules.map(r => [r.routes[0].match, r.targets[0].containerApp]), [
    [{ pathSeparatedPrefix: '/demo/items', caseSensitive: true }, 'ca-2222222222222222'],
    [{ pathSeparatedPrefix: '/demo', caseSensitive: true }, front.name],
    [{ pathSeparatedPrefix: '/help', caseSensitive: true }, 'ca-2222222222222222'],
    [{ prefix: '/' }, front.name],
  ]);
  const target = fixtures[frontend.name].properties;
  await t.test('route only to the regular ingress owner even when siblings precede it', () => {
    const original = target.containers;
    const agent = { image: container.image };
    target.containers = { agent, bootstrap: { ...agent, initContainer: true }, ...original };
    assert.deepEqual(render().predictedResources[0].properties.rules, changed.properties.rules);
    for (const name of ['agent', 'bootstrap']) {
      rule.destinationContainer.containerName = name;
      assert.throws(() => render(), /container name and HTTP port/);
    }
    rule.destinationContainer.containerName = 'frontend';
    target.containers.frontend = { ...original.frontend, initContainer: true };
    assert.throws(() => render(), /container name and HTTP port/);
    target.containers = { agent: original.frontend, ...original };
    assert.throws(() => render(), /container name and HTTP port/);
    target.containers = original;
  });
  for (const [object, key, value, message] of [
    [route.properties, 'kind', 'TCP', /HTTP rules/],
    [route.properties, 'hostnames', ['example.com'], /custom hostnames/],
    [rule, 'matches', [], /requires matches/],
    [rule.matches[0], 'httpPath', 'relative', /literal HTTP path/],
    [rule.matches[0], 'httpMethod', 'POST', /header, method or query/],
    [rule.matches[0], 'httpQueryParams', [{ name: 'key', value: 'x' }], /header, method or query/],
    [rule.matches[0], 'httpHeaders', [{ name: 'key', value: 'x' }], /header, method or query/],
    [rule.destinationContainer, 'resourceId', frontend.id.replace('/test/', '/other/'), /Radius group/],
    [rule.destinationContainer, 'containerName', 'web', /container name/],
    [rule.destinationContainer, 'containerPort', 80, /HTTP port/],
    [target, 'application', 'other', /Radius group/],
    [target, 'environment', 'other', /Radius group/],
    [target, 'hosts', {}, /internal ACA host/],
    [target, 'hosts', { frontend: `${front.name}.example.invalid` }, /internal ACA host/],
    [target, 'hosts', { frontend: 'ca-other.internal.wrong.invalid' }, /internal ACA host/],
  ]) {
    const original = object[key];
    object[key] = value;
    assert.throws(() => render(), message);
    if (original === undefined) delete object[key];
    else object[key] = original;
  }

  const defaults = structuredClone(web);
  for (const link of Object.values(defaults.properties.connections)) delete link.disableDefaultEnvVars;
  delete defaults.properties.containers.web.env.TOKEN;
  const env = recipe(defaults).predictedResources[0].properties.template.containers[0].env;
  assert.deepEqual(env.find(e => e.secretRef), { name: 'CONNECTION_CREDENTIALS_TOKEN', secretRef: 'credential' });
  assert.equal(env.find(e => e.name === 'CONNECTION_FILES_SIZEINGIB').value, '1');
  assert.throws(() => recipe({ ...secret, properties: { ...secret.properties, kind: 'basicAuthentication' } }), /generic secret/);
  assert.throws(() => recipe({ ...disk, properties: { sizeInGib: 1, allowedAccessModes: 'ReadOnlyMany' } }), /only ReadWriteMany/);
  for (const [change, message] of [
    [p => p.restartPolicy = 'Never', /restartPolicy Always/],
    [p => p.containers.web.ports.http.protocol = 'UDP', /one HTTP port/],
    [p => p.containers.web.resources.requests.memoryInMib = 128, /matching CPU/],
    [p => p.containers.web.env.TOKEN.valueFrom.secretKeyRef.key = 'other', /matching connected secretKeyRef/],
    [p => p.volumes.data.persistentVolume.resourceId = 'other', /matching ReadWriteMany/],
  ]) {
    const invalid = structuredClone(web);
    change(invalid.properties);
    assert.throws(() => recipe(invalid), message);
  }
});
