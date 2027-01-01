const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const { randomUUID } = require('node:crypto');
const { Run, containers, routes, managed, suffix } = require('./ownership');
const { capacity, command, config, requireActions, target } = require('./platform');
const { runProbe } = require('./private-probe');
const { bootstrap, scenario, register, samples } = require('./live');

const hash = n => `sha256:${String(n).repeat(64)}`;
const settings = {
  group: 'dedicated', environment: 'ci', region: 'westus2', workspace: 'test', context: 'test', namespaceUid: randomUUID(),
  provisionerIdentity: 'provider', provisionerClientId: randomUUID(), provisionerObjectId: randomUUID(),
  bicepSettingsId: '/planes/radius/local/resourceGroups/platform/providers/Radius.Core/bicepSettings/private',
  redis: 'orders', stateIdentity: 'state', stateClientId: randomUUID(), pullIdentity: 'pull', pullClientId: randomUUID(),
  acr: 'acatest', repository: 'registry.example.invalid/private/aca', tag: 'release-1', job: 'probe', coreQuota: 'cores',
  probeImage: `acatest.azurecr.io/checks/browser@${hash(1)}`, imageA: `acatest.azurecr.io/checks/node@${hash(2)}`,
  imageB: `acatest.azurecr.io/checks/node@${hash(3)}`,
  digests: { containers: hash(1), routes: hash(2), persistentvolumes: hash(3), secrets: hash(4), statestores: hash(5) },
};
const env = {
  GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_REPOSITORY: 'radius-project/resource-types-contrib',
  GITHUB_REF: 'refs/heads/main', GITHUB_REF_PROTECTED: 'true', RECIPE_PLATFORM_FILTER: 'azure-aca',
  ACA_FIXTURE_ROUTES: 'false', ACA_CONFIG: JSON.stringify(settings), AZURE_SUBSCRIPTION_ID: randomUUID(),
  AZURE_CLIENT_ID: randomUUID(), AZURE_TENANT_ID: randomUUID(),
};

const read = value => ['az rest --method get', value];
function job(c) {
  return { id: c.jobId, identity: { type: 'UserAssigned', userAssignedIdentities: { [c.pullId]: {} } },
    properties: { environmentId: c.environmentId, provisioningState: 'Succeeded', template: { containers: [{ name: 'check', image: c.probeImage }] },
      configuration: { triggerType: 'Manual', replicaRetryLimit: 0, replicaTimeout: 120,
        manualTriggerConfig: { parallelism: 1, replicaCompletionCount: 1 }, identitySettings: [{ identity: c.pullId, lifecycle: 'None' }] } } };
}

// PATH contains only the stubs. An unexpected invocation fails instead of reaching a real CLI.
function fixture(t, app = 'voting') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'aca-cli-'));
  const old = { ...process.env };
  t.after(() => {
    process.env = old;
    fs.rmSync(dir, { recursive: true, force: true });
  });
  process.env = { ...env, PATH: dir, WORKSPACE: settings.workspace, SUBSCRIPTION: env.AZURE_SUBSCRIPTION_ID,
    AZURE_RG: settings.group, ACA_ENV: settings.environment,
    ACA_EVIDENCE: path.join(dir, 'events'), STUB: dir };
  for (const tool of ['az', 'rad', 'kubectl']) {
    fs.writeFileSync(path.join(dir, tool), `#!${process.execPath}
const fs = require('node:fs');
const dir = process.env.STUB;
const args = process.argv.slice(2);
const steps = JSON.parse(fs.readFileSync(dir + '/queue'));
const [prefix, reply, status] = steps.shift() || [];
fs.appendFileSync(dir + '/calls', JSON.stringify(['${tool}', ...args]) + '\\n');
if (!prefix || !('${tool} ' + args.join(' ')).startsWith(prefix)) process.exit(91);
fs.writeFileSync(dir + '/queue', JSON.stringify(steps));
if (args.includes('@/dev/stdin')) {
  const params = JSON.parse(fs.readFileSync('/dev/stdin', 'utf8')).parameters;
  if (!params) process.exit(92);
  if (args[1] === 'azure-aca.bicep' && (args.includes('-e') || params.validationSettings?.value !==
      JSON.parse(process.env.ACA_CONFIG).bicepSettingsId || params.validationSubscription?.value !== process.env.SUBSCRIPTION ||
      params.validationGroup?.value !== 'dedicated')) process.exit(93);
}
if (status) { console.error(reply); process.exit(status); }
console.log(JSON.stringify(reply));
`, { mode: 0o700 });
  }
  const c = { ...config(env), dir, domain: 'test.azurecontainerapps.io' };
  const run = new Run(c, app);
  const baseline = [c.jobId, c.environmentId, c.redisId, c.pullId, c.provisionerId, c.stateId,
    `${c.base}/Microsoft.ContainerRegistry/registries/${c.acr}`].map(id => ({ id }));
  const empty = ['az rest --method get', { value: [] }];
  const inventory = [['az resource list', baseline], empty, empty, empty, empty];
  const queue = (...steps) => fs.writeFileSync(path.join(dir, 'queue'), JSON.stringify(steps));
  const lines = file => fs.readFileSync(path.join(dir, file), 'utf8').trim().split('\n').map(line => JSON.parse(line));
  return { run, inventory, empty, queue, lines, done: () => assert.equal(fs.readFileSync(path.join(dir, 'queue'), 'utf8'), '[]') };
}

test('manual validation rejects untrusted refs, incorrect platforms, unapproved routes, mutable pins and quota gaps', () => {
  for (const override of [{ GITHUB_EVENT_NAME: 'pull_request' }, { GITHUB_REPOSITORY: 'other/fork' },
    { GITHUB_REF: 'refs/heads/pr' }, { GITHUB_REF_PROTECTED: 'false' }, { RECIPE_PLATFORM_FILTER: 'azure' },
    { ACA_FIXTURE_ROUTES: 'true' }, { ACA_CONFIG: JSON.stringify({ ...settings, tag: 'latest' }) },
    { ACA_CONFIG: JSON.stringify({ ...settings, imageA: 'acatest.azurecr.io/checks/node:latest' }) }]) {
    assert.throws(() => config({ ...env, ...override }));
  }
  const usage = [{ name: { value: 'cores' }, currentValue: 2, limit: 6 }];
  capacity(usage, 'cores', 4);
  assert.throws(() => capacity(usage, 'cores', 5));
  assert.throws(() => capacity([], 'cores', 1));
  const grants = [{ actions: ['Microsoft.App/*'], notActions: ['*/delete'] }];
  requireActions(grants, ['Microsoft.App/containerApps/read']);
  assert.throws(() => requireActions(grants, ['Microsoft.App/containerApps/delete']));
  assert.throws(() => requireActions([{ actions: ['*'], condition: 'limited' }], ['Microsoft.App/jobs/start/action']));
});

test('a wrong signed-in identity fails before any Radius access', async t => {
  const f = fixture(t);
  f.queue(['az account show', { id: env.AZURE_SUBSCRIPTION_ID, tenantId: env.AZURE_TENANT_ID,
    user: { type: 'servicePrincipal', name: randomUUID() }, state: 'Enabled' }]);
  await assert.rejects(target(f.run.c), /caller/);
  f.done();
  assert.equal(f.lines('calls').length, 1);
});

test('TCP requires approved build pins, the expected logical owner and no route-owned Azure resource', t => {
  assert.throws(() => config({ ...env, ACA_FIXTURE_TCP: 'true' }), /approved Radius build/);
  const delegation = { commit: 'a'.repeat(40), dynamicRpDigest: hash(1), extensionDigest: hash(2),
    applicationsRpDigest: hash(3), ucpDigest: hash(4), engineDigest: hash(5) };
  assert.throws(() => config({ ...env, ACA_FIXTURE_TCP: 'true',
    ACA_CONFIG: JSON.stringify({ ...settings, delegation: { ...delegation, engineDigest: 'latest' } }) }), /approved Radius build/);
  const c = config({ ...env, ACA_FIXTURE_TCP: 'true', ACA_CONFIG: JSON.stringify({ ...settings, delegation }) });
  assert.equal(c.tcp, true);
  assert.equal(c.routes, false);
  const { run } = fixture(t, 'aca-tcp');
  run.c.tcp = true;
  run.planned.add('cache');
  const targetId = `${run.prefix}/${containers}/tcp-server`;
  const hostname = `ca-${suffix(run, containers, 'tcp-server')}.internal.${run.c.domain}`;
  const route = { id: `${run.prefix}/${routes}/cache`, type: routes, name: 'cache', properties: {
    application: run.appId, environment: run.envId, provisioningState: 'Succeeded', kind: 'TCP',
    rules: [{ matches: [], destinationContainer: { resourceId: targetId, containerName: 'cache', containerPort: 6379 } }],
    status: { delegationTarget: targetId }, listener: { hostname, port: 16379, protocol: 'TCP' },
  } };
  assert.deepEqual(managed(run, route).ids, []);
  for (const mutate of [
    p => { p.listener.port = 6379; },
    p => { p.listener.hostname = 'wrong'; },
    p => { p.status.delegationTarget += '-other'; },
    p => { p.status.outputResources = [{ radiusManaged: true, id: run.c.environmentId }]; },
    p => { p.rules[0].matches = [{ httpPath: '/' }]; },
  ]) {
    const invalid = structuredClone(route);
    mutate(invalid.properties);
    assert.throws(() => managed(run, invalid), /TCP delegate/);
  }
});

test('direct TCP updates require the full ID from this run and never use a workspace default group', async t => {
  const f = fixture(t, 'aca-tcp');
  const { run } = f;
  run.created = true;
  run.owned.set('tcp-server', { type: containers, name: 'tcp-server' });
  const id = `${run.prefix}/${containers}/tcp-server`;
  const update = target => run.write(['resource', 'create', containers, target, '-f', '/dev/stdin'], '{}');
  await assert.rejects(update('tcp-server'), /direct update target/);
  await assert.rejects(update(id.replace(run.group, 'other')), /direct update target/);
  f.queue([`rad resource create ${containers} ${id}`, 'updated']);
  await update(id);
  assert.deepEqual(f.lines('calls'), [['rad', 'resource', 'create', containers, id, '-f', '/dev/stdin', '-w', settings.workspace]]);
  f.done();
});

test('the TCP probe rejects external additional mappings and verifies the exact private job arguments', async t => {
  const f = fixture(t, 'aca-tcp');
  const { c } = f.run;
  c.tcp = true;
  const app = 'ca-0123456789abcdef';
  const revision = `${app}--one`;
  const host = `${app}.internal.${c.domain}`;
  const extra = { external: true, targetPort: 9000, exposedPort: 9000 };
  const resource = { id: `${c.base}/Microsoft.App/containerApps/${app}`, properties: {
    environmentId: c.environmentId, latestRevisionName: revision, latestReadyRevisionName: revision,
    configuration: { ingress: { external: false, fqdn: host, transport: 'tcp', targetPort: 6379, exposedPort: 16379,
      additionalPortMappings: [extra] } },
  } };
  const inspect = () => runProbe(c, app, revision, 'tcp', ['6379', '9000']);
  f.queue(read(job(c)), f.empty, read(resource));
  await assert.rejects(inspect, /TCP mapping/);
  f.done();
  extra.external = false;
  const container = { command: ['node'], image: c.probeImage, args: ['/opt/check/validation/verify.js', 'tcp', `tcp://${host}/`, '6379', '9000'] };
  f.queue(read(job(c)), f.empty, read(resource), ['az rest --method post', { name: 'probe-tcp' }],
    read({ name: 'probe-tcp', properties: { status: 'Succeeded', template: { containers: [container] } } }));
  await inspect();
  f.done();
  assert.equal(f.lines('calls').filter(args => args.includes('post')).length, 1);
});

test('a failed lookup, existing group or failed create never arms cleanup', async t => {
  const f = fixture(t);
  for (const steps of [[['rad group list', 'unavailable', 1]], [['rad group list', [{ name: f.run.group }]]],
    [['rad group list', []], ['rad group create', 'unconfirmed', 1]]]) {
    f.queue(...f.inventory, ...steps);
    await assert.rejects(scenario(f.run, assert.fail));
    f.done();
    assert.ok(!f.run.created);
  }
  assert.ok(!f.lines('calls').some(args => args.includes('delete')));
});

test('unexpected infrastructure and incomplete listings prevent group creation', async t => {
  const f = fixture(t);
  const [[cmd, resources], ...children] = f.inventory;
  f.queue([cmd, resources.concat({ id: `${f.run.c.base}/Microsoft.App/containerApps/unrelated` })], ...children);
  await assert.rejects(f.run.create(), /baseline/);
  f.queue([cmd, resources], ['az rest', { value: [], nextLink: 'more' }]);
  await assert.rejects(f.run.create(), /Incomplete/);
  assert.ok(!f.lines('calls').some(args => args[0] === 'rad'));
});

test('an uncertain write is not replayed and diagnostics contain no transcript or input', async t => {
  const f = fixture(t);
  f.run.created = true;
  const id = randomUUID();
  f.queue(['rad deploy', `hidden-response\nERROR CODE: Conflict\nCorrelation ID: ${id}`, 1]);
  await assert.rejects(f.run.write(['deploy', 'app.bicep', '-p', '@/dev/stdin'],
    JSON.stringify({ parameters: { example: { value: 'hidden-input' } } })));
  await assert.rejects(f.run.write(['deploy', 'app.bicep']), /previous write/);
  await assert.rejects(f.run.cleanup(), /Uncertain/);
  const [event] = f.lines('events');
  assert.equal(event.code, 'Conflict');
  assert.equal(event.correlation, id);
  assert.equal(f.lines('calls').length, 1);
  assert.doesNotMatch(JSON.stringify([event, f.lines('calls')]), /hidden-/);
});

function registration(run) {
  const pack = `${run.prefix}/Radius.Core/recipePacks/azure-aca`;
  const template = bootstrap(fs.readFileSync(path.join(__dirname, '../azure-aca.bicep'), 'utf8'), run.c.digests);
  const types = [containers, 'Radius.Compute/routes', 'Radius.Compute/persistentVolumes', 'Radius.Security/secrets'];
  if (run.app === 'dapr') types.push('Radius.Dapr/stateStores');
  const recipes = Object.fromEntries(types.map(type => {
    const name = type.split('/')[1].toLowerCase();
    const source = `\${recipeRepository}/${name}:\${recipeTag}@${run.c.digests[name]}`;
    assert.ok(template.includes(`source: '${source}'`));
    return [type, { source: source.replace('${recipeRepository}', run.c.repository).replace('${recipeTag}', run.c.tag),
      parameters: { allowHttpRoutes: false, acaEnvironmentId: run.c.environmentId } }];
  }));
  const demo = { id: run.envId, properties: { recipePacks: [pack], bicepSettings: run.c.bicepSettingsId,
    providers: { azure: { subscriptionId: env.AZURE_SUBSCRIPTION_ID, resourceGroupName: run.c.group } } } };
  const resource = { id: pack, properties: { recipes } };
  return { demo, resource, steps: [
    [`rad deploy azure-aca.bicep -p @azure-aca.parameters.json -p @/dev/stdin -g ${run.group} -w test`, {}],
    ['rad env show', demo], ['rad recipe-pack show', resource],
  ] };
}

test('sample registration uses the default bindings and never enables sample routes', async t => {
  const f = fixture(t, 'dapr');
  const { run } = f;
  run.created = true;
  run.c.routes = true;
  const { demo, resource, steps } = registration(run);
  f.queue(...steps);
  await register(run);
  f.done();
  resource.properties.recipes['Radius.Compute/routes'].parameters.allowHttpRoutes = true;
  f.queue(...steps);
  await assert.rejects(register(run), /exposure/);
  demo.properties.bicepSettings = 'wrong';
  f.queue(['rad env show', demo]);
  await assert.rejects(run.verifyEnvironment(), /environment or settings/);
});

test('cleanup rejects foreign outputs and never replays a deletion with an uncertain outcome', async t => {
  const f = fixture(t, 'aca-check');
  const { run } = f;
  run.created = true;
  run.planned.add('primary');
  const id = `${run.c.base}/Microsoft.App/containerApps/ca-${suffix(run, containers, 'primary')}`;
  const resource = { id: `${run.prefix}/${containers}/primary`, type: containers, name: 'primary',
    properties: { application: run.appId, environment: run.envId, provisioningState: 'Succeeded',
      status: { outputResources: [{ radiusManaged: true, id }] } } };
  run.owned.set('primary', managed(run, resource));
  const foreign = structuredClone(resource);
  foreign.properties.status.outputResources[0].id = run.c.jobId;
  f.queue(['rad resource show', foreign]);
  await assert.rejects(run.remove('primary'), /outside/);
  f.queue(['rad resource show', resource], ['rad resource delete Radius.Compute/containers primary', 'unknown', 1]);
  await assert.rejects(run.remove('primary'));
  await assert.rejects(run.cleanup(), /Uncertain/);
  const deletes = f.lines('calls').filter(args => args.includes('delete'));
  assert.deepEqual(deletes, [['rad', 'resource', 'delete', containers, 'primary', '--yes', ...run.scope]]);
});

test('evidence precedes cleanup on either outcome, and cleanup cannot hide a failure', async t => {
  const { run, lines } = fixture(t);
  const steps = [];
  run.create = async () => { run.created = true; };
  const collect = async () => steps.push('capture');
  run.cleanup = async () => steps.push('cleanup');
  await scenario(run, async () => steps.push('success'), collect);
  run.cleanup = async () => { steps.push('cleanup'); throw new Error('cleanup failed'); };
  await assert.rejects(scenario(run, async () => { steps.push('failure'); throw new Error('original'); }, collect), /original/);
  assert.deepEqual(steps, ['success', 'capture', 'cleanup', 'failure', 'capture', 'cleanup']);
  assert.match(lines('events').at(-1).step, /cleanup incomplete/);
});

test('Voting bootstrap, app and vault cleanup stay inside the verified group and leave it empty', async t => {
  const f = fixture(t);
  const { run, inventory, empty } = f;
  const { c } = run;
  const types = ['Radius.Core/environments', 'Radius.Core/applications', 'Radius.Core/recipePacks', containers,
    'Radius.Compute/routes', 'Radius.Compute/persistentVolumes', 'Radius.Security/secrets', 'Radius.Dapr/stateStores'];
  const all = entries => [['rad resource-type list', types.map(Name => ({ Name }))],
    ...types.map(type => [`rad resource list ${type} -g ${run.group}`, entries[type] ?? []])];
  const groups = ['rad group list', [{ name: run.group }]];
  const { demo, resource: pack, steps } = registration(run);
  const app = { id: run.appId, properties: { environment: run.envId } };
  const secretType = 'Radius.Security/secrets';
  const secretHash = suffix(run, secretType, 'voting-db');
  const vault = `${c.base}/Microsoft.KeyVault/vaults/kv-${secretHash}`;
  const reader = `${c.base}/Microsoft.ManagedIdentity/userAssignedIdentities/id-${secretHash}`;
  const grant = `${vault}/providers/Microsoft.Authorization/roleAssignments/${randomUUID()}`;
  const appId = `${c.base}/Microsoft.App/containerApps/ca-${suffix(run, containers, 'voting-frontend')}`;
  const name = appId.split('/').pop();
  const revision = `${name}--original`;
  const workload = (type, name, ids) => ({ id: `${run.prefix}/${type}/${name}`, type, name, properties: {
    environment: run.envId, application: run.appId, provisioningState: 'Succeeded',
    status: { outputResources: ids.map(id => ({ id, radiusManaged: true })) },
  } });
  const frontend = workload(containers, 'voting-frontend', [appId, appId]);
  const source = fs.readFileSync(path.join(__dirname, '../samples/voting.bicep'), 'utf8');
  fs.mkdirSync(path.join(c.dir, 'samples'));
  fs.writeFileSync(path.join(c.dir, 'samples/voting.bicep'), source);
  const images = [...source.matchAll(/image: '([^']+)'/g)].map((m, i) => ({ name: `app-${i}`, image: m[1] }));
  const fqdn = `${name}.internal.${c.domain}`;
  frontend.properties.containers = Object.fromEntries(images.map(container => [container.name, container]));
  frontend.properties.hosts = { frontend: fqdn };
  const deployed = { id: appId, name, properties: { latestRevisionName: revision, latestReadyRevisionName: revision,
    environmentId: c.environmentId, provisioningState: 'Succeeded',
    configuration: { ingress: { external: false, allowInsecure: false, targetPort: 8080, fqdn } } } };
  const latest = { properties: { active: true, healthState: 'Healthy', runningState: 'RunningAtMaxScale', replicas: 1,
    template: { containers: images } } };
  const probe = { command: ['node'], image: c.probeImage, args: ['/opt/check/validation/verify.js', 'voting', `https://${fqdn}/`] };
  const secret = workload(secretType, 'voting-db', [vault, reader, grant, `${vault}/secrets/value`]);
  const principalId = randomUUID();
  const capture = [['rad resource list Radius.Core/applications', [app]], ['rad resource list -g', [frontend, secret]],
    read({ properties: { principalId } }), read({ properties: { principalId, scope: vault,
      roleDefinitionId: `${c.subscription}/providers/Microsoft.Authorization/roleDefinitions/4633458b-17de-408a-b874-0445c86b69e6` } })];
  const withOutputs = (...ids) => [['az resource list', [...inventory[0][1], ...ids.map(id => ({ id }))]], ...inventory.slice(1)];
  const platform = [
    ['az account show', { id: env.AZURE_SUBSCRIPTION_ID, tenantId: env.AZURE_TENANT_ID,
      user: { type: 'servicePrincipal', name: env.AZURE_CLIENT_ID }, state: 'Enabled' }],
    ['rad workspace show -w test -o json', { connection: { kind: 'kubernetes', context: c.context } }],
    ['kubectl --context test get namespace', { metadata: { uid: c.namespaceUid } }],
    ['kubectl --context test -n radius-system', { status: { readyReplicas: 1 },
      spec: { template: { spec: { containers: [{ image: 'ghcr.io/radius-project/dynamic-rp:0.63.0' }] } } } }],
    ['rad credential show', { AzureCredentials: { Kind: 'WorkloadIdentity',
      WorkloadIdentity: { ClientID: c.provisionerClientId, TenantID: env.AZURE_TENANT_ID } } }],
    read({ id: c.environmentId, properties: { provisioningState: 'Succeeded', defaultDomain: c.domain },
      location: c.region, tags: { purpose: 'azure-aca-ci' } }),
    ['az group show', { id: c.rg, location: c.region, tags: { purpose: 'azure-aca-ci' } }],
  ];
  const remove = (type, name, resource) => [[`rad resource show ${type} ${name}`, resource], [`rad resource delete ${type} ${name}`, {}]];
  f.queue(...inventory, ['rad group list', []], [`rad group create ${run.group}`, {}], groups, ...all({}),
    ...steps, ['rad deploy samples/voting.bicep -e demo', {}], ...capture, ...withOutputs(appId, vault, reader),
    read(deployed), read(latest), read(job(c)), empty, read(deployed), ['az rest --method post', { name: 'probe-voting' }],
    read({ name: 'probe-voting', properties: { status: 'Succeeded', template: { containers: [probe] } } }),
    read(deployed), read(latest),
    ['az containerapp logs show', { RevisionName: revision, Reason: 'Started', Msg: 'hidden-provider-payload' }],
    groups, ...platform, read(job(c)), empty, ['rad env show', demo], ...capture, ...withOutputs(appId, vault, reader),
    ...all({ 'Radius.Core/environments': [demo], 'Radius.Core/recipePacks': [pack], 'Radius.Core/applications': [app],
      [containers]: [frontend], [secretType]: [secret] }),
    ...remove(containers, 'voting-frontend', frontend), ...withOutputs(vault, reader),
    ...remove(secretType, 'voting-db', secret), ...inventory, empty,
    ...remove('Radius.Core/applications', 'voting', app), ...remove('Radius.Core/environments', 'demo', demo),
    ...remove('Radius.Core/recipePacks', 'azure-aca', pack),
    ...all({}), [`rad group delete ${run.group}`, {}], ['rad group list', []], ...inventory);
  await scenario(run, async () => {
    await register(run);
    await samples(run);
  });
  f.done();
  const events = f.lines('events');
  assert.equal(events.find(e => e.step === 'revision').health, 'Healthy');
  const captured = events.findIndex(e => e.step === 'system events');
  assert.ok(captured >= 0 && captured < events.findIndex(e => e.step === 'before resource removal'));
  assert.doesNotMatch(JSON.stringify(events), /hidden-provider-payload|@sha256:/);
  const deletes = f.lines('calls').filter(args => args.includes('delete'));
  assert.deepEqual(deletes.map(args => args[1] === 'resource' ? args[4] : args[3]),
    ['voting-frontend', 'voting-db', 'voting', 'demo', 'azure-aca', run.group]);
  assert.ok(deletes.every(args => args.includes(run.group) && !args.includes('--force')));
  f.queue(['rad resource list Radius.Core/applications', [{ ...app, id: 'foreign' }]]);
  await assert.rejects(run.capture(), /missing application owner/);
  f.queue(...all({ [containers]: [{ id: `${run.prefix}/${containers}/unknown` }] }));
  await assert.rejects(run.verifyGroup([]), /Unexpected resources/);
  f.done();
});

test('a private job success with different arguments is rejected without a second submission', async t => {
  const f = fixture(t);
  const { c } = f.run;
  const app = 'ca-0123456789abcdef';
  const revision = `${app}--one`;
  const resource = { id: `${c.base}/Microsoft.App/containerApps/${app}`, properties: { environmentId: c.environmentId,
    latestRevisionName: revision, latestReadyRevisionName: revision, configuration: {
      ingress: { external: false, allowInsecure: false, targetPort: 8080, fqdn: `${app}.internal.${c.domain}` },
    } } };
  f.queue(read(job(c)), f.empty, read(resource), ['az rest --method post', { name: 'probe-one' }],
    read({ name: 'probe-one', properties: { status: 'Succeeded', template: {
      containers: [{ command: ['node'], image: c.probeImage, args: ['different'] }],
    } } }));
  await assert.rejects(runProbe(c, app, revision, 'voting', []), /did not match/);
  f.done();
  resource.properties.configuration.ingress.external = true;
  f.queue(read(job(c)), f.empty, read(resource));
  await assert.rejects(runProbe(c, app, revision, 'voting', []), /target changed/);
  assert.equal(f.lines('calls').filter(args => args.includes('post')).length, 1);
});

test('the fixture adapter emits only the exact receipt for the pinned job execution', async t => {
  const f = fixture(t);
  const { c } = f.run;
  const app = 'ca-0123456789abcdef';
  const revision = `${app}--one`;
  const fqdn = `${app}.internal.${c.domain}`;
  const resource = { id: `${c.base}/Microsoft.App/containerApps/${app}`, properties: { environmentId: c.environmentId,
    latestRevisionName: revision, latestReadyRevisionName: revision, configuration: {
      ingress: { external: false, allowInsecure: false, targetPort: 8080, fqdn },
    } } };
  const args = ['peer', 'parallel2', 'none'];
  const container = { command: ['node'], image: c.probeImage,
    args: ['/opt/check/validation/verify.js', 'fixture', `https://${fqdn}/`, ...args] };
  f.queue(read(job(c)), f.empty, read(resource), ['az rest --method post', { name: 'probe-two' }],
    read({ name: 'probe-two', properties: { status: 'Succeeded', template: { containers: [container] } } }));
  const output = await command(process.execPath, [require.resolve('./private-probe'), app, ...args, revision],
    { json: false, env: { ...process.env, ACA_DOMAIN: c.domain } });
  assert.equal(output.trim(), 'Fixture verified');
  f.done();
  assert.equal(f.lines('events').at(-1).execution, 'probe-two');
});
