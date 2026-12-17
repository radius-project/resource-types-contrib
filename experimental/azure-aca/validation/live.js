const { randomBytes } = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { setTimeout: pause } = require('node:timers/promises');
const { az, check, CheckError, command, config, eq, get, modules, preflight, rad, record, wait } = require('./platform');
const { Run, containers, routes, packType, sameSet } = require('./ownership');
const { caller, runProbe } = require('./private-probe');

const appRoot = path.resolve(__dirname, '..');
const random = () => randomBytes(32).toString('hex');
const parameters = values => JSON.stringify({ parameters: Object.fromEntries(
  Object.entries(values).map(([key, value]) => [key, { value }])) });

function bootstrap(template, digests) {
  for (const name of modules) {
    const source = `'\${recipeRepository}/${name}:\${recipeTag}'`;
    check(template.includes(source), 'Expected recipe module is missing.');
    template = template.replaceAll(source, `'\${recipeRepository}/${name}:\${recipeTag}@${digests[name]}'`);
  }
  // A nonempty literal recipePacks array prevents rad 0.63 from injecting a shared default pack.
  return `${template}
@description('Dedicated Azure test subscription.')
param validationSubscription string

@description('Dedicated Azure test resource group.')
param validationGroup string

@description('Operator-owned Radius Bicep settings resource ID.')
param validationSettings string

resource demo 'Radius.Core/environments@2025-08-01-preview' = {
  name: 'demo'
  location: 'global'
  properties: {
    providers: {
      azure: {
        subscriptionId: validationSubscription
        resourceGroupName: validationGroup
      }
    }
    bicepSettings: validationSettings
    recipePacks: [pack.id]
  }
}
`;
}

async function prepare(c) {
  const dir = c.dir;
  for (const file of ['azure-aca.parameters.json', 'samples', 'validation']) {
    fs.cpSync(path.join(appRoot, file), path.join(dir, file), { recursive: true });
  }
  const pack = fs.readFileSync(path.join(appRoot, 'azure-aca.bicep'), 'utf8');
  fs.cpSync(path.join(appRoot, 'modules/dapr.bicep'), path.join(dir, 'modules/dapr.bicep'));
  fs.cpSync(path.join(appRoot, 'modules/ingress.bicep'), path.join(dir, 'modules/ingress.bicep'));
  fs.writeFileSync(path.join(dir, 'azure-aca.bicep'), bootstrap(pack, c.digests));
  fs.chmodSync(process.env.ACA_PROBE, 0o700);
  await command('rad', ['bicep', 'publish-extension', '-f', path.resolve(appRoot, '../../Dapr/stateStores/stateStores.yaml'),
    '--target', path.join(dir, 'stateStores.tgz')], { json: false, cwd: dir });
  if (c.tcp) await command('rad', ['bicep', 'publish-extension', '-f', path.resolve(appRoot, '../../Compute/containers/containers.yaml'),
    '--target', path.join(dir, 'containers.tgz')], { json: false, cwd: dir });
  fs.writeFileSync(path.join(dir, 'bicepconfig.json'), JSON.stringify({
    experimentalFeaturesEnabled: { ociEnabled: true },
    extensions: { radius: c.tcp ? `br:ghcr.io/radius-project/bicep-types-radius@${c.delegation.extensionDigest}` :
      'br:ghcr.io/radius-project/bicep-types-radius:0.63', stateStores: './stateStores.tgz', ...(c.tcp ? { containers: './containers.tgz' } : {}) },
  }));
  const sample = fs.readFileSync(path.join(dir, 'samples/radius-dapr.bicep'), 'utf8');
  const revised = sample.replace('env: { DAPR_HTTP_PORT:', `env: { CHECK_REVISION: { value: '${c.order}' }, DAPR_HTTP_PORT:`);
  check(sample !== revised, 'Dapr revision marker not inserted.');
  fs.writeFileSync(path.join(dir, 'samples/revision.bicep'), revised);
}

async function register(run) {
  const { c, prefix, appId, envId } = run;
  const parametersForPack = {
    recipeRepository: c.repository, recipeTag: c.tag, acaEnvironmentId: c.environmentId,
    acaLocation: c.region, allowHttpRoutes: ['aca-check', 'aca-tcp'].includes(run.app) && c.routes,
    validationSubscription: process.env.SUBSCRIPTION, validationGroup: c.group, validationSettings: c.bicepSettingsId,
  };
  if (['aca-check', 'aca-tcp'].includes(run.app)) Object.assign(parametersForPack, { acrLoginServer: c.registry, acrPullIdentityId: c.pullId });
  if (run.app === 'aca-tcp') parametersForPack.tcpIngress = [
    { targetPort: 6379, exposedPort: 16379 },
    { targetPort: 6380, exposedPort: 16380 },
    { targetPort: 9000 },
  ];
  if (run.app === 'dapr') parametersForPack.daprStateStore = {
    environmentId: envId, applicationId: appId, storeId: `${prefix}/Radius.Dapr/stateStores/orders`,
    consumers: { 'dapr-backend': `${prefix}/${containers}/dapr-backend` }, redisName: c.redis, identityName: c.stateIdentity,
  };
  await run.write(['deploy', 'azure-aca.bicep', '-p', '@azure-aca.parameters.json', '-p', '@/dev/stdin'],
    parameters(parametersForPack));
  const packId = `${prefix}/${packType}/azure-aca`;
  run.core.add(packId);
  run.core.add(envId);
  await run.verifyEnvironment();
  const pack = await rad('recipe-pack', 'show', 'azure-aca', '-g', run.group);
  const recipes = pack.properties.recipes;
  const expected = [containers, routes, 'Radius.Compute/persistentVolumes', 'Radius.Security/secrets'];
  if (run.app === 'dapr') expected.push('Radius.Dapr/stateStores');
  check(eq(pack.id, packId) && sameSet(Object.keys(recipes), expected) && expected.every(t => {
    const name = t.split('/')[1].toLowerCase();
    return recipes[t].source === `${c.repository}/${name}:${c.tag}@${c.digests[name]}`;
  }) &&
    eq(recipes[containers].parameters.acaEnvironmentId, c.environmentId) &&
    eq(recipes[routes].parameters.acaEnvironmentId, c.environmentId) &&
    !recipes[containers].parameters.externalIngressContainerId &&
    recipes[routes].parameters.allowHttpRoutes === parametersForPack.allowHttpRoutes, 'Wrong pack or exposure policy.');
  if (run.app === 'aca-tcp') {
    const condition = recipes[routes].delegateWhen;
    check(c.tcp && condition?.property === 'kind' && condition.equals === 'TCP' && condition.delegatesTo === containers &&
      sameSet(recipes[containers].acceptsDelegationFrom ?? [], [routes]) &&
      [containers, routes].every(type => require('node:util').isDeepStrictEqual(recipes[type].parameters.tcpIngress, parametersForPack.tcpIngress)),
    'Radius did not preserve conditional delegation and operator policy.');
  }
}

async function deploy(run, file, names, values = {}) {
  for (const name of names) run.planned.add(name);
  await run.write(['deploy', `${file}.bicep`, '-e', 'demo', '-p', '@/dev/stdin'], parameters(values));
  run.core.add(run.appId);
  await run.capture();
  await wait('Azure inventory convergence', () => run.inventory(), 120);
}

async function readyApp(run, name, previous) {
  const { id, properties } = run.owned.get(name);
  const host = `${id.split('/').pop()}.internal.${run.c.domain}`;
  const port = name === 'dapr-backend' ? 3000 : 8080;
  let app, revision;
  await wait('ready private sample', async () => {
    app = await get(id);
    const p = app.properties;
    const ingress = p.configuration.ingress;
    check(eq(app.id, id) && eq(p.environmentId ?? p.managedEnvironmentId, run.c.environmentId) &&
      ingress?.external === false && ingress.allowInsecure === false && ingress.targetPort === port &&
      ingress.fqdn === host && Object.values(properties.hosts).includes(host), 'Sample is not private or host changed.');
    revision = p.latestRevisionName;
    if (!revision || revision === previous || p.latestReadyRevisionName !== revision || p.provisioningState !== 'Succeeded') return false;
    check(revision.startsWith(`${app.name}--`) && /^[a-z0-9-]+$/.test(revision), 'Unexpected sample revision.');
    const latest = (await get(`${id}/revisions/${revision}`)).properties;
    const images = Object.values(properties.containers).map(v => v.image);
    const source = fs.readFileSync(path.join(run.c.dir, run.app === 'voting' ? 'samples/voting.bicep' : 'samples/radius-dapr.bicep'), 'utf8');
    const pins = [...source.matchAll(/image: '([^']+@sha256:[a-f0-9]{64})'/g)].map(m => m[1]);
    check(images.length === (run.app === 'voting' ? 6 : 1) && images.every(image => pins.includes(image)) &&
      sameSet(latest.template.containers.map(v => v.image), images), 'Unexpected sample image.');
    return latest.active && latest.healthState === 'Healthy' && latest.replicas === 1;
  });
  record('sample ready', { name, revision });
  return { app, revision };
}

async function samples(run) {
  const { c } = run;
  if (run.app === 'voting') {
    await deploy(run, 'samples/voting', ['voting-db', 'voting-frontend'], { postgresPassword: random() });
    const { app, revision } = await readyApp(run, 'voting-frontend');
    await runProbe(c, app.name, revision, 'voting', []);
    return;
  }
  const names = ['orders', 'dapr-backend', 'dapr-frontend'];
  await deploy(run, 'samples/radius-dapr', names);
  const front = await readyApp(run, 'dapr-frontend');
  const backend = await readyApp(run, 'dapr-backend');
  async function stateBinding(server) {
    const component = await get(run.owned.get('orders').id);
    const app = server.app;
    const vars = app.properties.template.containers[0].env;
    const metadata = Object.fromEntries(component.properties.metadata.map(m => [m.name, m.value]));
    check(component.properties.componentType === 'state.redis' && sameSet(component.properties.scopes, ['dapr-backend']) &&
      metadata.redisHost === `${c.redis}.${c.region}.redis.azure.net:10000` && eq(metadata.azureClientId, c.stateClientId) &&
      metadata.useEntraID === 'true' && metadata.enableTLS === 'true' && metadata.insecureSkipTLSVerify === 'false' &&
      app.properties.configuration.dapr.appId === 'dapr-backend' &&
      sameSet(Object.keys(app.identity.userAssignedIdentities), [c.stateId]) &&
      !Object.keys(front.app.identity?.userAssignedIdentities ?? {}).length &&
      vars.some(v => v.name === 'CONNECTION_ORDERS_COMPONENTNAME' && v.value === component.name),
    'Dapr identity, scope or binding mismatch.');
  }
  await stateBinding(backend);
  await runProbe(c, front.app.name, front.revision, 'dapr-submit', [c.order]);
  await runProbe(c, front.app.name, front.revision, 'dapr-read', [c.order]);
  await deploy(run, 'samples/revision', names);
  const next = await readyApp(run, 'dapr-backend', backend.revision);
  check(next.app.properties.template.containers[0].env.some(v => v.name === 'CHECK_REVISION' && v.value === c.order) &&
    (await readyApp(run, 'dapr-frontend')).revision === front.revision, 'Unexpected Dapr revision change.');
  await stateBinding(next);
  await wait('previous backend drained', async () => {
    const old = await get(`${backend.app.id}/revisions/${backend.revision}`);
    return old.properties.active === false && old.properties.replicas === 0;
  });
  await runProbe(c, front.app.name, front.revision, 'dapr-read', [c.order]);
}

async function inspectRoute(run, name, pathPrefix, peer = false) {
  const resource = run.owned.get(name);
  const route = await get(resource.id, '2025-07-01');
  const { fqdn, rules } = route.properties;
  check(eq(route.id, resource.id) && fqdn === resource.properties.listener.hostname &&
    /^[a-z0-9.-]+$/.test(fqdn) && fqdn.endsWith(`.${run.c.domain}`) && rules.length === (peer ? 2 : 1),
  'Unexpected fixture route.');
  for (const [index, rule] of rules.entries()) {
    const target = peer && index === 0 ? 'peer' : 'primary';
    const prefix = target === 'peer' ? '/peer' : pathPrefix;
    const match = rule.routes[0].match;
    check(rule.targets.length === 1 && rule.routes.length === 1 &&
      rule.targets[0].containerApp === run.owned.get(target).id.split('/').pop() &&
      (prefix === '/' ? match.prefix : match.pathSeparatedPrefix) === prefix, 'Route target or path changed.');
  }
  for (const [path, target] of peer ? [['/', 'primary'], ['/peer', 'peer'], ['/peer/item', 'peer'], ['/peers', 'primary']] : [[pathPrefix, 'primary']]) {
    const marker = run.owned.get(target).properties.containers.web.env.MARKER.value;
    await command(process.execPath, ['validation/verify.js', 'fixture', `https://${fqdn}${path}`, target, marker, 'none'],
      { json: false, cwd: run.c.dir, timeout: 95000 });
  }
  record('fixture route verified', { name, pathPrefix, peer });
}

async function tcpLifecycle(run) {
  const { c } = run;
  const names = ['tcp-server', 'cache', 'queue', 'primary', 'peer'];
  if (c.routes) names.push('check-one', 'check-two');
  else record('fixture routes skipped', { reason: 'not opted in' });
  const deployAll = () => deploy(run, 'validation/tcp', names, { image: c.imageA, allowHttpRoutes: c.routes });
  await deployAll();
  const id = run.owned.get('tcp-server').id;
  const host = `${id.split('/').pop()}.internal.${c.domain}`;
  let revision = (await get(id)).properties.latestRevisionName;
  let image = c.imageA;
  let secondPath = '/';
  const consumer = await get(run.owned.get('primary').id);
  const peer = await get(run.owned.get('peer').id);
  const env = consumer.properties.template.containers.find(item => item.name === 'web').env;
  check(env.some(e => e.name === 'CACHE_HOST' && e.value === host) && env.some(e => e.name === 'CACHE_PORT' && e.value === '16379'),
    'The consumer did not receive the computed TCP listener.');
  const inspect = async (ports, expectedImage = image) => {
    const owner = run.owned.get('tcp-server');
    check(eq(owner.id, id) && sameSet(Object.keys(owner.properties.hosts), ports.map(p => p === 9000 ? 'queue' : 'cache')) &&
      Object.values(owner.properties.hosts).every(v => v === host), 'TCP owner or hosts changed.');
    await wait('ready private TCP workload', async () => {
      const result = await get(id);
      const p = result.properties;
      check(eq(result.id, id) && eq(p.environmentId ?? p.managedEnvironmentId, c.environmentId) &&
        p.template.containers.length === 2 && p.template.containers.every(v => v.image === expectedImage),
      'Unexpected TCP owner, environment or image.');
      if (!p.latestRevisionName || p.provisioningState !== 'Succeeded' || p.latestReadyRevisionName !== p.latestRevisionName) return false;
      check((image === expectedImage) === (revision === p.latestRevisionName), 'Unexpected TCP revision transition.');
      revision = p.latestRevisionName;
      image = expectedImage;
      return true;
    });
    for (const sibling of [peer, consumer]) {
      const p = (await get(sibling.id)).properties;
      check(p.latestRevisionName === sibling.properties.latestRevisionName && p.latestReadyRevisionName === p.latestRevisionName,
        'A TCP-only change affected an HTTP peer.');
    }
    await runProbe(c, id.split('/').pop(), revision, 'tcp', ports.map(String));
    if (c.routes) {
      await inspectRoute(run, 'check-one', '/', true);
      await inspectRoute(run, 'check-two', secondPath);
    }
  };
  const replace = async (name, inputs) => {
    const { type } = run.owned.get(name);
    await run.write(['resource', 'create', type, `${run.prefix}/${type}/${name}`, '-f', '/dev/stdin'],
      JSON.stringify({ properties: { application: run.appId, environment: run.envId, ...inputs } }));
    await run.capture();
    check(await run.inventory(), 'A direct update changed the managed inventory.');
  };
  await inspect([6379, 9000]);
  await deployAll();
  await inspect([6379, 9000]);
  const workloads = structuredClone(run.owned.get('tcp-server').properties.containers);
  check(sameSet(Object.keys(workloads), ['cache', 'queue']), 'Unexpected TCP workload names.');
  for (const item of Object.values(workloads)) item.image = c.imageB;
  await replace('tcp-server', { replicas: 1, containers: workloads });
  await inspect([6379, 9000], c.imageB);
  await deploy(run, 'validation/tcp-route', ['cache'], { cachePort: 6380 });
  await inspect([6380, 9000]);
  if (c.routes) {
    secondPath = '/alternate';
    await replace('check-two', { rules: [{ matches: [{ httpPath: secondPath }], destinationContainer: {
      resourceId: `${run.prefix}/${containers}/primary`, containerName: 'web', containerPort: 8080,
    } }] });
    await inspect([6380, 9000]);
  }
  await run.remove('cache');
  await run.capture();
  await inspect([9000]);
  await run.remove('queue');
  await run.capture();
  await inspect([]);
  secondPath = '/';
  await deployAll();
  await inspect([6379, 9000], c.imageA);
}

async function lifecycle(run) {
  const { c } = run;
  const { current, diagnose, observe, probe, ready } = require('./observe');
  const { files } = require('./files');
  const workload = (target, image, marker, mode = 'fixed', extra = {}) =>
    deploy(run, 'validation/workload', [target], { target, image, marker, mode, ...extra });
  const primary = (marker, mode, extra) => workload('primary', c.imageB, marker, mode, extra);
  const route = (routeName, path = '/', includePeer = false) => deploy(run, 'validation/route', [routeName], { routeName, path, includePeer });
  const observePrimary = async (marker, mode = 'fixed', want = '1', other = {}, generation = 'none') => {
    const state = await observe({ target: 'primary', marker, mode, image: c.imageB, ...other }, want, generation);
    record('fixture observed', { marker, mode, want, revision: state.revision, health: state.latest.healthState,
      running: state.latest.runningState, replicas: state.latest.replicas, event: state.event });
    return state;
  };
  await deploy(run, 'validation/setup', []);
  await workload('primary', c.imageA, 'a');
  await workload('peer', c.imageA, 'a');
  const appId = run.owned.get('primary').id;
  const peerId = run.owned.get('peer').id;
  process.env.APP_ID = appId;
  const peer = { target: 'peer', marker: 'a', image: c.imageA, mode: 'fixed' };
  const originalPeer = await observe(peer, '1', 'none', undefined, peerId);
  const first = await observePrimary('a', 'fixed', '1', { image: c.imageA });
  await workload('primary', c.imageA, 'a');
  await observePrimary('a', 'fixed', '1', { image: c.imageA, revision: first.revision });
  if (c.routes) {
    for (const name of ['check-one', 'check-two']) {
      await route(name);
      await inspectRoute(run, name, '/');
    }
  } else record('fixture routes skipped', { reason: 'not opted in' });
  await primary('a', 'fixed');
  const changed = await observePrimary('a', 'fixed', '1', { previous: first.revision });
  if (c.routes) {
    await inspectRoute(run, 'check-one', '/');
    await inspectRoute(run, 'check-two', '/');
    await route('check-one', '/changed');
    await inspectRoute(run, 'check-one', '/changed');
    await inspectRoute(run, 'check-two', '/');
    await observePrimary('a', 'fixed', '1', { revision: changed.revision });
    await observe({ ...peer, revision: originalPeer.revision }, '1', 'none', undefined, peerId);
    await run.remove('check-one');
    await inspectRoute(run, 'check-two', '/');
    await workload('peer', c.imageA, 'peer-route');
    await route('check-one', '/', true);
    await inspectRoute(run, 'check-one', '/', true);
    await run.remove('check-one');
    await run.remove('check-two');
    await observePrimary('a', 'fixed', '1', { revision: changed.revision });
  } else await observe({ ...peer, revision: originalPeer.revision }, '1', 'none', undefined, peerId);
  await primary('off', 'headless');
  await observePrimary('off', 'headless', 'headless');
  check(!Object.keys(run.owned.get('primary').properties.hosts).length, 'Stale headless host.');
  await primary('b', 'fixed');
  await observePrimary('b');
  run.uncertain = true;
  const updates = await Promise.allSettled(['primary', 'peer'].map((target, i) =>
    command('rad', ['deploy', 'validation/workload.bicep', ...run.scope, '-e', 'demo', '-p', '@/dev/stdin'],
      { json: false, cwd: c.dir, timeout: 300000, input: parameters({ target, marker: `parallel${i + 1}`, image: i ? c.imageA : c.imageB }) })));
  run.uncertain = updates.some(r => r.status === 'rejected');
  check(!run.uncertain, 'Independent update failed. Reconcile before another write.');
  await run.capture();
  await observePrimary('parallel1');
  const control = await observe({ ...peer, marker: 'parallel2' }, '1', 'none', undefined, peerId);
  for (const mode of ['race', 'serial']) {
    run.uncertain = true;
    const output = await command(process.execPath, ['validation/compete.js', '--live', ...(mode === 'serial' ? ['--serial'] : [])],
      { cwd: c.dir, json: false, timeout: 1800000,
        env: { ...process.env, GROUP: run.group, PEER_ID: peerId, IMAGE_A: c.imageA, IMAGE_B: c.imageB } });
    const result = output.match(/^(explicit conflict|two verified serial full replacements|overlapping clients: two full replacements, not simultaneous writes); verified /m);
    check(result && result[1].startsWith('two verified serial') === (mode === 'serial'), 'Unconfirmed competing update.');
    const entries = output.split(/\r?\n/).filter(line => line.startsWith('{')).map(line => JSON.parse(line));
    const clients = entries.filter(e => e.target === 'primary');
    const history = entries.find(e => e.revisions);
    check(clients.length === 2 && Number.isInteger(history?.overlapMs) && (history.overlapMs > 0) === (mode === 'race'),
      'Incomplete competition evidence.');
    for (const client of clients) {
      check(/^(race|serial)-[a-f0-9]{8}-[01]$/.test(client.marker) && ['accepted', 'conflict'].includes(client.outcome),
        'Invalid competition receipt.');
      record('client', { mode, marker: client.marker, result: client.outcome, correlation: client.correlation, trace: client.trace });
    }
    run.uncertain = false;
    record('same-resource updates', { mode, result: result[1], overlapMs: history.overlapMs, revision: history.revision });
    await run.capture();
  }
  await primary('recovery', 'fixed');
  await observePrimary('recovery');
  await primary('wake', 'http');
  const zero = await observePrimary('wake', 'http', '0');
  const cold = Date.now();
  await probe(zero, { target: 'primary', marker: 'wake' }, 'none', Date.now() + 180000);
  record('cold request verified', { includingJobMs: Date.now() - cold });
  await observePrimary('wake', 'http', '1', { revision: zero.revision });
  for (const metric of ['cpu', 'memory']) {
    await primary(metric, metric);
    let initial;
    await wait('initial utilization replica', async () => {
      initial = await current(Date.now() + 60000);
      return ready(initial, { target: 'primary', marker: metric, mode: metric, image: c.imageB }, '1');
    }, 120);
    record('utilization baseline', { metric, revision: initial.revision, replicas: 1 });
    const scaled = await observePrimary(metric, metric, '2', { revision: initial.revision });
    await observePrimary(metric, metric, '1', { revision: scaled.revision });
  }
  await primary('badready', 'unready');
  const bad = await observePrimary('badready', 'unready', 'unready');
  await primary('healthy', 'fixed');
  await observePrimary('healthy', 'fixed', '1', { previous: bad.revision });
  const failUntil = Math.floor(Date.now() / 1000) + 180;
  await primary('restart', 'unhealthy', { failUntil });
  const restarted = await observePrimary('restart', 'unhealthy', 'restarted');
  check(await diagnose(restarted, { image: c.imageB }, Date.now() + 45000) === 'liveness-503', 'No liveness failure evidence.');
  record('restart observed', { revision: restarted.revision, event: 'liveness-503' });
  await pause(Math.max(0, (failUntil + 45) * 1000 - Date.now()));
  await observePrimary('restart', 'unhealthy', '1', { revision: restarted.revision });
  const missing = `${c.imageA.split('@')[0]}:missing-${c.order}`;
  const tags = await az('acr', 'repository', 'show-tags', '-n', c.acr, '--repository', c.imageA.split('@')[0].slice(c.registry.length + 1));
  check(Array.isArray(tags) && !tags.includes(`missing-${c.order}`), 'Missing-tag case is not isolated.');
  await workload('primary', missing, 'missing');
  const failed = await observePrimary('missing', 'fixed', 'missing', { image: missing });
  await primary('restored', 'fixed');
  const restored = await observePrimary('restored', 'fixed', '1', { previous: failed.revision });
  check(restored.app.configuration.registries.some(r => eq(r.identity, c.pullId) && r.server === c.registry), 'Pull identity changed.');
  const keys = generation => deploy(run, 'validation/setup', ['check-keys', 'check-left', 'check-right'],
    { firstKey: `first:${generation}:${random()}`, secondKey: `second:${generation}:${random()}` });
  await keys('first');
  for (const name of ['check-left', 'check-right']) await files(['before', run.owned.get(name).hash]);
  record('both SMB bindings verified');
  await primary('initial', 'seed');
  const seed = await observePrimary('initial', 'seed', '1', {}, 'first');
  await primary('persisted', 'storage');
  const stored = await observePrimary('persisted', 'storage', '1', { previous: seed.revision }, 'first');
  await require('./rotation').rotation([stored.revision, c.imageB], () => keys('rotated'));
  for (const name of ['check-left', 'check-right']) await files(['before', run.owned.get(name).hash]);
  await observe({ ...peer, marker: 'parallel2', revision: control.revision }, '1', 'none', undefined, peerId);
  record('automatic rotation and peer isolation verified', { revision: stored.revision });
}

async function evidence(run) {
  record('before cleanup', { group: run.group, uncertain: Boolean(run.uncertain) });
  let incomplete = false;
  for (const r of run.owned.values()) {
    if (r.type !== containers) continue;
    try {
      const app = await get(r.id);
      const revision = app.properties.latestRevisionName;
      check(eq(app.id, r.id) && revision.startsWith(`${app.name}--`) && /^ca-[a-f0-9]{16}--[a-z0-9-]+$/.test(revision),
        'Invalid evidence revision.');
      const latest = (await get(`${r.id}/revisions/${revision}`)).properties;
      record('revision', { name: r.name, revision, health: latest.healthState, running: latest.runningState,
        replicas: latest.replicas, ready: app.properties.latestReadyRevisionName === revision });
      const event = await require('./observe').diagnose({ appName: app.name, revision },
        { image: latest.template.containers[0].image }, Date.now() + 45000);
      record('system events', { name: r.name, revision, event: event ?? 'none matched' });
    } catch {
      record('revision evidence unavailable', { name: r.name });
      incomplete = true;
    }
  }
  check(!incomplete, 'Revision diagnostics incomplete.');
}

async function scenario(run, exercise, collect = evidence) {
  let failure;
  try {
    await run.create();
    await exercise(run);
  } catch (error) {
    failure = error;
    record('scenario failed', { app: run.app });
  }
  if (run.created) {
    try { await collect(run); } catch (error) {
      record('incomplete evidence', { group: run.group });
      failure ??= error;
    }
    try { await run.cleanup(); } catch (error) {
      record('cleanup incomplete; reconcile manually', { group: run.group });
      failure ??= error;
    }
  }
  if (failure) throw failure;
  record('scenario completed', { app: run.app });
}

async function main() {
  check(process.argv.length === 3 && process.argv[2] === '--live', 'Manual workflow only.');
  const c = config(process.env);
  fs.writeFileSync(process.env.ACA_EVIDENCE, '', { flag: 'wx', mode: 0o600 });
  c.dir = fs.mkdtempSync(path.join(process.env.RUNNER_TEMP, 'aca-'));
  c.order = randomBytes(16).toString('hex');
  Object.assign(process.env, { WORKSPACE: c.workspace, AZURE_RG: c.group, ACA_ENV: c.environment,
    SUBSCRIPTION: process.env.AZURE_SUBSCRIPTION_ID, ACA_PROBE: path.join(c.dir, 'validation/private-probe.js') });
  try {
    record('manual run', { commit: process.env.GITHUB_SHA, routes: c.routes, tcp: c.tcp });
    await preflight(c);
    await caller(c);
    process.env.ACA_DOMAIN = c.domain;
    await prepare(c);
    for (const app of c.tcp ? ['aca-tcp'] : ['voting', 'dapr', 'aca-check']) {
      await scenario(new Run(c, app), async run => {
        await register(run);
        if (app === 'aca-tcp') await tcpLifecycle(run);
        else if (app === 'aca-check') await lifecycle(run);
        else await samples(run);
      });
    }
  } catch (error) {
    record('run failed');
    throw error;
  } finally {
    fs.rmSync(c.dir, { recursive: true, force: true });
  }
}

if (require.main === module) main().catch(error => {
  console.error(error instanceof CheckError ? error.message : 'Validation failed. Inspect the sanitized evidence before another run.');
  process.exitCode = 1;
});

module.exports = { bootstrap, scenario, register, samples };
