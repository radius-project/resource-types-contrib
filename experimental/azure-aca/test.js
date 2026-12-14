const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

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
