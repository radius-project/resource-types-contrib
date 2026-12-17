const { execFile } = require('node:child_process');
const { appendFileSync } = require('node:fs');
const { setTimeout: pause } = require('node:timers/promises');
const { promisify } = require('node:util');

const execute = promisify(execFile);
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const digest = /^sha256:[0-9a-f]{64}$/;
const modules = ['containers', 'secrets', 'persistentvolumes', 'routes', 'statestores'];
const types = ['Radius.Core/applications', 'Radius.Core/environments', 'Radius.Core/recipePacks',
  'Radius.Compute/containers', 'Radius.Compute/routes', 'Radius.Compute/persistentVolumes',
  'Radius.Security/secrets', 'Radius.Dapr/stateStores'];

class CheckError extends Error {}

function check(condition, message) {
  if (!condition) throw new CheckError(message);
}

function config(env) {
  check(env.GITHUB_EVENT_NAME === 'workflow_dispatch' && env.GITHUB_REPOSITORY === 'radius-project/resource-types-contrib' &&
    env.GITHUB_REF === 'refs/heads/main' && env.GITHUB_REF_PROTECTED === 'true' && env.RECIPE_PLATFORM_FILTER === 'azure-aca' &&
    ['true', 'false'].includes(env.ACA_FIXTURE_ROUTES), 'Expected a trusted manual azure-aca run.');
  const c = JSON.parse(env.ACA_CONFIG);
  const routes = env.ACA_FIXTURE_ROUTES === 'true';
  const tcp = env.ACA_FIXTURE_TCP === 'true';
  check(env.ACA_FIXTURE_TCP === undefined || ['true', 'false'].includes(env.ACA_FIXTURE_TCP), 'Invalid TCP fixture selection.');
  check(!tcp || (/^[0-9a-f]{40}$/.test(c.delegation?.commit) &&
    ['dynamicRpDigest', 'applicationsRpDigest', 'ucpDigest', 'engineDigest', 'extensionDigest'].every(key => digest.test(c.delegation[key]))),
  'TCP requires an approved Radius build, control plane, engine and extension.');
  check(!routes || c.allowFixtureRoutes === true, 'Fixture routes require separate environment approval.');
  check([env.AZURE_CLIENT_ID, env.AZURE_SUBSCRIPTION_ID, env.AZURE_TENANT_ID, c.namespaceUid, c.provisionerClientId,
    c.provisionerObjectId, c.stateClientId, c.pullClientId].every(x => uuid.test(x)) &&
    [c.group, c.environment, c.region, c.workspace, c.context, c.redis, c.stateIdentity, c.pullIdentity, c.provisionerIdentity, c.job, c.tag]
      .every(x => typeof x === 'string' && /^[a-z0-9][a-z0-9_.-]*$/i.test(x)) &&
    /^[a-z0-9]+$/.test(c.region) && /^[a-z0-9]{5,50}$/.test(c.acr) &&
    /^[a-z0-9][a-z0-9.-]+\.[a-z0-9-]+(?::\d{1,5})?\/[a-z0-9]+(?:[._/-][a-z0-9]+)*$/.test(c.repository) &&
    /^\/planes\/radius\/local\/resourcegroups\/[a-z0-9_-]+\/providers\/radius\.core\/bicepsettings\/[a-z0-9_-]+$/i.test(c.bicepSettingsId) &&
    !/^(latest|edge)$/i.test(c.tag) &&
    modules.every(m => digest.test(c.digests[m])) && typeof c.coreQuota === 'string' && /core/i.test(c.coreQuota) &&
    new Set([c.stateClientId, c.pullClientId, c.provisionerClientId, env.AZURE_CLIENT_ID].map(id => id.toLowerCase())).size === 4,
  'Invalid protected platform configuration.');
  const registry = `${c.acr}.azurecr.io`;
  const pinned = image => image?.startsWith(`${registry}/`) && /^[a-z0-9./_-]+@sha256:[a-f0-9]{64}$/.test(image);
  check([c.imageA, c.imageB, c.probeImage].every(pinned) && c.imageA !== c.imageB &&
    c.imageA.split('@')[0] === c.imageB.split('@')[0], 'Expected approved digest-pinned images.');
  const subscription = `/subscriptions/${env.AZURE_SUBSCRIPTION_ID}`;
  const rg = `${subscription}/resourceGroups/${c.group}`;
  const base = `${rg}/providers`;
  const environment = `${base}/Microsoft.App/managedEnvironments/${c.environment}`;
  return { ...c, routes, tcp, subscription, rg, base, registry, environmentId: environment,
    jobId: `${base}/Microsoft.App/jobs/${c.job}`,
    redisId: `${base}/Microsoft.Cache/redisEnterprise/${c.redis}`,
    provisionerId: `${base}/Microsoft.ManagedIdentity/userAssignedIdentities/${c.provisionerIdentity}`,
    stateId: `${base}/Microsoft.ManagedIdentity/userAssignedIdentities/${c.stateIdentity}`,
    pullId: `${base}/Microsoft.ManagedIdentity/userAssignedIdentities/${c.pullIdentity}` };
}

function record(step, fields = {}) {
  const line = JSON.stringify({ time: new Date().toISOString(), step, ...fields }, (key, value) => {
    if (key === 'revision') return /^ca-[a-f0-9]{16}--[a-z0-9-]+$/.test(value) ? value : 'unknown';
    if (key === 'health') return ['Healthy', 'Unhealthy', 'None'].includes(value) ? value : 'unknown';
    if (key === 'running') return ['Running', 'RunningAtMaxScale', 'Activating', 'ActivationFailed', 'Scaling', 'ScaledToZero',
      'Failed', 'Stopped', 'Processing', 'Degraded', 'Unknown'].includes(value) ? value : 'unknown';
    if (key === 'replicas') return Number.isInteger(value) ? value : null;
    return value;
  });
  appendFileSync(process.env.ACA_EVIDENCE, `${line}\n`, { mode: 0o600 });
  // The private caller reserves stdout for the exact verify.js receipt.
  console.error(line);
}

function diagnostic(text) {
  const code = text.match(/(?:^ERROR CODE:\s*|"code"\s*:\s*")([a-zA-Z]+)\b/im)?.[1];
  return {
    code: /^(Conflict|AnotherOperationInProgress|InvalidTemplate|DeploymentFailed|ResourceNotFound|AuthorizationFailed|Forbidden|BadRequest|QuotaExceeded|ResourceDeploymentFailure|TooManyRequests|AccountNotFound)$/i.test(code) ? code : 'unclassified',
    correlation: text.match(/(?:Correlation ID:|"correlationId"\s*:\s*")\s*([a-f0-9-]{36})\b/i)?.[1],
    trace: text.match(/TraceId:\s*([0-9a-f]{32})\b/i)?.[1],
  };
}

// Do not propagate process errors: they include the command, arguments and raw output.
async function command(tool, args, { input, timeout = 45000, json = true, cwd, env = process.env } = {}) {
  // rad reopens /dev/stdin. Linux cannot reopen Node's socket pair, so give rad an anonymous pipe.
  const options = { cwd, env, timeout, killSignal: 'SIGKILL', maxBuffer: 8 * 1024 * 1024 };
  const call = input === undefined ? execute(tool, args, options) :
    execute('/bin/bash', ['-c', 'exec "$@" < <(/bin/cat)', 'stdin', tool, ...args], options);
  let inputError;
  call.child.stdin.on('error', error => { inputError = error; });
  call.child.stdin.end(input);
  try {
    const { stdout } = await call;
    if (inputError) throw inputError;
    return json ? JSON.parse(stdout) : stdout;
  } catch (error) {
    record('command failed', { tool: tool === process.execPath ? 'node' : tool, timeout: Boolean(error.killed),
      ...diagnostic(`${error.stdout}\n${error.stderr}`) });
    throw new CheckError(`${tool} failed or returned invalid data. Do not repeat an uncertain write.`);
  }
}

const az = (...args) => command('az', [...args, '--subscription', process.env.AZURE_SUBSCRIPTION_ID, '--only-show-errors', '-o', 'json']);
const rad = (...args) => command('rad', [...args, '-w', process.env.WORKSPACE, '-o', 'json']);
const get = (id, api = '2025-01-01') => az('rest', '--method', 'get', '--url', `${id}?api-version=${api}`);
const eq = (a, b) => typeof a === 'string' && typeof b === 'string' && a.toLowerCase() === b.toLowerCase();

async function list(id, version) {
  const page = await get(id, version);
  check(Array.isArray(page.value) && !page.nextLink, 'Incomplete provider inventory.');
  return page.value;
}

async function wait(label, predicate, seconds = 300) {
  const end = Date.now() + seconds * 1000;
  while (Date.now() < end) {
    if (await predicate()) return;
    await pause(5000);
  }
  throw new CheckError(`Timed out: ${label}.`);
}

function capacity(usage, name, need) {
  const entries = usage.filter(u => eq(u.name?.value, name));
  const [u] = entries;
  check(entries.length === 1 && Number.isFinite(u.limit) && Number.isFinite(u.currentValue) &&
    u.currentValue >= 0 && u.limit - u.currentValue >= need, 'Insufficient or unknown quota.');
}

function requireActions(grants, actions) {
  function matches(pattern, action) {
    return new RegExp(`^${pattern.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replaceAll('*', '.*')}$`, 'i').test(action);
  }
  for (const action of actions) {
    check(grants.some(g => !g.condition && g.actions?.some(p => matches(p, action)) &&
      !g.notActions?.some(p => matches(p, action))), `Missing permission: ${action}.`);
  }
}

async function permissions(c) {
  const permissions = await list(`${c.rg}/providers/Microsoft.Authorization/permissions`, '2022-04-01');
  requireActions(permissions, ['Microsoft.App/jobs/start/action', 'Microsoft.App/jobs/executions/read',
    'Microsoft.App/containerApps/read', 'Microsoft.App/containerApps/revisions/read',
    'Microsoft.App/managedEnvironments/read', 'Microsoft.Authorization/roleAssignments/read',
    'Microsoft.App/containerApps/getAuthToken/action', 'Microsoft.App/containerApps/revisions/replicas/read']);
  const provisioner = await get(c.provisionerId, '2023-01-31');
  check(eq(provisioner.properties.clientId, c.provisionerClientId) &&
    eq(provisioner.properties.principalId, c.provisionerObjectId), 'Wrong provisioning principal.');
  const roles = await az('role', 'assignment', 'list', '--scope', c.rg, '--include-inherited', '--fill-principal-name', 'false');
  const ids = new Set(roles.filter(r => eq(r.principalId, c.provisionerObjectId) && !r.condition &&
    (eq(r.scope, c.rg) || eq(r.scope, c.subscription))).map(r => r.roleDefinitionId));
  const grants = [];
  for (const id of ids) {
    check(/^\/(?:subscriptions\/[a-f0-9-]+\/)?providers\/Microsoft\.Authorization\/roleDefinitions\/[a-f0-9-]+$/i.test(id),
      'Invalid role reference.');
    grants.push(...(await get(id, '2022-04-01')).properties.permissions);
  }
  const resources = ['Microsoft.App/containerApps', 'Microsoft.App/managedEnvironments/daprComponents',
    'Microsoft.App/managedEnvironments/storages', 'Microsoft.ManagedIdentity/userAssignedIdentities',
    'Microsoft.KeyVault/vaults', 'Microsoft.Storage/storageAccounts', 'Microsoft.Storage/storageAccounts/fileServices/shares',
    'Microsoft.Authorization/roleAssignments', 'Microsoft.Resources/deployments'];
  if (c.routes) resources.push('Microsoft.App/managedEnvironments/httpRouteConfigs');
  requireActions(grants, [...resources.flatMap(r => ['read', 'write', 'delete'].map(op => `${r}/${op}`)),
    'Microsoft.App/managedEnvironments/read', 'Microsoft.App/managedEnvironments/join/action',
    'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action', 'Microsoft.Storage/storageAccounts/listKeys/action',
    'Microsoft.KeyVault/vaults/secrets/write', 'Microsoft.Cache/redisEnterprise/read', 'Microsoft.Cache/redisEnterprise/databases/read']);
}

async function target(c) {
  const account = await az('account', 'show');
  check(eq(account.id, process.env.AZURE_SUBSCRIPTION_ID) && eq(account.tenantId, process.env.AZURE_TENANT_ID) &&
    eq(account.user?.name, process.env.AZURE_CLIENT_ID) && account.user.type === 'servicePrincipal' && account.state === 'Enabled',
  'Unexpected Azure tenant, subscription or caller.');
  const workspace = await rad('workspace', 'show');
  check(workspace.connection?.kind === 'kubernetes' && workspace.connection.context === c.context && !workspace.environment &&
    !workspace.application, 'Wrong Radius workspace or unexpected default environment.');
  const ns = await command('kubectl', ['--context', c.context, 'get', 'namespace', 'radius-system', '-o', 'json']);
  check(ns.metadata.uid === c.namespaceUid, 'Wrong Radius installation.');
  const deployments = c.tcp ? [
    ['dynamic-rp', `dynamic-rp@${c.delegation.dynamicRpDigest}`],
    ['applications-rp', `applications-rp@${c.delegation.applicationsRpDigest}`],
    ['ucp', `ucpd@${c.delegation.ucpDigest}`],
    ['bicep-de', `deployment-engine@${c.delegation.engineDigest}`],
  ] : [['dynamic-rp', 'dynamic-rp:0.63.0']];
  for (const [name, image] of deployments) {
    const provider = await command('kubectl', ['--context', c.context, '-n', 'radius-system', 'get', 'deployment', name, '-o', 'json']);
    check(provider.status.readyReplicas > 0 && provider.spec.template.spec.containers.some(container =>
      container.image === `ghcr.io/radius-project/${image}`), 'Wrong Radius provider version or readiness.');
    if (c.tcp) check(provider.status.observedGeneration === provider.metadata.generation &&
      provider.status.updatedReplicas === provider.spec.replicas && provider.status.readyReplicas === provider.spec.replicas &&
      provider.status.replicas === provider.spec.replicas, 'Incomplete Radius deployment rollout.');
  }
  const credential = (await rad('credential', 'show', 'azure')).AzureCredentials;
  check(credential?.Kind === 'WorkloadIdentity' && eq(credential.WorkloadIdentity.ClientID, c.provisionerClientId) &&
    eq(credential.WorkloadIdentity.TenantID, account.tenantId), 'Wrong Radius workload identity.');
  const env = await get(c.environmentId);
  const group = await az('group', 'show', '-n', c.group);
  check(eq(group.id, c.rg) && eq(group.location, c.region) && group.tags?.purpose === 'azure-aca-ci' &&
    eq(env.id, c.environmentId) && env.tags?.purpose === 'azure-aca-ci' &&
    env.location.replaceAll(' ', '').toLowerCase() === c.region && env.properties.provisioningState === 'Succeeded' &&
    /^[a-z0-9.-]+\.azurecontainerapps\.io$/.test(env.properties.defaultDomain), 'Wrong ACA environment, tag, region or state.');
  return env.properties.defaultDomain;
}

async function preflight(c) {
  const version = await command('rad', ['version', '--cli'], { json: false });
  const expected = c.tcp ? version.trim().split(/\s+/).at(-1) === c.delegation.commit && /\s0\.46\.1\s/.test(version)
    : /^0\.63\.0\s+v0\.63\.0\s+0\.46\.1\s/m.test(version);
  check(expected && process.versions.node.startsWith('24.'), 'Unexpected validation tool versions.');
  c.domain = await target(c);
  const registered = await rad('resource-type', 'list');
  check(types.every(type => registered.some(t => t.Name === type && t.APIVersionList.includes('2025-08-01-preview'))),
    'Missing Radius type or API version.');
  if (c.tcp) {
    const route = await rad('resource-type', 'show', 'Radius.Compute/routes');
    const schema = route.APIVersions?.['2025-08-01-preview']?.Schema;
    check(eq(schema?.properties?.rules?.items?.properties?.destinationContainer?.properties?.resourceId?.['x-radius-resource-reference'],
      'Radius.Compute/containers'), 'Missing typed route destination.');
    const container = await rad('resource-type', 'show', 'Radius.Compute/containers');
    const workload = container.APIVersions?.['2025-08-01-preview']?.Schema?.properties?.containers?.additionalProperties;
    check(workload?.properties?.ports?.additionalProperties?.properties?.appProtocol?.type === 'string',
      'Missing application protocol on container ports.');
    record('TCP prerequisites verified', { build: c.delegation.commit, engine: c.delegation.engineDigest, extension: c.delegation.extensionDigest });
  }
  for (const ns of ['Microsoft.App', 'Microsoft.Cache', 'Microsoft.Storage', 'Microsoft.KeyVault', 'Microsoft.ManagedIdentity', 'Microsoft.ContainerRegistry']) {
    check((await az('provider', 'show', '-n', ns)).registrationState === 'Registered', `Provider not registered: ${ns}.`);
  }
  await permissions(c);
  capacity(await list(`${c.environmentId}/usages`, '2025-07-01'), c.coreQuota, 4);
  capacity(await list(`${c.subscription}/providers/Microsoft.Storage/locations/${c.region}/usages`, '2023-05-01'), 'StorageAccounts', 2);
  const redis = await get(c.redisId, '2025-04-01');
  const db = await get(`${c.redisId}/databases/default`, '2025-04-01');
  const state = await get(c.stateId, '2023-01-31');
  const pull = await get(c.pullId, '2023-01-31');
  check(eq(redis.id, c.redisId) && eq(db.id, `${c.redisId}/databases/default`) &&
    redis.properties.hostName === `${c.redis}.${c.region}.redis.azure.net` &&
    db.properties.port === 10000 && db.properties.clientProtocol === 'Encrypted' &&
    ['EnterpriseCluster', 'NoCluster'].includes(db.properties.clusteringPolicy) &&
    eq(state.properties.clientId, c.stateClientId) && eq(pull.properties.clientId, c.pullClientId), 'Redis or identity mismatch.');
  const policies = await list(`${db.id}/accessPolicyAssignments`, '2025-04-01');
  check(policies.some(a => eq(a.properties.user?.objectId, state.properties.principalId) && a.properties.provisioningState === 'Succeeded'),
    'Missing Redis data user.');
  const acr = `${c.base}/Microsoft.ContainerRegistry/registries/${c.acr}`;
  const registry = await get(acr, '2023-07-01');
  check(eq(registry.id, acr) && registry.properties.loginServer === c.registry &&
    registry.properties.provisioningState === 'Succeeded', 'Unexpected workload registry.');
  const pullRoles = await az('role', 'assignment', 'list', '--scope', acr, '--include-inherited', '--fill-principal-name', 'false');
  check(pullRoles.some(r => eq(r.scope, acr) && eq(r.principalId, pull.properties.principalId) && !r.condition &&
    ['AcrPull', 'Container Registry Repository Reader'].includes(r.roleDefinitionName)), 'Missing registry pull grant.');
  for (const name of modules) {
    const resolved = await command('oras', ['resolve', `${c.repository}/${name}:${c.tag}`], { json: false });
    check(resolved.trim() === c.digests[name], 'Recipe tag differs from the approved manifest.');
  }
  for (const image of [c.imageA, c.imageB, c.probeImage]) {
    const manifest = await az('acr', 'repository', 'show', '-n', c.acr, '--image', image.slice(c.registry.length + 1));
    check(manifest.digest === image.split('@')[1], 'Pinned image not available.');
  }
  record('preflight verified');
}

module.exports = { az, capacity, check, CheckError, command, config, eq, get, list, modules, preflight, rad, record, requireActions, target, wait };
