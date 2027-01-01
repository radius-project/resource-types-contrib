const { createHash, randomBytes } = require('node:crypto');
const { az, check, command, eq, get, list, rad, record, target, wait } = require('./platform');

const containers = 'Radius.Compute/containers';
const routes = 'Radius.Compute/routes';
const volumes = 'Radius.Compute/persistentVolumes';
const secrets = 'Radius.Security/secrets';
const stores = 'Radius.Dapr/stateStores';
const appType = 'Radius.Core/applications';
const envType = 'Radius.Core/environments';
const packType = 'Radius.Core/recipePacks';
const allowed = {
  voting: [[containers, 'voting-frontend'], [secrets, 'voting-db']],
  dapr: [[containers, 'dapr-frontend'], [containers, 'dapr-backend'], [stores, 'orders']],
  'aca-check': [[routes, 'check-one'], [routes, 'check-two'], [containers, 'primary'], [containers, 'peer'],
    [volumes, 'check-left'], [volumes, 'check-right'], [secrets, 'check-keys']],
  'aca-tcp': [[routes, 'check-one'], [routes, 'check-two'], [routes, 'cache'], [routes, 'queue'],
    [containers, 'primary'], [containers, 'peer'], [containers, 'tcp-server']],
};

function sameSet(actual, expected) {
  return actual.length === expected.length && new Set(expected.map(s => s.toLowerCase())).size === expected.length &&
    expected.every(id => actual.some(a => eq(a, id)));
}

// Radius 0.63 recipecontext/context.go includes both owners in the Azure name seed.
function suffix(run, type, name) {
  const seed = [run.c.rg, run.appId, run.envId, `${run.prefix}/${type}/${name}`].join('\0').toLowerCase();
  return createHash('sha256').update(seed).digest('hex').slice(0, 16);
}

function managed(run, resource) {
  const { type, name, id, properties: p } = resource;
  const { base, environmentId } = run.c;
  check(run.planned.has(name) && allowed[run.app].some(([t, n]) => type === t && name === n) &&
    eq(id, `${run.prefix}/${type}/${name}`) && eq(p.application, run.appId) && eq(p.environment, run.envId) &&
    p.provisioningState === 'Succeeded',
  'Unexpected Radius owner, output or provisioning state.');
  if (run.app === 'aca-tcp' && type === routes && ['cache', 'queue'].includes(name)) {
    const targetId = `${run.prefix}/${containers}/tcp-server`;
    const dest = p.rules?.[0]?.destinationContainer;
    const port = dest?.containerPort;
    const host = `ca-${suffix(run, containers, 'tcp-server')}.internal.${run.c.domain}`;
    check(run.c.tcp && p.kind === 'TCP' && eq(p.status?.delegationTarget, targetId) &&
      (p.status.outputResources === undefined || (Array.isArray(p.status.outputResources) && !p.status.outputResources.length)) &&
      p.rules?.length === 1 && Array.isArray(p.rules[0].matches) && p.rules[0].matches.length === 0 &&
      eq(dest?.resourceId, targetId) && dest.containerName === name && (name === 'cache' ? [6379, 6380].includes(port) : port === 9000) &&
      p.listener?.protocol === 'TCP' && p.listener.hostname === host && p.listener.port === (name === 'cache' ? port + 10000 : port),
    'Unexpected TCP delegate, owner, listener or native inventory.');
    return { type, name, ids: [], properties: p };
  }
  check(p.status?.outputResources?.length && p.status.outputResources.every(o => o.radiusManaged === true && typeof o.id === 'string'),
    'Unexpected Radius owner, output or provisioning state.');
  const ids = [...new Set(p.status.outputResources.map(o => o.id.toLowerCase()))];
  const hash = suffix(run, type, name);
  let expected;
  if (type === containers) expected = [`${base}/Microsoft.App/containerApps/ca-${hash}`];
  if (type === routes) {
    check(run.c.routes && (p.kind ?? 'HTTP') === 'HTTP', 'Unapproved route.');
    expected = [`${environmentId}/httpRouteConfigs/route${hash}`];
  }
  if (type === volumes) expected = Object.values(require('./files').ids(hash));
  if (type === stores) {
    check(/^st-[a-z0-9]{13}$/.test(p.componentName), 'Unexpected component.');
    expected = [`${environmentId}/daprComponents/${p.componentName}`];
  }
  if (type === secrets) {
    const vault = `${base}/Microsoft.KeyVault/vaults/kv-${hash}`;
    const keys = ids.filter(v => v.startsWith(`${vault}/secrets/`.toLowerCase()));
    const grants = ids.filter(v => v.startsWith(`${vault}/providers/microsoft.authorization/roleassignments/`.toLowerCase()));
    check(grants.length === 1 && /\/roleassignments\/[0-9a-f-]{36}$/.test(grants[0]) &&
      (run.app === 'voting' ? keys.length === 1 && eq(keys[0], `${vault}/secrets/value`) :
        keys.length === 2 && keys.every(k => /\/secrets\/key-[a-z0-9]{13}$/.test(k))), 'Unexpected vault children.');
    expected = [vault, `${base}/Microsoft.ManagedIdentity/userAssignedIdentities/id-${hash}`, ...keys, ...grants];
  }
  check(sameSet(ids, expected) && (!run.owned.has(name) || sameSet(ids, run.owned.get(name).ids)),
    'Managed IDs changed or point outside this run.');
  return { type, name, ids, hash, id: expected[0], properties: p };
}

async function inventory(c) {
  const resources = await az('resource', 'list', '-g', c.group);
  const ids = resources.map(r => r.id);
  const apps = await list(`${c.subscription}/providers/Microsoft.App/containerApps`);
  const inEnvironment = apps.filter(a => eq(a.properties.environmentId ?? a.properties.managedEnvironmentId, c.environmentId));
  check(inEnvironment.every(a => ids.some(id => eq(id, a.id)) && a.properties.configuration.ingress?.external !== true),
    'Unexpected app in the managed environment.');
  for (const child of ['httpRouteConfigs', 'daprComponents', 'storages']) {
    const entries = await list(`${c.environmentId}/${child}`, child === 'httpRouteConfigs' ? '2025-07-01' : '2025-01-01');
    ids.push(...entries.map(r => r.id));
  }
  check(ids.every(id => typeof id === 'string' && id.toLowerCase().startsWith(`${c.base}/`.toLowerCase())), 'Wrong Azure inventory.');
  return [...new Set(ids.map(id => id.toLowerCase()))];
}

async function baseline(c) {
  const ids = await inventory(c);
  const platform = [c.environmentId, c.jobId, c.stateId, c.pullId, c.redisId, c.provisionerId,
    `${c.base}/Microsoft.ContainerRegistry/registries/${c.acr}`, ...(c.platformIds ?? [])];
  check(sameSet(ids, platform) && !ids.some(id => /\/(containerapps|httprouteconfigs|storages|daprcomponents|storageaccounts|vaults)\//i.test(id)),
    'Dedicated platform inventory differs from the approved baseline.');
  return ids;
}

async function groups() {
  const all = await rad('group', 'list');
  check(Array.isArray(all) && all.every(g => typeof g.name === 'string' && g.name), 'Incomplete Radius group list.');
  return all.map(g => g.name.toLowerCase());
}

class Run {
  constructor(c, app) {
    this.c = c;
    this.app = app;
    this.group = `aca-${app}-${randomBytes(8).toString('hex')}`;
    this.prefix = `/planes/radius/local/resourceGroups/${this.group}/providers`;
    this.envId = `${this.prefix}/${envType}/demo`;
    this.appId = `${this.prefix}/${appType}/${app}`;
    this.owned = new Map();
    this.planned = new Set();
    this.core = new Set();
    this.scope = ['-g', this.group, '-w', c.workspace];
  }

  async write(args, input) {
    check(this.created && !this.uncertain, 'Unconfirmed ownership or previous write.');
    // resource create accepts a full ID, not --group. Never let it default to the workspace group.
    const byId = args[0] === 'resource' && args[1] === 'create';
    if (byId) check(this.app === 'aca-tcp' && [...this.owned.values()].some(r =>
      r.type === args[2] && args[3] === `${this.prefix}/${r.type}/${r.name}`), 'Unconfirmed direct update target.');
    this.uncertain = true;
    const scope = byId ? ['-w', this.c.workspace] : this.scope;
    await command('rad', [...args, ...scope], { input, cwd: this.c.dir, json: false, timeout: 300000 });
    this.uncertain = false;
  }

  async create() {
    this.baseline = await baseline(this.c);
    check(!(await groups()).includes(this.group), 'Radius group already exists.');
    record('creating group', { group: this.group });
    await command('rad', ['group', 'create', this.group, '-w', this.c.workspace], { json: false });
    this.created = true;
    check((await groups()).includes(this.group), 'Group creation unconfirmed.');
    await this.verifyGroup([]);
  }

  async verifyEnvironment() {
    const env = await rad('env', 'show', 'demo', '-g', this.group);
    const azure = env.properties.providers.azure;
    check(eq(env.id, this.envId) && eq(azure.subscriptionId, process.env.SUBSCRIPTION) &&
      eq(azure.resourceGroupName, this.c.group) && eq(env.properties.bicepSettings, this.c.bicepSettingsId) &&
      sameSet(env.properties.recipePacks, [`${this.prefix}/${packType}/azure-aca`]), 'Wrong Radius environment or settings.');
  }

  async capture() {
    // 0.63 excludes applications from the environment-filtered resource list.
    const apps = await rad('resource', 'list', appType, '-g', this.group);
    check(this.core.has(this.appId) ? apps.length === 1 && eq(apps[0].id, this.appId) &&
      eq(apps[0].properties.environment, this.envId) : apps.length === 0, 'Unexpected or missing application owner.');
    const resources = await rad('resource', 'list', '-g', this.group, '-e', 'demo');
    const next = resources.map(r => managed(this, r));
    check(sameSet(next.map(r => r.name), [...this.planned]), 'Unexpected or missing Radius workloads.');
    if (this.app === 'aca-tcp' && this.planned.has('tcp-server')) {
      const owner = next.find(r => r.name === 'tcp-server');
      const members = next.filter(r => !r.ids.length).map(r => `${this.prefix}/${routes}/${r.name}`);
      check(sameSet((owner.properties.status.delegatedResources ?? []).map(r => r.id), members), 'Unexpected TCP group membership.');
    }
    this.owned = new Map(next.map(r => [r.name, r]));
    for (const r of next.filter(r => r.type === secrets)) {
      const reader = await get(`${this.c.base}/Microsoft.ManagedIdentity/userAssignedIdentities/id-${r.hash}`, '2023-01-31');
      const grant = await get(r.ids.find(id => id.includes('/roleassignments/')), '2022-04-01');
      check(eq(grant.properties.scope, r.id) && eq(grant.properties.principalId, reader.properties.principalId) &&
        grant.properties.roleDefinitionId.endsWith('/4633458b-17de-408a-b874-0445c86b69e6'), 'Unexpected Key Vault grant.');
    }
  }

  async inventory() {
    const expected = [...this.baseline];
    for (const r of this.owned.values()) {
      if (r.ids.length) expected.push(r.id);
      if (r.type === secrets) expected.push(`${this.c.base}/Microsoft.ManagedIdentity/userAssignedIdentities/id-${r.hash}`);
      if (r.type === volumes) expected.push(`${this.c.environmentId}/storages/files-${r.hash}`);
    }
    return sameSet(await inventory(this.c), expected);
  }

  async remove(name) {
    const owned = this.owned.get(name);
    check(owned && !this.deleting, 'Resource is not confirmed for deletion.');
    const resource = await rad('resource', 'show', owned.type, name, '-g', this.group);
    managed(this, resource);
    record('before resource removal', { group: this.group, name });
    this.deleting = true;
    await this.write(['resource', 'delete', owned.type, name, '--yes']);
    this.planned.delete(name);
    this.owned.delete(name);
    await wait('managed resource deletion', () => this.inventory());
    if (owned.type === volumes) await require('./files').files(['after', owned.hash]);
    if (owned.type === secrets) {
      const grants = await list(`${this.c.rg}/providers/Microsoft.Authorization/roleAssignments`, '2022-04-01');
      check(!grants.some(g => eq(g.properties.scope, owned.id) || owned.ids.includes(g.id.toLowerCase())), 'Vault grant still present.');
    }
    this.deleting = false;
    record('removed', { name });
  }

  async cleanup() {
    if (!this.created) return;
    check(!this.uncertain && !this.deleting, 'Uncertain write. Retain group for reconciliation.');
    check((await groups()).includes(this.group) && await target(this.c) === this.c.domain, 'Cleanup target changed.');
    await require('./private-probe').caller(this.c);
    if (this.core.has(this.envId)) {
      await this.verifyEnvironment();
      await this.capture();
    }
    check(await this.inventory(), 'Azure inventory changed. Refusing cleanup.');
    const remaining = [...this.core, ...[...this.owned.values()].map(r => `${this.prefix}/${r.type}/${r.name}`)];
    await this.verifyGroup(remaining);
    for (const [, name] of allowed[this.app]) {
      if (this.owned.has(name)) await this.remove(name);
    }
    for (const [type, name] of [[appType, this.app], [envType, 'demo'], [packType, 'azure-aca']]) {
      const id = `${this.prefix}/${type}/${name}`;
      if (!this.core.has(id)) continue;
      const resource = await rad('resource', 'show', type, name, '-g', this.group);
      check(eq(resource.id, id) && (type !== appType || eq(resource.properties.environment, this.envId)),
        'Core resource scope changed.');
      await this.write(['resource', 'delete', type, name, '--yes']);
      this.core.delete(id);
    }
    // rad group delete cascades. Enumerate the same types as the CLI, not just the demo environment.
    await this.verifyGroup([]);
    await command('rad', ['group', 'delete', this.group, '-w', this.c.workspace, '--yes'], { json: false, timeout: 180000 });
    check(!(await groups()).includes(this.group) && sameSet(await baseline(this.c), this.baseline), 'Cleanup incomplete.');
    record('cleanup verified', { group: this.group });
  }

  async verifyGroup(expected) {
    const registered = await rad('resource-type', 'list');
    const found = [];
    const until = Date.now() + 300000;
    check([envType, appType, packType, containers, routes, volumes, secrets, stores].every(type => registered.some(t => t.Name === type)),
      'Incomplete Radius type list.');
    for (const { Name } of registered) {
      check(Date.now() < until, 'Radius inventory deadline exceeded.');
      if (eq(Name, 'Microsoft.Resources/deployments')) continue;
      const entries = await rad('resource', 'list', Name, '-g', this.group);
      found.push(...entries.map(r => r.id));
    }
    check(sameSet(found, expected), 'Unexpected resources in the Radius group.');
  }
}

module.exports = { Run, managed, suffix, sameSet, containers, routes, volumes, secrets, stores, packType };
