const { spawnSync } = require('node:child_process');
const crypto = require('node:crypto');
const { setTimeout: sleep } = require('node:timers/promises');

async function smoke(args, env, { spawn = spawnSync, pause = sleep, log = console.log } = {}) {
  if (args[0] !== '--live' || args.length > 2 || (args.length === 2 && args[1] !== '--external')) {
    throw new Error('Usage: node smoke.js --live [--external]');
  }
  for (const name of ['WORKSPACE', 'SUBSCRIPTION', 'AZURE_RG', 'ACA_ENV', 'REPO', 'TAG']) {
    if (!env[name]?.trim() || /^[-@]/.test(env[name])) throw new Error(`Missing or invalid ${name}`);
  }
  const { WORKSPACE, SUBSCRIPTION, AZURE_RG, ACA_ENV, REPO, TAG } = env;
  const external = args[1] === '--external';
  const group = `aca-smoke-${crypto.randomUUID()}`;
  const scope = `/subscriptions/${SUBSCRIPTION}/resourceGroups/${AZURE_RG}/providers`.toLowerCase();
  const environmentId = `${scope}/microsoft.app/managedenvironments/${ACA_ENV.toLowerCase()}`;

  function run(command, argv, input) {
    const label = `${command} ${argv.slice(0, 2).join(' ')}`;
    const query = argv.includes('-o');
    const options = { cwd: __dirname, encoding: 'utf8', timeout: query ? 30000 : 900000, killSignal: 'SIGKILL' };
    // Bash supplies a real /dev/stdin pipe, not Node's socket. Never put the token in argv.
    const result = input === undefined ? spawn(command, argv, options) :
      spawn('bash', ['-c', 'IFS= read -r value && exec rad "$@" <<< "$value"', 'rad', ...argv],
        { ...options, input: `${JSON.stringify(input)}\n` });
    if (result.status !== 0 || result.error) {
      // Deployment output can contain sensitive request data. Keep only diagnostic identifiers.
      const output = `${result.stdout}\n${result.stderr}`;
      const code = output.match(/\bcode["']?\s*[:=]\s*["']?([a-z][a-z0-9_.-]{1,49})\b/i)?.[1];
      const id = output.match(/\bcorrelation[ -]?id["']?\s*[:=]\s*["']?([a-f0-9-]{36})\b/i)?.[1];
      throw new Error(`${label} failed (${result.error?.code ?? result.signal ?? result.status})` +
        (code ? ` code=${code}` : '') + (id ? ` correlationId=${id}` : ''));
    }
    if (query) {
      try {
        return JSON.parse(result.stdout);
      } catch {
        throw new Error(`${label} returned invalid JSON`);
      }
    }
  }

  const rad = (argv, input) => run('rad', [...argv, '--workspace', WORKSPACE], input);
  const scoped = (argv, input) => rad([...argv, '-g', group], input);
  const az = (argv, query) => run('az', [...argv, '--subscription', SUBSCRIPTION, '--resource-group', AZURE_RG,
    '--query', query, '-o', 'json']);
  function groupExists() {
    const groups = rad(['group', 'list', '-o', 'json']);
    if (!Array.isArray(groups) || groups.some(g => typeof g?.name !== 'string' || !g.name.trim())) {
      throw new Error('Invalid Radius group inventory');
    }
    return groups.some(g => g.name.toLowerCase() === group);
  }
  function environment() {
    const info = az(['containerapp', 'env', 'show', '--name', ACA_ENV], '{id:id,location:location,domain:properties.defaultDomain}');
    if (info?.id?.toLowerCase() !== environmentId || !info.location || !/^[a-z0-9.-]+$/.test(info.domain ?? '')) {
      throw new Error('Could not confirm the existing ACA environment');
    }
    return info;
  }
  function inventory() {
    const ids = az(['resource', 'list'], 'map(&id, @)');
    const bindings = az(['containerapp', 'env', 'storage', 'list', '--name', ACA_ENV], 'map(&name, @)');
    if (!Array.isArray(ids) || !ids.every(id => typeof id === 'string' && id.toLowerCase().startsWith(`${scope}/`)) ||
        !ids.some(id => id.toLowerCase() === environmentId) ||
        !Array.isArray(bindings) || !bindings.every(s => typeof s === 'string' && s.split('/').pop())) {
      throw new Error('Invalid Azure resource or storage binding inventory');
    }
    return new Set([...ids, ...bindings.map(name => name.split('/').pop())].map(s => s.toLowerCase()));
  }

  function identifyApp(resource, container) {
    const web = scoped(['resource', 'show', 'Radius.Compute/containers', resource, '-o', 'json']);
    const host = web?.properties?.hosts?.[container];
    const name = host?.split('.')[0];
    if (!/^ca-[a-f0-9]{16}$/.test(name) || host !== `${name}.internal.${info.domain}`) {
      throw new Error(`Missing or invalid internal host for ${resource}`);
    }
    const app = az(['containerapp', 'show', '--name', name],
      '{id:id,env:properties.environmentId || properties.managedEnvironmentId,host:properties.configuration.ingress.fqdn,' +
      'external:properties.configuration.ingress.external,binding:properties.template.volumes[0].storageName,' +
      'identities:keys(identity.userAssignedIdentities || `{}`)}');
    const id = `${scope}/microsoft.app/containerapps/${name}`;
    if (app?.id?.toLowerCase() !== id || app.env?.toLowerCase() !== environmentId || app.host !== host || app.external !== false) {
      throw new Error(`Unexpected ACA app, environment or ingress for ${resource}`);
    }
    return { ...app, resource, name };
  }

  function identify() {
    const frontend = identifyApp('demo-frontend', 'frontend');
    const backend = identifyApp('demo-web', 'web');
    const identity = backend.identities?.[0]?.toLowerCase();
    const identityPrefix = `${scope}/microsoft.managedidentity/userassignedidentities/id-`;
    if (frontend.name === backend.name || frontend.binding || frontend.identities?.length ||
        !/^files-[a-f0-9]{16}$/.test(backend.binding) || backend.identities?.length !== 1 || !identity?.startsWith(identityPrefix) ||
        !/^[a-f0-9]{16}$/.test(identity.slice(identityPrefix.length))) {
      throw new Error('Unexpected workload, storage binding or identity');
    }
    // The volume and secret recipes each reuse their own suffix for both resources.
    const account = `${scope}/microsoft.storage/storageaccounts/stp${backend.binding.slice(6)}`;
    const vault = `${scope}/microsoft.keyvault/vaults/kv-${identity.slice(-16)}`;
    const resources = [frontend.id.toLowerCase(), backend.id.toLowerCase(), backend.binding, account, identity, vault];
    return { frontend, backend, resources };
  }

  function routes() {
    const list = az(['containerapp', 'env', 'http-route-config', 'list', '--name', ACA_ENV],
      'map(&{id:id,host:properties.fqdn,rules:properties.rules}, @)');
    if (!Array.isArray(list) || list.some(item => !item?.id?.toLowerCase().startsWith(`${environmentId}/httprouteconfigs/`))) {
      throw new Error('Invalid ACA route inventory');
    }
    return list;
  }

  function identifyRoute(path) {
    const route = scoped(['resource', 'show', 'Radius.Compute/routes', 'demo-route', '-o', 'json']);
    const listener = route?.properties?.listener;
    const host = listener?.hostname;
    const name = host?.split('.')[0];
    const id = `${environmentId}/httprouteconfigs/${name}`;
    if (!/^route[a-f0-9]{16}$/.test(name) || host !== `${name}.${info.domain}` ||
        listener.protocol !== 'HTTPS' || listener.port !== 443 || beforeRoutes.has(id)) {
      throw new Error('Invalid or pre-existing ACA route listener');
    }
    const config = routes().find(r => r.id.toLowerCase() === id);
    const rule = config?.rules?.[0];
    if (config?.host !== host || config.rules?.length !== 1 || rule?.targets?.length !== 1 ||
        rule.targets[0].containerApp !== target.frontend.name || rule.routes?.length !== 1 ||
        rule.routes[0].match?.pathSeparatedPrefix !== path) {
      throw new Error('Expected a single ACA route to the frontend at the requested path');
    }
    return { id, host };
  }

  async function waitFor(description, ready) {
    let last;
    for (let attempt = 0; attempt < 30; attempt++) {
      if (attempt) await pause(5000);
      last = ready();
      if (last === true) return;
    }
    throw new Error(`Timed out waiting for ${description}${last ? ` (${last})` : ''}`);
  }

  const info = environment();
  const before = inventory();
  const beforeRoutes = new Set(external ? routes().map(r => r.id.toLowerCase()) : []);
  log(`Radius group: ${group}; ingress: ${external ? 'frontend route' : 'internal'}`);
  // Group creation is an upsert and group deletion cascades.
  if (groupExists()) throw new Error('Radius group already exists; refusing to reuse it');
  rad(['group', 'create', group]);
  let envCreated = false;
  let packCreated = false;
  let deploying = false;
  let target;
  let route;
  let failed = false;
  try {
    scoped(['env', 'create', 'demo', '--azure-subscription-id', SUBSCRIPTION, '--azure-resource-group', AZURE_RG]);
    envCreated = true;
    scoped(['deploy', 'azure-aca.bicep', '-e', 'demo', '-p', `recipeRepository=${REPO}`, '-p', `recipeTag=${TAG}`,
      '-p', `acaEnvironmentId=${info.id}`, '-p', `acaLocation=${info.location}`, '-p', 'allowHttpRoutes=@/dev/stdin'], external);
    packCreated = true;
    scoped(['env', 'update', 'demo', '--recipe-packs', 'azure-aca']);
    for (const release of ['v1', 'v2']) {
      log(`Deploying ${release}`);
      deploying = true;
      scoped(['deploy', 'app.bicep', '-e', 'demo', '-p', 'token=@/dev/stdin', '-p', `release=${release}`],
        crypto.randomBytes(32).toString('hex'));
      const current = identify();
      if (current.resources.some(resource => before.has(resource))) throw new Error('Found a pre-existing Azure resource');
      if (target && target.resources.some((r, i) => r !== current.resources[i])) {
        throw new Error('Update changed the ACA target');
      }
      target = current;
      const path = external && release === 'v2' ? '/updated' : '/demo';
      if (external) {
        scoped(['deploy', 'route.bicep', '-e', 'demo', '-p', `path=${path}`]);
        const listener = identifyRoute(path);
        if (route && route.id !== listener.id) throw new Error('Update replaced the route');
        route = listener;
      }
      deploying = false;
      const endpoint = `https://${route?.host ?? target.frontend.host}${path}`;
      log(`Frontend: ${endpoint}; storage binding: ${target.backend.binding}`);
      if (release === 'v1') {
        await waitFor('both apps, binding, storage account, identity and vault in Azure', () => {
          const observed = inventory();
          return target.resources.every(resource => observed.has(resource));
        });
      }
      const expected = `frontend=v1 secret=present current=${release} first=v1`;
      await waitFor(`HTTPS 200 with ${expected}`, () => {
        const response = spawn('curl', ['-q', '--silent', '--max-time', '10', '--write-out', '%{http_code}',
          endpoint], { encoding: 'utf8', timeout: 15000 });
        if (response.error) throw new Error(`HTTPS probe failed (${response.error.code})`);
        if (response.status !== 0) return `curl exit ${response.status ?? response.signal}`;
        if (response.stdout === `${expected}\n200`) return true;
        const status = response.stdout.match(/\d{3}$/)?.[0];
        return status === '200' ? 'unexpected response body' : `HTTP ${status ?? 'unknown'}`;
      });
      log(`HTTPS 200: ${expected}`);
    }
  } catch (error) {
    log(`${group}: ${error.message}`);
    if (deploying) throw new Error('Deployment or ownership uncertain; inspect the group before manual cleanup');
    failed = true;
  }

  log(`Cleaning up ${group}`);
  if (route) {
    scoped(['resource', 'delete', 'Radius.Compute/routes', 'demo-route', '--yes']);
    await waitFor('ACA route deletion', () => !routes().some(r => r.id.toLowerCase() === route.id));
  }
  if (target) {
    for (const app of [target.frontend, target.backend]) {
      scoped(['resource', 'delete', 'Radius.Compute/containers', app.resource, '--yes']);
      run('az', ['resource', 'wait', '--deleted', '--ids', app.id, '--api-version', '2025-01-01', '--timeout', '600']);
    }
    scoped(['app', 'delete', 'files-demo', '--yes']);
    await waitFor('Azure resources and storage binding to disappear', () => {
      const remaining = inventory();
      return target.resources.every(resource => !remaining.has(resource));
    });
  }
  if (envCreated) scoped(['env', 'delete', 'demo', '--yes']);
  if (packCreated) scoped(['recipe-pack', 'delete', 'azure-aca', '--yes']);
  rad(['group', 'delete', group, '--yes']);
  await waitFor('Radius group deletion', () => !groupExists());
  const retained = environment();
  if (retained.location !== info.location || retained.domain !== info.domain) throw new Error('ACA environment changed');
  if (failed) throw new Error('Smoke test failed; cleanup completed');
  log('Lifecycle passed; the existing ACA environment is intact');
}

module.exports = smoke;
if (require.main === module) {
  smoke(process.argv.slice(2), process.env).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
}
