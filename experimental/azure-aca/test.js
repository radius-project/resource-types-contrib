const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');
const smoke = require('./smoke');

const bicep = process.env.BICEP_CLI || path.join(os.homedir(), '.rad', 'bin', process.platform === 'win32' ? 'bicep.exe' : 'bicep');
const subscription = '00000000-0000-0000-0000-000000000000';
const scope = `/subscriptions/${subscription}/resourceGroups/test/providers`;
const acaEnvironmentId = `${scope}/Microsoft.App/managedEnvironments/shared`;
const options = { acaEnvironmentId, acaLocation: 'eastus', recipeRepository: 'example.invalid/demo', recipeTag: 'v1' };
const clientId = '11111111-1111-4111-8111-111111111111';

test('render the sample through the ACA pack without publishing or deploying', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'radius-aca-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const run = (...args) => execFileSync(bicep, args, { cwd: dir, encoding: 'utf8', stdio: 'pipe' });
  // The base extension doesn't include Radius.Dapr. Generate local archives only.
  const extensions = { radius: 'br:ghcr.io/radius-project/bicep-types-radius:edge' };
  const daprApps = {
    'dapr-app': 'secretStores', 'dapr-state-app': 'stateStores',
    'dapr-pubsub-app': 'pubSubBrokers', 'dapr-config-app': 'configurationStores',
  };
  for (const type of Object.values(daprApps)) {
    execFileSync(process.env.RAD_CLI || 'rad', ['bicep', 'publish-extension',
      '-f', path.resolve(__dirname, `../../Dapr/${type}/${type}.yaml`),
      '--target', path.join(dir, `${type}.tgz`)], { cwd: dir, stdio: 'pipe' });
    extensions[type] = `./${type}.tgz`;
  }
  for (const file of ['dapr-client.js', 'dapr-state-client.js', 'dapr-pubsub-client.js', 'dapr-config-client.js']) {
    fs.copyFileSync(path.join(__dirname, file), path.join(dir, file));
  }
  fs.copyFileSync(path.join(__dirname, 'modules/dapr.bicep'), path.join(dir, 'dapr.bicep'));
  fs.writeFileSync(path.join(dir, 'bicepconfig.json'), JSON.stringify({
    experimentalFeaturesEnabled: { ociEnabled: true }, extensions,
  }));
  const components = ['secretstores', 'statestores', 'pubsubbrokers'];
  for (const file of ['app', 'route', 'azure-aca', ...Object.keys(daprApps), 'modules/containers', 'modules/persistentvolumes',
    'modules/secrets', 'modules/routes', ...components.map(name => `modules/${name}`)]) {
    const name = path.basename(file);
    const source = fs.readFileSync(path.join(__dirname, `${file}.bicep`), 'utf8');
    const copy = path.join(dir, `${name}.bicep`);
    fs.writeFileSync(copy, source);
    if (daprApps[name]) run('restore', copy);
    const template = JSON.parse(run('build', copy, '--no-restore', '--stdout'));
    if (name === 'app') assert.equal(template.parameters.token.type, 'securestring');
    if (daprApps[name]) assert.equal((template.resources.store ?? template.resources.broker).import, daprApps[name]);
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
        assert.equal(component.properties.metadata.find(m => m.name === 'azureClientId').value, "[reference('reader').clientId]");
        synthetic = synthetic.replace('reader.properties.clientId', `'${clientId}'`);
        if (name === 'pubsubbrokers') {
          const { bus, topic, subscriptions } = template.resources;
          assert.ok(bus.existing && topic.existing && subscriptions.existing);
          assert.match(subscriptions.name, /variables\('scopes'\)\[copyIndex\(\)\]/);
          assert.match(component.properties.copy[0].input, /reference\(format\('subscriptions\[/);
          synthetic = 'param serviceBus object\n' + synthetic
            .replace('bus.sku.name', 'serviceBus.sku')
            .replace('topic.properties.status', 'serviceBus.topicStatus')
            .replace('subscriptions[i].properties', 'serviceBus.subscriptions[id]');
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
  const token = randomUUID();
  const sample = snapshot('app', { environment: 'test', token }).predictedResources;
  const [app, secret, disk, web, frontend] = sample.map(r => ({ ...r.properties, type: r.type.split('@')[0] }));
  const prefix = '/planes/radius/local/resourceGroups/test/providers';
  const configType = 'Radius.Dapr/configurationStores';
  for (const resource of [app, secret, disk, web, frontend]) resource.id = `${prefix}/${resource.type}/${resource.name}`;
  const recipe = (resource, entries = recipes, hash = resource === frontend ? 'fedcba9876543210' : '0123456789abcdef') => {
    const { source, parameters } = entries[resource.type];
    const name = resource.type === configType ? 'statestores' : resource.type.split('/')[1].toLowerCase();
    assert.equal(source, `${options.recipeRepository}/${name}:${options.recipeTag}`);
    const context = { azure: { resourceNameHash: hash }, resource,
      environment: { id: resource.properties.environment }, application: { id: resource.properties.application } };
    return snapshot(name, { ...parameters, context });
  };

  const serviceBus = { sku: 'Standard', topicStatus: 'Active', subscriptions: { 'demo-pubsub-client': { status: 'Active', requiresSession: false } } };
  const brokerType = 'Radius.Dapr/pubSubBrokers';
  const withBus = (entries, reads = serviceBus) => ({
    ...entries, [brokerType]: { ...entries[brokerType], parameters: { ...entries[brokerType].parameters, serviceBus: reads } },
  });
  await t.test('scope an opt-in Service Bus component to one topic, existing subscriptions and approved clients', () => {
    assert.equal(recipes[brokerType], undefined);
    assert.equal(recipes[web.type].parameters.daprPubSub, undefined);
    const environment = `${prefix}/Radius.Core/environments/demo`;
    const [demo, broker, client] = snapshot('dapr-pubsub-app', { environment }).predictedResources.map(r => ({
      ...r.properties, type: r.type.split('@')[0], id: `${prefix}/${r.type.split('@')[0]}/${r.properties.name}`,
    }));
    assert.equal(broker.type, brokerType);
    assert.equal(client.properties.connections.broker.source, "[reference('broker').id]");
    broker.properties.application = client.properties.application = demo.id;
    client.properties.connections.broker.source = broker.id;
    const binding = {
      environmentId: environment, applicationId: demo.id, brokerId: broker.id, consumers: { 'demo-pubsub-client': client.id },
      namespaceName: 'demo-bus', topicName: 'radius-test', identityName: 'bus-client',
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
      componentType: 'pubsub.azure.servicebus.topics', version: 'v1', ignoreErrors: false, scopes: ['demo-pubsub-client'],
      metadata: [
        { name: 'namespaceName', value: 'demo-bus.servicebus.windows.net' },
        { name: 'azureClientId', value: clientId }, { name: 'disableEntityManagement', value: 'true' },
        { name: 'allowedTopics', value: binding.topicName },
      ],
    });
    assert.deepEqual(render({}, { ...serviceBus, sku: 'Premium' }).outputs, result.outputs);
    const two = pack({ ...options, daprPubSub: { ...binding, consumers: { ...binding.consumers, worker: web.id } } });
    const subscriptions = { ...serviceBus.subscriptions, worker: { status: 'Active', requiresSession: false } };
    const multiple = () => recipe({ ...broker, properties: { ...broker.properties, scopes: ['worker', 'demo-pubsub-client'] } },
      withBus(two, { ...serviceBus, subscriptions }));
    assert.deepEqual(multiple().predictedResources[0].properties.scopes, ['demo-pubsub-client', 'worker']);
    subscriptions.worker.status = 'Disabled';
    assert.throws(multiple, /active, non-session subscription/);
    for (const [changes, error] of [
      [{ sku: 'Basic' }, /Standard or Premium/],
      [{ topicStatus: 'Disabled' }, /topic must be active/],
      [{ subscriptions: { 'demo-pubsub-client': { status: 'Active', requiresSession: true } } }, /non-session/],
      [{ subscriptions: { 'demo-pubsub-client': { status: 'Active', forwardTo: 'other' } } }, /without forwarding/],
    ]) assert.throws(() => render({}, { ...serviceBus, ...changes }), error);
    for (const [changes, error] of [
      [{ topicName: 'demo,other' }, /single Service Bus topic/],
      [{ topicName: '*' }, /single Service Bus topic/],
      [{ namespaceName: 'sb://demo-bus' }, /namespace name/],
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
  await t.test('bind a scoped, private configuration reader without enabling state or exposing Redis settings', () => {
    assert.equal(recipes[configType], undefined);
    assert.equal(recipes[web.type].parameters.daprConfigurationStore, undefined);
    const environment = `${prefix}/Radius.Core/environments/demo`;
    const [demo, store, client] = snapshot('dapr-config-app', { environment }).predictedResources.map(r => ({
      ...r.properties, type: r.type.split('@')[0], id: `${prefix}/${r.type.split('@')[0]}/${r.properties.name}`,
    }));
    assert.equal(store.type, configType);
    assert.equal(client.properties.connections.config.source, "[reference('store').id]");
    store.properties.application = client.properties.application = demo.id;
    client.properties.connections.config.source = store.id;
    const binding = {
      environmentId: environment, applicationId: demo.id, storeId: store.id, consumers: { 'demo-config-client': client.id },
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
      componentType: 'configuration.redis', version: 'v1', ignoreErrors: false, scopes: ['demo-config-client'],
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
    assert.throws(() => render({}, { daprConfigurationStore: { ...binding, storeId: `${prefix}/Radius.Dapr/stateStores/demo-config` } }), /configurationStores/);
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
    const environment = `${prefix}/Radius.Core/environments/demo`;
    const [demo, state, client] = snapshot('dapr-state-app', { environment }).predictedResources.map(r => ({
      ...r.properties, type: r.type.split('@')[0], id: `${prefix}/${r.type.split('@')[0]}/${r.properties.name}`,
    }));
    assert.equal(state.type, type);
    assert.equal(client.properties.connections.state.source, "[reference('store').id]");
    state.properties.application = client.properties.application = demo.id;
    client.properties.connections.state.source = state.id;
    const binding = {
      environmentId: environment, applicationId: demo.id, storeId: state.id, consumers: { 'demo-state-client': client.id },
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
      componentType: 'state.redis', version: 'v1', ignoreErrors: false, scopes: ['demo-state-client'],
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
    const daprPubSub = { environmentId: environment, applicationId: demo.id, brokerId, consumers: binding.consumers,
      namespaceName: 'demo-bus', topicName: 'radius-test', identityName: binding.identityName };
    const all = pack({ ...options, daprStore: vault, daprStateStore: binding, daprPubSub });
    assert.equal(Object.keys(all).length, 7);
    const broker = { ...structuredClone(state), id: brokerId, name: 'events', type: brokerType };
    const bus = withBus(all, { ...serviceBus, subscriptions: { 'demo-state-client': { status: 'Active' } } });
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
    const environment = `${prefix}/Radius.Core/environments/demo`;
    const [demo, store, client] = snapshot('dapr-app', { environment }).predictedResources.map(r => ({
      ...r.properties, type: r.type.split('@')[0], id: `${prefix}/${r.type.split('@')[0]}/${r.properties.name}`,
    }));
    assert.equal(store.type, type);
    assert.equal(client.properties.connections.store.source, "[reference('store').id]");
    store.properties.application = client.properties.application = demo.id;
    client.properties.connections.store.source = store.id;
    const binding = {
      environmentId: environment, applicationId: demo.id, storeId: store.id, consumers: { 'demo-reader': client.id },
      vaultName: 'kv-dapr-demo', identityName: 'dapr-reader',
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
      componentType: 'secretstores.azure.keyvault', version: 'v1', ignoreErrors: false, scopes: ['demo-reader'],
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
    assert.equal(consumer.properties.configuration.dapr.appId, 'demo-reader');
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
    for (const scopes of [undefined, [], ['demo-reader', 'demo-reader'], ['unapproved']]) {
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
    extra.properties.extensions.daprSidecar.appId = 'demo-reader';
    assert.throws(() => recipe(extra, combined), /platform-approved/);
  });

  assert.equal(secret.properties.data.token.value, "[parameters('token')]");
  secret.properties.data.token.value = token;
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
      [{ worker: sibling }, /one HTTP port/],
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

  assert.equal(frontend.properties.connections.backend.source, "[reference('backend').id]");
  frontend.properties.connections.backend.source = web.id;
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
  let request, url, body, status;
  vm.runInNewContext(client.args[0], {
    process: { env: Object.fromEntries(client.env.map(e => [e.name, e.value])) },
    require: () => ({ createServer(handler) { request = handler; return { listen() {} }; } }),
    fetch: async address => { url = address; return { ok: true, text: () => status }; },
    AbortSignal,
  });
  const response = { end(value) { body = value; }, writeHead(code) { assert.equal(code, 502); return this; } };
  status = 'secret=present current=v2 first=v1\n';
  await request({}, response);
  assert.equal(url, `https://${hosts.web}/`);
  assert.equal(body, `frontend=v1 ${status}`);
  status = token;
  await request({}, response);
  assert.equal(body, 'Backend unavailable');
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
  frontend.connections.backend.id = disk.id;
  assert.throws(variables, /declared source/);
  frontend.connections.backend.id = web.id;
  frontend.properties.connections.BACKEND = { source: web.id };
  frontend.connections.BACKEND = frontend.connections.backend;
  assert.throws(variables, /names collide/);
  delete frontend.properties.connections.BACKEND;
  delete frontend.connections.BACKEND;

  const [example] = snapshot('route', { environment: 'test' }).predictedResources.filter(r => r.type.startsWith('Radius.Compute/routes'));
  const route = { ...example.properties, type: 'Radius.Compute/routes' };
  const [rule] = route.properties.rules;
  assert.equal(rule.destinationContainer.resourceId, "[reference('frontend').id]");
  rule.destinationContainer.resourceId = frontend.id;
  route.properties.application = app.id;
  const second = { ...frontend, name: 'second', id: `${prefix}/Radius.Compute/containers/second` };
  const fixtures = Object.fromEntries([frontend, second].map((r, i) => [r.name, {
    id: r.id,
    properties: { ...r.properties, application: app.id, hosts: { frontend: `${i ? 'ca-2222222222222222' : front.name}.internal.example.invalid` } },
  }]));
  const context = { resource: route, application: { id: app.id }, environment: { id: 'test' }, azure: { resourceNameHash: '3333333333333333' } };
  const routed = pack({ ...options, allowHttpRoutes: true });
  const render = (pack = routed) => snapshot('routes', { ...pack[route.type].parameters, context, fixtures });
  assert.equal(routed[route.type].source, `${options.recipeRepository}/routes:v1`);
  assert.throws(() => render(recipes), /allowHttpRoutes/);
  assert.throws(() => pack({ ...options, allowHttpRoutes: true, externalIngressContainerId: web.id }), /not both/);
  const first = render();
  const [config] = first.predictedResources;
  assert.equal(config.id, `${acaEnvironmentId}/httpRouteConfigs/route3333333333333333`);
  assert.equal(config.properties.rules[0].targets[0].containerApp, front.name);
  assert.match(first.outputs.result, /'listener', createObject\('hostname', reference\(.*\.fqdn, 'port', 443, 'protocol', 'HTTPS'/);
  assert.ok(first.outputs.result.includes(`createArray('${config.id}')`));
  rule.matches.push({ httpPath: '/' });
  route.properties.rules.push({
    matches: [{ httpPath: '/demo/items/ ' }, { httpPath: '/help' }],
    destinationContainer: { ...rule.destinationContainer, resourceId: second.id },
  });
  const [changed] = render().predictedResources;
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

test('Dapr configuration reads one exact key and releases only a status', async () => {
  const key = 'radius-test-key';
  const marker = 'dapr-config-ok';
  const unexpected = randomUUID();
  const logs = [];
  const calls = [];
  let handler, reply;
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, 'dapr-config-client.js'), 'utf8'), {
    process: { env: { CONNECTION_CONFIG_COMPONENTNAME: 'cfg-test' } },
    require: () => ({ createServer(fn) { handler = fn; return { listen() {} }; } }),
    fetch: async (url, options) => {
      calls.push({ url, method: options.method, redirect: options.redirect });
      if (reply instanceof Error) throw reply;
      return reply;
    },
    console: { log: line => logs.push(line), error: line => logs.push(line) },
    AbortSignal,
  });
  async function check(response, url = '/check') {
    reply = response;
    let status = 200, body;
    await handler({ method: 'GET', url }, {
      setHeader() {}, writeHead(code) { status = code; return this; }, end(text) { body = text; },
    });
    return [status, body];
  }
  const json = items => ({ status: 200, json: async () => items });
  const good = { [key]: { value: marker, version: '1' } };
  assert.equal((await check(json(good), '/check?key=other'))[0], 404);
  assert.equal(calls.length, 0);
  const cases = [
    [json(good), 200, 'configuration=verified'],
    [{ status: 204 }, 503, 'configuration missing'],
    [json({}), 503, 'configuration missing'],
    [json({ other: { value: marker } }), 503, 'configuration missing'],
    [json({ [key]: { value: unexpected } }), 503, 'configuration mismatch'],
    [json({ ...good, other: { value: unexpected } }), 502, 'invalid response'],
    [json({ [key]: { value: 1 } }), 502, 'invalid response'],
    [{ status: 200, json: async () => { throw new SyntaxError(unexpected); } }, 502, 'invalid response'],
    [{ status: 500 }, 503, 'configuration read failed'],
    [Object.assign(new Error(unexpected), { name: 'TimeoutError' }), 504, 'configuration timed out'],
    [new Error(unexpected), 503, 'configuration unavailable'],
  ];
  for (const [response, status, text] of cases) assert.deepEqual(await check(response), [status, `${text}\n`]);
  assert.equal(calls.length, cases.length);
  for (const call of calls) assert.deepEqual(call, {
    method: 'GET', url: `http://127.0.0.1:3500/v1.0/configuration/cfg-test?key=${key}`, redirect: 'error',
  });
  assert.deepEqual(logs, []);
});

test('Dapr pub/sub requires both a successful publish and the matching callback, in either order', async () => {
  const handlers = {};
  const logs = [];
  const pubsubname = 'ps-demo';
  const topic = 'radius-test';
  let publish, event, expire;
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, 'dapr-pubsub-client.js'), 'utf8'), {
    process: { env: { CONNECTION_BROKER_COMPONENTNAME: pubsubname } },
    require: name => name === 'node:crypto' ? { randomUUID } : {
      createServer: handler => ({ listen(port, address) { handlers[port] = { handler, address }; } }),
    },
    fetch: (url, options) => {
      publish = Promise.withResolvers();
      publish.url = url;
      publish.options = options;
      event = { specversion: '1.0', id: randomUUID(), pubsubname, topic, data: JSON.parse(options.body) };
      return publish.promise;
    },
    setTimeout(fn, ms) { assert.equal(ms, 15000); expire = fn; return 1; },
    clearTimeout() { expire = undefined; },
    console: { log: value => logs.push(value), error: value => logs.push(value) },
    AbortSignal,
  });
  async function request(port, method, url, payload) {
    let status = 200, body;
    const req = { method, url, setEncoding() { return [JSON.stringify(payload)]; } };
    await handlers[port].handler(req, {
      setHeader() {}, writeHead(code) { status = code; return this; }, end(value) { body = value; },
    });
    return { status, body };
  }
  const check = () => request(8080, 'POST', '/check');
  const deliver = data => request(8081, 'POST', '/messages', data);
  assert.equal(handlers[8081].address, '127.0.0.1');
  const discovery = await request(8081, 'GET', '/dapr/subscribe');
  assert.deepEqual(JSON.parse(discovery.body), [{ pubsubname, topic, routes: { default: '/messages' } }]);
  assert.equal((await request(8080, 'POST', '/messages', {})).status, 404);

  const first = check();
  assert.equal(publish.url, `http://127.0.0.1:3500/v1.0/publish/${pubsubname}/${topic}?metadata.ttlInSeconds=60`);
  assert.equal(publish.options.method, 'POST');
  assert.ok(event.data.id);
  const previous = event;
  assert.equal((await check()).status, 409);
  assert.equal((await deliver(event)).status, 204);
  assert.equal((await deliver(event)).status, 204);
  publish.resolve({ status: 204 });
  const success = { status: 200, body: 'published=ok received=ok\n' };
  assert.deepEqual(await first, success);
  assert.equal(expire, undefined);

  const missed = check();
  assert.notEqual(event.data.id, previous.data.id);
  publish.resolve({ status: 204 });
  await deliver(previous);
  await deliver({ ...event, topic: 'other' });
  await deliver({ ...event, pubsubname: 'other' });
  await deliver({ data: event.data });
  expire();
  assert.deepEqual(await missed, { status: 504, body: 'delivery timed out\n' });
  await deliver(event);

  const failed = check();
  await deliver(event);
  publish.resolve({ status: 500 });
  assert.deepEqual(await failed, { status: 503, body: 'publish failed\n' });
  const offline = check();
  publish.reject(new Error(event.data.id));
  assert.deepEqual(await offline, { status: 503, body: 'publish unavailable\n' });
  const last = check();
  publish.resolve({ status: 204 });
  await deliver(event);
  assert.deepEqual(await last, success);
  assert.deepEqual(logs, []);
});

test('Dapr state client verifies an exact round trip, expires the unique key and never reports payloads', async () => {
  let handler, scenario, saved;
  const calls = [];
  const logs = [];
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, 'dapr-state-client.js'), 'utf8'), {
    process: { env: { CONNECTION_STATE_COMPONENTNAME: 'st-test' } },
    require: name => name === 'node:crypto' ? { randomUUID } : { createServer(fn) { handler = fn; return { listen() {} }; } },
    fetch: async (url, options) => {
      calls.push([options.method, url]);
      if (options.method === 'POST') {
        [saved] = JSON.parse(options.body);
        if (scenario === 'offline') throw new Error(saved.value);
        return { status: scenario === 'write' ? 500 : 204 };
      }
      if (options.method === 'GET') {
        return { status: scenario === 'read' ? 204 : 200, json: async () => scenario === 'mismatch' ? `${saved.value}x` : saved.value };
      }
      return { status: scenario === 'cleanup' ? 500 : 204 };
    },
    console: { log: line => logs.push(line), error: line => logs.push(line) },
    AbortSignal,
  });
  const keys = new Set();
  for (const mode of ['success', 'write', 'read', 'mismatch', 'cleanup', 'offline']) {
    scenario = mode;
    calls.length = 0;
    let status = 200, body;
    await handler({ method: 'POST', url: '/check' }, {
      setHeader() {}, writeHead(code) { status = code; return this; }, end(text) { body = text; },
    });
    assert.equal(saved.metadata.ttlInSeconds, '60');
    assert.ok(saved.key && saved.value && !keys.has(saved.key));
    keys.add(saved.key);
    assert.ok(!body.includes(saved.value) && !body.includes(saved.key));
    assert.equal(status, mode === 'success' ? 200 : 503);
    if (mode === 'success') {
      const base = 'http://127.0.0.1:3500/v1.0/state/st-test';
      assert.equal(body, 'state=verified\n');
      assert.deepEqual(calls, [['POST', base], ['GET', `${base}/${saved.key}`], ['DELETE', `${base}/${saved.key}`]]);
    } else {
      assert.ok(body.includes(mode === 'offline' ? 'unavailable' : mode));
    }
  }
  assert.deepEqual(logs, []);
});

test('Dapr client reports only status and requires a positive read and a provider RBAC denial', async () => {
  const secret = randomUUID();
  const ok = { status: 200, json: async () => ({ 'demo-allowed': secret }) };
  const failure = (message, errorCode = 'ERR_SECRET_GET') => ({ status: 500, json: async () => ({ errorCode, message }) });
  const denied = failure(`RESPONSE 403: Forbidden\n{"innererror":{"code":"ForbiddenByRbac"}} ${secret}`);
  let handler, replies;
  const calls = [];
  const logs = [];
  vm.runInNewContext(fs.readFileSync(path.join(__dirname, 'dapr-client.js'), 'utf8'), {
    process: { env: { CONNECTION_STORE_COMPONENTNAME: 'ss-test' } },
    require: () => ({ createServer(fn) { handler = fn; return { listen() {} }; } }),
    fetch: async url => {
      calls.push(url);
      const reply = replies.shift();
      if (reply instanceof Error) throw reply;
      return reply;
    },
    console: { log: line => logs.push(line), error: line => logs.push(line) },
    AbortSignal,
  });
  async function check(allowed, blocked) {
    replies = [allowed, blocked];
    let status = 200, body;
    await handler({ method: 'GET', url: '/check' }, {
      setHeader() {}, writeHead(code) { status = code; return this; }, end(text) { body = text; },
    });
    assert.ok(!body.includes(secret));
    return { status, body };
  }
  assert.deepEqual(await check(ok, denied), { status: 200, body: 'allowed=present denied=forbidden\n' });
  assert.deepEqual(calls, ['http://127.0.0.1:3500/v1.0/secrets/ss-test/demo-allowed',
    'http://127.0.0.1:3500/v1.0/secrets/ss-test/demo-denied']);
  for (const wrong of [
    { status: 200, json: async () => ({ 'demo-denied': secret }) }, { status: 204 }, { status: 403 },
    failure('403 ForbiddenByFirewall'), failure('404 SecretNotFound'), failure('403 ForbiddenByRbac', 'ERR_SECRET_STORE_NOT_FOUND'),
    new Error(`offline ${secret}`),
  ]) assert.equal((await check(ok, wrong)).status, 503);
  assert.equal((await check({ status: 200, json: async () => ({ token: secret }) }, denied)).status, 503);
  assert.deepEqual(logs, []);
});

function lifecycle(scenario) {
  const env = {
    WORKSPACE: 'test', SUBSCRIPTION: subscription, AZURE_RG: 'test', ACA_ENV: 'shared',
    REPO: options.recipeRepository, TAG: options.recipeTag, GROUP: 'existing', EXTERNAL: 'true',
  };
  const name = 'ca-1111111111111111';
  const host = `${name}.internal.example.invalid`;
  const id = `${scope}/Microsoft.App/containerApps/${name}`;
  const frontend = 'ca-4444444444444444';
  const frontendHost = `${frontend}.internal.example.invalid`;
  const frontendId = `${scope}/Microsoft.App/containerApps/${frontend}`;
  const routeName = 'route5555555555555555';
  const routeHost = `${routeName}.example.invalid`;
  const routeId = `${acaEnvironmentId}/httpRouteConfigs/${routeName}`;
  const binding = 'files-2222222222222222';
  const identity = `${scope}/Microsoft.ManagedIdentity/userAssignedIdentities/id-3333333333333333`;
  const resources = [id, frontendId, identity, `${scope}/Microsoft.Storage/storageAccounts/stp2222222222222222`,
    `${scope}/Microsoft.KeyVault/vaults/kv-3333333333333333`];
  const calls = [];
  const logs = [];
  const tokens = [];
  let group, external, release, routePath, deleted = false, probes = 0;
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
      assert.ok(args.includes('allowHttpRoutes=@/dev/stdin'));
      external = JSON.parse(input);
      assert.equal(external, scenario?.startsWith('external') ?? false);
      assert.ok(!args.some(a => a.startsWith('externalIngress')));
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
    if (op === 'rad deploy route.bicep') {
      assert.ok(external && release);
      routePath = args.find(a => a.startsWith('path=')).slice(5);
      assert.equal(routePath, release === 'v1' ? '/demo' : '/updated');
    }
    if (op === 'rad resource show') {
      if (args[3] === 'demo-route') return json({ properties: { listener: { hostname: routeHost, protocol: 'HTTPS', port: 443 } } });
      const hosts = args[3] === 'demo-frontend' ? { frontend: frontendHost } : { web: host };
      return json({ properties: { hosts } });
    }
    if (op === 'az containerapp show') {
      if (args[args.indexOf('--name') + 1] === frontend) {
        return json({ id: frontendId, env: acaEnvironmentId, host: frontendHost, external: false, identities: [] });
      }
      const storage = scenario === 'changed binding' && release === 'v2' ? 'files-4444444444444444' : binding;
      return json({ id, env: acaEnvironmentId, host, external: scenario === 'public backend', binding: storage, identities: [identity] });
    }
    if (op === 'az containerapp env' && args[2] === 'show') {
      return json({ id: deleted && scenario === 'changed environment' ? 'other' : acaEnvironmentId, location: 'eastus', domain: 'example.invalid' });
    }
    if (op === 'az containerapp env' && args[2] === 'http-route-config') {
      assert.equal(args[3], 'list');
      const rules = [{
        targets: [{ containerApp: scenario === 'external wrong target' ? name : frontend }],
        routes: [{ match: { pathSeparatedPrefix: routePath } }],
      }];
      const configs = [{ id: `${acaEnvironmentId}/httpRouteConfigs/unrelated` }];
      if (routePath || scenario === 'external existing route') configs.push({ id: routeId, host: routeHost, rules });
      return json(configs);
    }
    if (op === 'az resource list') return json([acaEnvironmentId, ...(release && !deleted ? resources : [])]);
    if (op === 'az containerapp env' && args[2] === 'storage') {
      const present = scenario === 'existing binding' || (release && (!deleted || scenario === 'binding left'));
      return json(['unrelated', ...(present ? [binding] : [])]);
    }
    if (command === 'curl') {
      assert.equal(args.at(-1), external ? `https://${routeHost}${routePath}` : `https://${frontendHost}/demo`);
      if (++probes === 1) return { status: 7 };
      const first = scenario === 'lost marker' ? release : 'v1';
      return { status: 0, stdout: `frontend=v1 secret=present current=${release} first=${first}\n200` };
    }
    if (op === 'rad resource delete') {
      if (args[2] === 'Radius.Compute/routes') {
        assert.equal(args[3], 'demo-route');
        if (scenario !== 'external route left') routePath = undefined;
      } else {
        assert.ok(!routePath);
      }
    }
    if (op === 'az resource wait') {
      assert.equal(args[args.indexOf('--ids') + 1], calls.at(-2).includes('demo-frontend') ? frontendId : id);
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
    'HTTPS 200: frontend=v1 secret=present current=v1 first=v1', 'HTTPS 200: frontend=v1 secret=present current=v2 first=v1',
  ]);
  assert.equal(new Set(tokens).size, 2);
  for (const token of tokens) assert.ok(token && ![...calls, ...logs].some(line => line.includes(token)));
  assert.equal(calls.filter(c => c.startsWith('curl ')).length, 3);
  const cleanup = calls.filter(c => c.includes(' delete ') || c.startsWith('az resource wait'));
  assert.deepEqual(cleanup.map(c => c.split(' ').slice(0, 3).join(' ')),
    ['rad resource delete', 'az resource wait', 'rad resource delete', 'az resource wait', 'rad app delete',
      'rad env delete', 'rad recipe-pack delete', 'rad group delete']);
  assert.ok(!calls.some(c => /--force|publish|^az .* delete /.test(c)));
  assert.ok(!calls.some(c => c.includes('route.bicep') || c.includes('http-route-config')));
});

test('smoke routes only to the frontend, updates the path and waits for deletion before either app', async () => {
  const args = ['--live', '--external'];
  const routed = lifecycle('external');
  await routed.run(args);
  assert.equal(routed.calls.filter(c => c.startsWith('rad deploy route.bicep')).length, 2);
  assert.deepEqual(routed.calls.filter(c => c.startsWith('rad resource delete')).map(c => c.split(' ')[4]),
    ['demo-route', 'demo-frontend', 'demo-web']);
  const stuck = lifecycle('external route left');
  await assert.rejects(stuck.run(args), /ACA route deletion/);
  assert.ok(!stuck.calls.some(c => c.includes('delete Radius.Compute/containers') || c.includes('group delete')));
  for (const scenario of ['external wrong target', 'external existing route']) {
    const unsafe = lifecycle(scenario);
    await assert.rejects(unsafe.run(args), /manual cleanup/);
    assert.ok(!unsafe.calls.some(c => c.startsWith('curl') || c.includes(' delete ')));
  }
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
  for (const scenario of ['existing binding', 'changed binding', 'public backend']) {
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
