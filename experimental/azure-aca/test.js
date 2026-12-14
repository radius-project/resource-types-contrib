const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const smoke = require('./smoke');

const bicep = process.env.BICEP_CLI || path.join(os.homedir(), '.rad', 'bin', process.platform === 'win32' ? 'bicep.exe' : 'bicep');
const subscription = '00000000-0000-0000-0000-000000000000';
const scope = `/subscriptions/${subscription}/resourceGroups/test/providers`;
const acaEnvironmentId = `${scope}/Microsoft.App/managedEnvironments/shared`;
const options = { acaEnvironmentId, acaLocation: 'eastus', recipeRepository: 'example.invalid/demo', recipeTag: 'v1' };

test('render the sample through the ACA pack without publishing or deploying', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'radius-aca-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const run = (...args) => execFileSync(bicep, args, { cwd: dir, encoding: 'utf8', stdio: 'pipe' });
  fs.writeFileSync(path.join(dir, 'bicepconfig.json'), JSON.stringify({
    experimentalFeaturesEnabled: { ociEnabled: true },
    extensions: { radius: 'br:ghcr.io/radius-project/bicep-types-radius:edge' },
  }));
  for (const file of ['app', 'azure-aca', 'modules/containers', 'modules/persistentvolumes', 'modules/secrets']) {
    const name = path.basename(file);
    const source = fs.readFileSync(path.join(__dirname, `${file}.bicep`), 'utf8');
    const copy = path.join(dir, `${name}.bicep`);
    fs.writeFileSync(copy, source);
    const template = JSON.parse(run('build', copy, '--no-restore', '--stdout'));
    if (name === 'app') assert.equal(template.parameters.token.type, 'securestring');
    if (name === 'containers' || name === 'secrets') {
      assert.equal(template.parameters.context.type, 'secureObject');
      // Snapshots leave secure inputs unevaluated. Use synthetic data only in this temporary copy.
      fs.writeFileSync(copy, source.replace(/^@secure\(\)\r?\n/m, ''));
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
  const token = randomUUID();
  const sample = snapshot('app', { environment: 'test', token }).predictedResources;
  const [app, secret, disk, web] = sample.map(r => ({ ...r.properties, type: r.type.split('@')[0] }));
  const prefix = '/planes/radius/local/resourceGroups/test/providers';
  for (const resource of [app, secret, disk, web]) resource.id = `${prefix}/${resource.type}/${resource.name}`;
  const recipe = (resource, entries = recipes) => {
    const { source, parameters } = entries[resource.type];
    const name = resource.type.split('/')[1].toLowerCase();
    assert.equal(source, `${options.recipeRepository}/${name}:${options.recipeTag}`);
    const context = { azure: { resourceNameHash: '0123456789abcdef' }, resource };
    return snapshot(name, { ...parameters, context });
  };

  assert.equal(secret.properties.data.token.value, "[parameters('token')]");
  secret.properties.data.token.value = token;
  const vault = recipe(secret);
  const [store, value, reader, role] = vault.predictedResources;
  assert.ok(value.properties.value === token);
  assert.ok(!JSON.stringify(vault.outputs).includes(token));
  for (const resource of vault.predictedResources) assert.ok(vault.outputs.result.includes(resource.id));
  assert.match(vault.outputs.result, /'secretKey', 'token', 'keyVaultUrl', format\(.*\.vaultUri, 'value'/);
  assert.ok(vault.outputs.result.includes(`'userAssignedIdentityId', '${reader.id}'`));
  assert.ok(role.id.startsWith(`${store.id}/providers/Microsoft.Authorization/roleAssignments/`));
  assert.ok(role.properties.roleDefinitionId.endsWith('/4633458b-17de-408a-b874-0445c86b69e6'));
  const volume = recipe(disk);
  const [account, share, binding] = volume.predictedResources;
  assert.equal(share.properties.shareQuota, disk.properties.sizeInGib);
  assert.equal(binding.properties.azureFile.accountName, account.name);
  assert.match(binding.properties.azureFile.accountKey, /listKeys/);
  assert.doesNotMatch(JSON.stringify(volume.outputs), /listKeys|accountKey/i);
  assert.deepEqual(volume.outputs.result.resources.sort(), [account.id, share.id, binding.id].sort());

  // Stand in for Radius resolving IDs and Azure returning the vault URI. No secret value crosses this boundary.
  const keyVaultUrl = `https://${store.name}.vault.azure.net/secrets/value`;
  const credentials = { secretKey: 'token', keyVaultUrl, userAssignedIdentityId: reader.id };
  web.connections = {
    credentials: { ...secret, properties: { status: { computedValues: credentials } } },
    files: { ...disk, properties: { ...disk.properties, status: { computedValues: volume.outputs.result.values } } },
  };
  const props = web.properties;
  assert.equal(props.connections.credentials.source, "[reference('credentials').id]");
  assert.equal(props.connections.files.source, "[reference('disk').id]");
  assert.equal(props.volumes.data.persistentVolume.resourceId, props.connections.files.source);
  props.connections.credentials.source = secret.id;
  props.connections.files.source = props.volumes.data.persistentVolume.resourceId = disk.id;
  const deployment = recipe(web);
  const [aca] = deployment.predictedResources;
  const { configuration, template } = aca.properties;
  assert.equal(aca.properties.environmentId, acaEnvironmentId);
  assert.equal(aca.location, options.acaLocation);
  assert.equal(configuration.ingress.external, false);
  assert.equal(configuration.ingress.allowInsecure, false);
  assert.equal(configuration.ingress.targetPort, 8080);
  assert.deepEqual(template.scale, { minReplicas: 1, maxReplicas: 1 });
  const [container] = template.containers;
  assert.deepEqual(container.resources, { cpu: 0.25, memory: '0.5Gi' });
  assert.deepEqual(container.env, [{ name: 'RELEASE', value: 'v1' }, { name: 'TOKEN', secretRef: 'credential' }]);
  assert.deepEqual(configuration.secrets, [{ name: 'credential', identity: reader.id, keyVaultUrl }]);
  assert.deepEqual(Object.keys(aca.identity.userAssignedIdentities), [reader.id]);
  assert.equal(container.volumeMounts[0].volumeName, template.volumes[0].name);
  assert.equal(`${acaEnvironmentId}/storages/${template.volumes[0].storageName}`, binding.id);
  // Runtime references remain ARM expressions in snapshots.
  assert.ok(deployment.outputs.result.includes(`createArray('${aca.id}')`));
  assert.match(deployment.outputs.result, /'hosts', createObject\('web', reference\(.*\.configuration\.ingress\.fqdn/);

  const bare = { ...web, properties: { containers: { api: { image: container.image, ports: { api: { containerPort: 3000 } } } } } };
  delete bare.connections;
  const updated = recipe(bare, pack({ ...options, externalIngress: true })).predictedResources[0];
  assert.equal(updated.id, aca.id);
  assert.equal(updated.properties.configuration.ingress.external, true);
  assert.equal(updated.properties.configuration.ingress.targetPort, 3000);
  assert.deepEqual(updated.properties.configuration.secrets, []);
  assert.deepEqual(updated.properties.template.volumes, []);

  const defaults = structuredClone(web);
  for (const link of Object.values(defaults.properties.connections)) delete link.disableDefaultEnvVars;
  delete defaults.properties.containers.web.env.TOKEN;
  const env = recipe(defaults).predictedResources[0].properties.template.containers[0].env;
  assert.deepEqual(env.find(e => e.secretRef), { name: 'CONNECTION_CREDENTIALS_TOKEN', secretRef: 'credential' });
  assert.equal(env.find(e => e.name === 'CONNECTION_FILES_SIZEINGIB').value, '1');
  assert.throws(() => recipe({ ...secret, properties: { ...secret.properties, kind: 'basicAuthentication' } }), /one generic secret/);
  assert.throws(() => recipe({ ...disk, properties: { sizeInGib: 1, allowedAccessModes: 'ReadOnlyMany' } }), /only ReadWriteMany/);
  for (const [change, message] of [
    [p => p.replicas = 2, /one always-running container/],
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

function lifecycle(scenario) {
  const env = {
    WORKSPACE: 'test', SUBSCRIPTION: subscription, AZURE_RG: 'test', ACA_ENV: 'shared',
    REPO: options.recipeRepository, TAG: options.recipeTag, GROUP: 'existing', EXTERNAL: 'true',
  };
  const name = 'ca-1111111111111111';
  const host = `${name}.${scenario === 'external' ? '' : 'internal.'}example.invalid`;
  const id = `${scope}/Microsoft.App/containerApps/${name}`;
  const binding = 'files-2222222222222222';
  const identity = `${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/id-3333333333333333`;
  const resources = [id, identity, `${scope}/Microsoft.Storage/storageAccounts/stp2222222222222222`,
    `${scope}/Microsoft.KeyVault/vaults/kv-3333333333333333`];
  const calls = [];
  const logs = [];
  const tokens = [];
  let group, external, release, deleted = false, probes = 0;
  const json = value => ({ status: 0, stdout: JSON.stringify(value) });
  function spawn(command, args, { input, timeout }) {
    assert.ok(timeout > 0);
    if (command === 'bash') {
      assert.equal(args[2], 'rad');
      command = 'rad';
      args = args.slice(3);
    }
    const op = [command, ...args.slice(0, 2)].join(' ');
    calls.push([command, ...args].join(' '));
    if (command === 'rad') {
      assert.equal(args[args.indexOf('--workspace') + 1], env.WORKSPACE);
      if (args[0] !== 'group') assert.equal(args[args.indexOf('-g') + 1], group);
    }
    if (op === 'rad group list') {
      if (scenario === 'lookup failed') return { status: 1 };
      if (scenario === 'invalid list') return json([{}]);
      const present = scenario === 'collision' || (deleted && scenario === 'group left');
      return json([{ name: 'existing' }, ...(present ? [{ name: group.toUpperCase() }] : [])]);
    }
    if (op === 'rad group create') {
      assert.match(args[2], /^aca-smoke-[0-9a-f-]{36}$/);
      assert.equal(args[2], group);
      if (scenario === 'create failed') return { status: 1 };
    }
    if (op === 'rad deploy azure-aca.bicep') {
      assert.ok(args.includes('externalIngress=@/dev/stdin'));
      external = JSON.parse(input);
      assert.equal(external, scenario === 'external');
      assert.ok(args.includes(`recipeRepository=${env.REPO}`) && args.includes(`recipeTag=${env.TAG}`));
    }
    if (op === 'rad deploy app.bicep') {
      assert.ok(args.includes('token=@/dev/stdin'));
      tokens.push(JSON.parse(input));
      release = args.find(a => a.startsWith('release=')).slice(8);
      if (scenario === 'deploy failed') {
        return { status: 1, stderr: `Code: DeploymentFailed Correlation ID: ${subscription} token=${input}` };
      }
    }
    if (op === 'rad resource show') return json({ properties: { hosts: { web: host } } });
    if (op === 'az containerapp show') {
      const storage = scenario === 'changed binding' && release === 'v2' ? 'files-4444444444444444' : binding;
      return json({ id, env: acaEnvironmentId, host, external, binding: storage, identities: [identity] });
    }
    if (op === 'az containerapp env' && args[2] === 'show') {
      return json({ id: deleted && scenario === 'changed environment' ? 'other' : acaEnvironmentId, location: 'eastus' });
    }
    if (op === 'az resource list') return json([acaEnvironmentId, ...(release && !deleted ? resources : [])]);
    if (op === 'az containerapp env' && args[2] === 'storage') {
      const present = scenario === 'existing binding' || (release && (!deleted || scenario === 'binding left'));
      return json(['unrelated', ...(present ? [binding] : [])]);
    }
    if (command === 'curl') {
      assert.equal(args.at(-1), `https://${host}/`);
      if (++probes === 1) return { status: 7 };
      const first = scenario === 'lost marker' ? release : 'v1';
      return { status: 0, stdout: `secret=present current=${release} first=${first}\n200` };
    }
    if (op === 'az resource wait') {
      assert.equal(args[args.indexOf('--ids') + 1], id);
      assert.ok(args.includes('--deleted') && args.includes('--timeout'));
      if (scenario === 'wait failed') return { status: 1 };
    }
    if (op === 'rad app delete') deleted = true;
    if (op === 'rad group delete') assert.equal(args[2], group);
    return { status: 0 };
  }
  const log = message => {
    logs.push(message);
    if (message.startsWith('Radius group:')) group = message.split(/[ ;]/)[2];
  };
  const run = (args = ['--live']) => smoke(args, env, { spawn, pause: async () => {}, log });
  return { run, calls, logs, tokens };
}

test('smoke deploys both releases privately, retries HTTPS and deletes the workload before dependencies', async () => {
  const { run, calls, logs, tokens } = lifecycle();
  await run();
  assert.deepEqual(logs.filter(s => s.startsWith('HTTPS')), [
    'HTTPS 200: secret=present current=v1 first=v1', 'HTTPS 200: secret=present current=v2 first=v1',
  ]);
  assert.equal(new Set(tokens).size, 2);
  for (const token of tokens) assert.ok(token && ![...calls, ...logs].some(line => line.includes(token)));
  assert.equal(calls.filter(c => c.startsWith('curl ')).length, 3);
  const cleanup = calls.filter(c => c.includes(' delete ') || c.startsWith('az resource wait'));
  assert.deepEqual(cleanup.map(c => c.split(' ').slice(0, 3).join(' ')),
    ['rad resource delete', 'az resource wait', 'rad app delete', 'rad env delete', 'rad recipe-pack delete', 'rad group delete']);
  assert.ok(!calls.some(c => /--force|publish|^az .* delete /.test(c)));
  await lifecycle('external').run(['--live', '--external']);
});

test('smoke requires opt-in and never arms cleanup on failed lookup, collision or failed group creation', async () => {
  const offline = lifecycle();
  await assert.rejects(offline.run([]), /--live/);
  assert.deepEqual(offline.calls, []);
  for (const scenario of ['lookup failed', 'invalid list', 'collision', 'create failed']) {
    const { run, calls } = lifecycle(scenario);
    await assert.rejects(run(), /group/);
    assert.deepEqual(calls.filter(c => c.startsWith('rad ')).map(c => c.split(' ')[2]),
      scenario === 'create failed' ? ['list', 'create'] : ['list']);
  }
});

test('smoke rejects a reset persistence marker but still cleans up', async () => {
  const { run, logs, calls } = lifecycle('lost marker');
  await assert.rejects(run(), /cleanup completed/);
  assert.match(logs.join('\n'), /Timed out.*current=v2 first=v1.*unexpected response body/);
  assert.ok(calls.some(c => c.startsWith('rad group delete')));
});

test('smoke preserves uncertain deployments and reports only safe diagnostics', async () => {
  const { run, logs, tokens, calls } = lifecycle('deploy failed');
  await assert.rejects(run(), /manual cleanup/);
  assert.match(logs.join('\n'), new RegExp(`DeploymentFailed correlationId=${subscription}`));
  assert.ok(!logs.join('\n').includes(tokens[0]));
  assert.ok(!calls.some(c => c.includes(' delete ')));
  for (const scenario of ['existing binding', 'changed binding']) {
    const unsafe = lifecycle(scenario);
    await assert.rejects(unsafe.run(), /manual cleanup/);
    assert.ok(!unsafe.calls.some(c => c.includes(' delete ')));
  }
});

test('smoke stops on unsafe cleanup and checks the shared environment', async () => {
  const wait = lifecycle('wait failed');
  await assert.rejects(wait.run(), /az resource wait/);
  assert.ok(!wait.calls.some(c => /^rad (app|env|recipe-pack|group) delete/.test(c)));
  const binding = lifecycle('binding left');
  await assert.rejects(binding.run(), /storage binding/);
  assert.ok(!binding.calls.some(c => c.startsWith('rad group delete')));
  await assert.rejects(lifecycle('group left').run(), /Radius group deletion/);
  await assert.rejects(lifecycle('changed environment').run(), /existing ACA environment/);
});
