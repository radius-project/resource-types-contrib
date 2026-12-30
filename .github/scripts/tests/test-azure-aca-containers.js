// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

// Offline checks for the Azure Container Apps containers Recipe, the ACA Recipe
// Pack and the ACA containers test apps.
const assert = require('node:assert/strict');
const { test } = require('node:test');
const {
  acaEnvironmentId, applicationId, compileApp, environmentId, location, radiusGroup, scope, snapshot, stage,
} = require('./lib-azure-aca-fixture');

const containerType = 'Radius.Compute/containers';
const webId = `${radiusGroup}/providers/${containerType}/web`;
const image = 'example.invalid/web:v1';
const appId = `${scope}/providers/Microsoft.App/containerApps/ca-1234567890abcdef`;
const secretId = `${radiusGroup}/providers/Radius.Security/secrets/creds`;
const diskId = `${radiusGroup}/providers/Radius.Compute/persistentVolumes/data`;
const readerId = `${scope}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/test-reader`;
const acrLoginServer = 'acatest.azurecr.io';
const acrPullIdentityId = `${scope}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/test-pull`;
const containerRecipe = 'Compute/containers/recipes/azure-aca/bicep/azure-aca-containers.bicep';
const keyVaultUrls = {
  password: 'https://test-vault.vault.azure.net/secrets/password',
  username: 'https://test-vault.vault.azure.net/secrets/username',
};
const credential = {
  id: secretId, name: 'creds', type: 'Radius.Security/secrets',
  properties: { status: { computedValues: { keyVaultUrls, userAssignedIdentityId: readerId } } },
};
const disk = {
  id: diskId, type: 'Radius.Compute/persistentVolumes',
  properties: { status: { computedValues: { acaEnvironmentId, storageName: 'files-test' } } },
};

function recipe(t) {
  return stage(t, {
    [containerRecipe]: containerRecipe,
    'Dapr/aca-dapr.bicep': 'Dapr/aca-dapr.bicep',
  });
}

const deploy = (dir, properties, { connections, environment = acaEnvironmentId, ...parameters } = {}) =>
  snapshot(dir, containerRecipe, {
    acaEnvironmentId: environment,
    ...parameters,
    context: {
      azure: { resourceNameHash: '1234567890abcdef' },
      application: { id: applicationId, name: 'app' },
      environment: { id: environmentId, name: 'env' },
      resource: { id: `${radiusGroup}/providers/${containerType}/demo`, name: 'demo', type: containerType, properties, connections },
    },
  });

test('maps a multi-container resource to one internal Container App', t => {
  const result = deploy(recipe(t), {
    replicas: 2,
    containers: {
      web: {
        image,
        command: ['run'],
        args: ['--serve'],
        env: { MODE: { value: 'testing' } },
        ports: { http: { containerPort: 8080 } },
        resources: { requests: { cpu: '0.5', memoryInMib: 1024 } },
        readinessProbe: { httpGet: { path: '/ready', port: 8080 }, periodSeconds: 5, initialDelaySeconds: 0 },
        livenessProbe: { tcpSocket: { port: 8080 }, terminationGracePeriodSeconds: 30 },
      },
      Sidecar: { image: 'example.invalid/sidecar:v1' },
    },
  });
  assert.equal(result.predictedResources.length, 1);
  const [app] = result.predictedResources;
  assert.equal(app.id, appId);
  assert.equal(app.location, location);
  assert.deepEqual(app.tags, { 'radapp.io-resource': 'demo', 'radapp.io-application': 'app', 'radapp.io-environment': 'env' });
  const { configuration, template, environmentId: env } = app.properties;
  assert.equal(env, acaEnvironmentId);
  assert.deepEqual(configuration, {
    activeRevisionsMode: 'Single',
    dapr: { enabled: false },
    registries: [],
    secrets: [],
    identitySettings: [],
    ingress: { external: false, allowInsecure: false, transport: 'auto', targetPort: 8080 },
  });
  assert.deepEqual(template.scale, { minReplicas: 2, maxReplicas: 2 });
  // Keys are sorted and lowercased, so the declaration order doesn't matter.
  assert.deepEqual(template.containers.map(c => c.name), ['sidecar', 'web']);
  assert.deepEqual(template.containers[0].resources, { cpu: 0.25, memory: '0.5Gi' });
  assert.deepEqual(template.containers[0].probes, []);
  const web = template.containers[1];
  assert.deepEqual(web.resources, { cpu: 0.5, memory: '1Gi' });
  assert.deepEqual([web.image, web.command, web.args], [image, ['run'], ['--serve']]);
  assert.deepEqual(web.env, [{ name: 'MODE', value: 'testing' }]);
  assert.deepEqual(web.probes, [
    { type: 'Readiness', httpGet: { port: 8080, path: '/ready', scheme: 'HTTP' },
      periodSeconds: 5, timeoutSeconds: 1, failureThreshold: 3, successThreshold: 1, initialDelaySeconds: 0 },
    { type: 'Liveness', tcpSocket: { port: 8080 },
      periodSeconds: 10, timeoutSeconds: 1, failureThreshold: 3, successThreshold: 1, terminationGracePeriodSeconds: 30 },
  ]);
  // The host is read from the deployed app, keyed by the declared container name.
  assert.match(result.outputs.result, /'resources', createArray\('[^']*ca-1234567890abcdef'\)/);
  assert.match(result.outputs.result, /createObject\('hosts', createObject\('web', reference\('[^']*ca-1234567890abcdef', '[^']*'\)\.configuration\.ingress\.fqdn\)\)/);
});

test('a headless resource has no ingress and gets connected peer hosts', t => {
  const peer = { id: webId, type: containerType, properties: {
    containers: { web: { image, ports: { http: { containerPort: 80 } } } },
    hosts: { web: 'ca-1.internal.example.invalid' },
  } };
  const result = deploy(recipe(t), {
    connections: { web: { source: webId }, quiet: { source: webId, disableDefaultEnvVars: true }, mine: { source: webId } },
    containers: { worker: { image, env: { CONNECTION_MINE_HOSTS: { value: 'explicit' } } } },
  }, { connections: { web: peer, quiet: peer, mine: peer }, acaLocation: 'westus3' });
  const [app] = result.predictedResources;
  assert.equal(app.location, 'westus3');
  assert.equal(app.properties.configuration.ingress, null);
  assert.deepEqual(result.outputs.result.values.hosts, {});
  // Explicit variables win over generated ones, and disableDefaultEnvVars suppresses a connection.
  assert.deepEqual(app.properties.template.containers[0].env, [
    { name: 'CONNECTION_MINE_HOSTS', value: 'explicit' },
    { name: 'CONNECTION_WEB_HOSTS', value: JSON.stringify(peer.properties.hosts) },
  ]);
});

test('producer references take precedence over plain values without exposing values', t => {
  const redisId = `${radiusGroup}/providers/Radius.Data/redisCaches/cache`;
  const result = deploy(recipe(t), {
    connections: {
      cache: { source: redisId },
      creds: { source: secretId, disableDefaultEnvVars: true },
      quiet: { source: redisId, disableDefaultEnvVars: true },
    },
    containers: { worker: { image, env: { CONNECTION_CACHE_PORT: { value: '7000' } } } },
  }, { connections: {
    cache: {
      id: redisId, name: 'cache', type: 'Radius.Data/redisCaches', secretName: 'cache-secret', awsIamPolicy: '{}',
      secrets: { Password: { source: secretId, key: 'password' } },
      properties: {
        host: 'redis.internal', port: 6379, tls: true, accessKey: null, password: 'plain', Name: 'cache-db',
        recipe: { name: 'default' }, status: { ready: true }, provisioningState: 'Succeeded',
        secrets: { password: 'x' }, secretName: 'cache-secret', awsIamPolicy: '{}',
      },
    },
    creds: credential,
    quiet: { id: redisId, name: 'cache', type: 'Radius.Data/redisCaches', properties: { host: 'redis.internal' } },
  } });
  const { configuration, template } = result.predictedResources[0].properties;
  const { env } = template.containers[0];
  // The explicit variable wins and the nested Name wins over the top-level name.
  // Redacted and excluded properties produce nothing. The producer's password
  // reference, not its ordinary property of the same name, wins.
  assert.deepEqual(env, [
    { name: 'CONNECTION_CACHE_PORT', value: '7000' },
    { name: 'CONNECTION_CACHE_ID', value: redisId },
    { name: 'CONNECTION_CACHE_TYPE', value: 'Radius.Data/redisCaches' },
    { name: 'CONNECTION_CACHE_HOST', value: 'redis.internal' },
    { name: 'CONNECTION_CACHE_NAME', value: 'cache-db' },
    { name: 'CONNECTION_CACHE_TLS', value: 'True' },
    { name: 'CONNECTION_CACHE_PASSWORD', secretRef: configuration.secrets[0].name },
  ]);
  assert.deepEqual(configuration.secrets, [
    { name: configuration.secrets[0].name, keyVaultUrl: keyVaultUrls.password, identity: readerId },
  ]);
});

test('direct env and secret volumes reuse Key Vault references; SMB mounts use the matching environment binding', t => {
  const producer = `${radiusGroup}/providers/Radius.Data/redisCaches/producer`;
  const result = deploy(recipe(t), {
    connections: { credentials: { source: secretId }, producer: { source: producer }, disk: { source: diskId } },
    containers: { web: { image,
      env: { PASSWORD: { valueFrom: { secretKeyRef: { secretName: 'creds', key: 'password' } } } },
      volumeMounts: [{ volumeName: 'secrets', mountPath: '/run/secret' }, { volumeName: 'data', mountPath: '/data' }],
    } },
    volumes: { secrets: { secretName: 'creds' }, data: { persistentVolume: { resourceId: diskId, accessMode: 'ReadWriteMany' } } },
  }, { connections: {
    credentials: { ...credential, type: undefined }, disk,
    producer: { id: producer, type: 'Radius.Data/redisCaches', properties: { secretName: 'creds' } },
  } });
  const [app] = result.predictedResources;
  const { configuration, template } = app.properties;
  assert.equal(configuration.secrets.length, 2);
  assert.deepEqual(app.identity, { type: 'UserAssigned', userAssignedIdentities: { [readerId]: {} } });
  assert.deepEqual(configuration.identitySettings, [{ identity: readerId, lifecycle: 'None' }]);
  const password = configuration.secrets.find(entry => entry.keyVaultUrl === keyVaultUrls.password).name;
  const env = Object.fromEntries(template.containers[0].env.map(entry => [entry.name, entry]));
  for (const name of ['PASSWORD', 'CONNECTION_CREDENTIALS_PASSWORD', 'CONNECTION_PRODUCER_PASSWORD']) {
    assert.deepEqual(env[name], { name, secretRef: password });
  }
  const [smb, secret] = template.volumes;
  assert.deepEqual(smb, { name: smb.name, storageType: 'AzureFile', storageName: 'files-test' });
  assert.equal(secret.storageType, 'Secret');
  assert.deepEqual(secret.secrets.find(entry => entry.path === 'password'), { path: 'password', secretRef: password });
  assert.deepEqual(template.containers[0].volumeMounts, [
    { volumeName: secret.name, mountPath: '/run/secret' }, { volumeName: smb.name, mountPath: '/data' },
  ]);
});

test('rejects missing secret references and invalid volume bindings without falling back to plain env', t => {
  const dir = recipe(t);
  const producer = `${radiusGroup}/providers/Radius.Data/redisCaches/producer`;
  const input = {
    connections: { backing: { source: diskId } },
    volumes: { data: { persistentVolume: { resourceId: diskId, accessMode: 'ReadWriteMany' } } },
    containers: { web: { image, volumeMounts: [{ volumeName: 'data', mountPath: '/data' }] } },
  };
  assert.throws(() => deploy(dir, input, { connections: { backing: {
    ...disk, properties: { status: { computedValues: { acaEnvironmentId: `${acaEnvironmentId}-wrong`, storageName: 'files-test' } } },
  } } }), /binding for this ACA environment/);
  const atRoot = structuredClone(input);
  atRoot.containers.web.volumeMounts[0].mountPath = '/';
  assert.throws(() => deploy(dir, atRoot, { connections: { backing: disk } }), /non-root/);
  const defaultMode = structuredClone(input);
  delete defaultMode.volumes.data.persistentVolume.accessMode;
  assert.throws(() => deploy(dir, defaultMode, { connections: { backing: disk } }), /accessMode ReadWriteMany/);
  const producerOnly = {
    connections: { producer: { source: producer } }, containers: { web: { image } },
  };
  assert.throws(() => deploy(dir, producerOnly, { connections: { producer: {
    id: producer, properties: { password: 'must-not-be-emitted', secretName: 'creds' },
  } } }), /Connect exactly one Key Vault-backed Radius secret/);
  assert.throws(() => deploy(dir, {
    containers: { web: { image, env: { KEY: { valueFrom: { secretKeyRef: { secretName: 'creds', key: 'missing' } } } } } },
    connections: { creds: { source: secretId, disableDefaultEnvVars: true } },
  }, { connections: { creds: credential } }), /does not have key missing/);
});

test('a peer that no longer declares a port publishes no stale hosts', t => {
  const peer = { id: webId, type: containerType, properties: {
    containers: { web: { image } }, hosts: { web: 'ca-1.internal.example.invalid' },
  } };
  const result = deploy(recipe(t), {
    connections: { web: { source: webId } }, containers: { worker: { image } },
  }, { connections: { web: peer } });
  assert.deepEqual(result.predictedResources[0].properties.template.containers[0].env,
    [{ name: 'CONNECTION_WEB_HOSTS', value: '{}' }]);
});

const httpMetric = { kind: 'custom', customMetric: 'httpConcurrency', target: { averageValue: 10 } };
const cpuMetric = { kind: 'cpu', target: { averageUtilization: 50 } };
const memoryMetric = { kind: 'memory', target: { averageValue: 268435456 } };

test('maps HTTP and resource scaling rules without changing fixed scaling', t => {
  const dir = recipe(t);
  const containers = { web: { image, ports: { http: { containerPort: 80 } } } };
  const scale = properties => deploy(dir, { containers, ...properties }).predictedResources[0].properties.template.scale;
  assert.deepEqual(scale({ replicas: 0, autoScaling: { maxReplicas: 2, metrics: [httpMetric] } }), {
    minReplicas: 0, maxReplicas: 2, rules: [{ name: 'http', http: { metadata: { concurrentRequests: '10' } } }],
  });
  assert.deepEqual(scale({ autoScaling: { metrics: [cpuMetric, memoryMetric] } }), {
    minReplicas: 1, maxReplicas: 10,
    rules: [
      { name: 'cpu', custom: { type: 'cpu', metadata: { type: 'Utilization', value: '50' } } },
      { name: 'memory', custom: { type: 'memory', metadata: { type: 'AverageValue', value: '268435456' } } },
    ],
  });
});

test('rejects autoscaling inputs that ACA cannot honor', t => {
  const dir = recipe(t);
  const containers = { web: { image, ports: { http: { containerPort: 80 } } } };
  for (const [properties, reason] of [
    [{ autoScaling: { metrics: [] } }, /at least one scaling metric/],
    [{ autoScaling: { metrics: [cpuMetric, cpuMetric] } }, /at most one rule per metric/],
    [{ replicas: 3, autoScaling: { maxReplicas: 2, metrics: [cpuMetric] } }, /replicas <= maxReplicas/],
    [{ autoScaling: { maxReplicas: 1001, metrics: [cpuMetric] } }, /between 1 and 1000/],
    [{ replicas: 0, autoScaling: { metrics: [httpMetric, cpuMetric] } }, /HTTP concurrency autoscaling as the only rule/],
    [{ containers: { web: { image } }, autoScaling: { metrics: [httpMetric] } }, /requires an HTTP listener/],
    [{ autoScaling: { metrics: [{ ...cpuMetric, target: { averageUtilization: 101 } }] } }, /averageUtilization from 1 to 100/],
    [{ autoScaling: { metrics: [{ ...cpuMetric, target: { averageUtilization: 50, value: 1 } }] } }, /exactly one scaling target/],
    [{ autoScaling: { metrics: [{ ...httpMetric, customMetric: 'arbitrary' }] } }, /custom httpConcurrency/],
  ]) {
    assert.throws(() => deploy(dir, { containers, ...properties }), reason);
  }
});

test('orders init containers and keeps their mounts and secret references separate from the workload', t => {
  const result = deploy(recipe(t), {
    connections: {
      creds: { source: secretId, disableDefaultEnvVars: true },
      files: { source: diskId, disableDefaultEnvVars: true },
    },
    volumes: { data: { persistentVolume: { resourceId: diskId, accessMode: 'ReadWriteMany' } } },
    containers: {
      'init-02': {
        image, initContainer: true, command: ['run'], args: ['--prepare'],
        env: { KEY: { valueFrom: { secretKeyRef: { secretName: 'creds', key: 'password' } } } },
        volumeMounts: [{ volumeName: 'data', mountPath: '/data' }],
      },
      web: { image, resources: { requests: { cpu: '2', memoryInMib: 4096 } } },
      'init-01': { image, initContainer: true },
    },
  }, { connections: { creds: credential, files: disk } });
  const { configuration, template } = result.predictedResources[0].properties;
  assert.deepEqual(template.containers.map(c => c.name), ['web']);
  assert.deepEqual(template.initContainers.map(c => c.name), ['init-01', 'init-02']);
  const second = template.initContainers[1];
  assert.equal(second.probes, undefined);
  assert.deepEqual([second.command, second.args], [['run'], ['--prepare']]);
  assert.deepEqual(second.volumeMounts, [{ volumeName: template.volumes[0].name, mountPath: '/data' }]);
  assert.equal(configuration.secrets.length, 1);
  assert.deepEqual(second.env, [{ name: 'KEY', secretRef: configuration.secrets[0].name }]);
  assert.equal(configuration.secrets[0].keyVaultUrl, keyVaultUrls.password);
});

test('configures managed registry pulls only for exact image hosts, including init images', t => {
  const dir = recipe(t);
  const bindings = { acrLoginServer, acrPullIdentityId };
  const privateImage = `${acrLoginServer}/demo/nginx:v1`;
  const webWithSecret = {
    image,
    env: { KEY: { valueFrom: { secretKeyRef: { secretName: 'creds', key: 'password' } } } },
  };
  const app = deploy(dir, {
    connections: { creds: { source: secretId, disableDefaultEnvVars: true } },
    containers: { web: webWithSecret, setup: { initContainer: true, image: privateImage } },
  }, { ...bindings, connections: { creds: credential } }).predictedResources[0];
  assert.deepEqual(app.identity, {
    type: 'UserAssigned', userAssignedIdentities: { [readerId]: {}, [acrPullIdentityId]: {} },
  });
  assert.deepEqual(app.properties.configuration.registries, [{ server: acrLoginServer, identity: acrPullIdentityId }]);
  assert.deepEqual(app.properties.configuration.identitySettings, [readerId, acrPullIdentityId].map(identity => ({
    identity, lifecycle: 'None',
  })));
  const shared = deploy(dir, {
    connections: { creds: { source: secretId, disableDefaultEnvVars: true } },
    containers: { web: { ...webWithSecret, image: privateImage } },
  }, {
    ...bindings, acrPullIdentityId: readerId.toUpperCase(), connections: { creds: credential },
  }).predictedResources[0];
  assert.deepEqual(shared.identity.userAssignedIdentities, { [readerId]: {} });
  assert.deepEqual(shared.properties.configuration.registries, [{ server: acrLoginServer, identity: readerId }]);

  const unrelated = deploy(dir, {
    containers: { web: { image: `${acrLoginServer}.example.invalid/demo:v1` } },
  }, bindings).predictedResources[0];
  assert.deepEqual(unrelated.identity, { type: 'None' });
  assert.deepEqual(unrelated.properties.configuration.registries, []);
  for (const invalid of [{ acrLoginServer }, { acrPullIdentityId },
    { ...bindings, acrLoginServer: `https://${acrLoginServer}/demo` },
    { ...bindings, acrPullIdentityId: `${scope}/providers/Microsoft.App/containerApps/test` },
  ]) {
    assert.throws(() => deploy(dir, { containers: { web: { image } } }, invalid), /Set acrLoginServer.*acrPullIdentityId.*together/);
  }
});

test('rejects fields and values Azure Container Apps cannot honor', t => {
  const dir = recipe(t);
  const one = spec => ({ containers: { web: { image, ...spec } } });
  for (const [properties, reason, connections] of [
    [one({ workingDir: '/tmp' }), /does not support: containers\.web\.workingDir/],
    [one({ resources: { limits: { cpu: '1' } } }), /containers\.web\.resources\.limits/],
    [one({ initContainer: true }), /at least one container without initContainer/],
    [{ containers: { web: { image }, setup: { image, initContainer: true, ports: { http: { containerPort: 80 } } } } },
      /Init container setup cannot declare ports or probes/],
    [{ containers: { web: { image }, setup: { image, initContainer: true, livenessProbe: { tcpSocket: { port: 80 } } } } },
      /Init container setup cannot declare ports or probes/],
    [one({ volumeMounts: [{ volumeName: 'data', mountPath: '/data' }] }), /undeclared volume data/],
    [{ ...one({}), extensions: { example: {} } }, /does not support: extensions other than daprSidecar/],
    [{ ...one({}), extensions: { daprSidecar: { config: 'custom' } } }, /supports only appId and appPort/],
    [{ ...one({}), extensions: { daprSidecar: { appId: 'bad--id' } } }, /Dapr appId must be/],
    [{ ...one({}), extensions: { daprSidecar: { appPort: 3500 } } }, /reserves ports 3500 and 50001/],
    [{ ...one({ ports: { http: { containerPort: 50001 } } }), extensions: { daprSidecar: {} } }, /reserves ports 3500 and 50001/],
    [{ ...one({ volumeMounts: [{ volumeName: 'data', mountPath: '/data' }] }), volumes: { data: { emptyDir: {} } } }, /does not support emptyDir/],
    [{ ...one({}), platformOptions: { location: 'x' } }, /does not support: platformOptions/],
    [{ ...one({}), restartPolicy: 'Never' }, /restartPolicy other than Always/],
    [{ containers: { web: { image }, WEB: { image } } }, /unique without regard to case/],
    [{ containers: { a: { image, ports: { p: { containerPort: 80 } } }, b: { image, ports: { p: { containerPort: 81 } } } } }, /one HTTP port/],
    [one({ ports: { p: { containerPort: 53, protocol: 'UDP' } } }), /must use TCP/],
    [one({ resources: { requests: { cpu: '0.25', memoryInMib: 1024 } } }), /matching CPU and memory/],
    [one({ resources: { requests: { cpu: '0.255', memoryInMib: 512 } } }), /0\.25 CPU increments/],
    [{ containers: { a: { image, resources: { requests: { cpu: '2', memoryInMib: 4096 } } }, b: { image } } }, /4096 MiB per replica/],
    [one({ readinessProbe: { exec: { command: ['true'] } } }), /does not support exec probes/],
    [one({ livenessProbe: { tcpSocket: { port: 80 }, successThreshold: 2 } }), /successThreshold must be between 1 and 1/],
    [one({ readinessProbe: { httpGet: { path: 'ready', port: 80 } } }), /absolute path/],
    [one({ env: { PASSWORD: { valueFrom: { secretKeyRef: { secretName: 'creds' } } } } }), /specify a literal value or a secretKeyRef/],
    [{ ...one({}), replicas: 0 }, /between 1 and 1000/],
    [{ ...one({}), recipe: { parameters: { ACAEnvironmentId: 'x', acaLocation: 'y' } } },
      /cannot override Recipe Pack parameters: ACAEnvironmentId, acaLocation\./],
    [{ ...one({}), recipe: { parameters: { ACRLoginServer: 'x', acrPullIdentityId: 'y' } } },
      /cannot override Recipe Pack parameters: ACRLoginServer, acrPullIdentityId\./],
    [{ ...one({}), connections: { a: { source: webId }, a_b: { source: webId } } }, /names collide after uppercasing/,
      { a: { id: webId, type: 'Radius.Data/redisCaches', properties: { b_host: 'x' } },
        a_b: { id: webId, type: 'Radius.Data/redisCaches', properties: { host: 'y' } } }],
    [{ ...one({}), connections: { web: { source: webId } } }, /did not resolve to its declared source/,
      { web: { id: `${radiusGroup}/providers/${containerType}/other`, type: containerType, properties: {} } }],
    [{ ...one({}), connections: { web: { source: webId, disableDefaultEnvVars: true } } }, /did not resolve to its declared source/, {}],
  ]) {
    assert.throws(() => deploy(dir, properties, { connections }), reason, JSON.stringify(properties));
  }
  assert.throws(() => deploy(dir, one({}), {
    environment: acaEnvironmentId.replace('/test-rg/', '/another-rg/'),
  }), /managed environment in the Azure provider resource group/);
});

test('maps an ACA-managed Dapr sidecar without enabling external ingress', t => {
  const dir = recipe(t);
  const props = { containers: { web: { image } }, extensions: { daprSidecar: { appId: 'backend', appPort: 3000 } } };
  const config = deploy(dir, props).predictedResources[0].properties.configuration;
  assert.deepEqual(config.dapr, { enabled: true, appId: 'backend', appPort: 3000, appProtocol: 'http' });
  assert.equal(config.ingress, null);
});

test('the checked-in pack wires the Recipes and keeps routes and Dapr bindings off by default', t => {
  const dir = stage(t, { 'pack.bicep': 'recipe-packs/azure-aca/azure-aca.bicep' });
  const recipes = params => snapshot(dir, 'pack.bicep', params).predictedResources[0].properties.properties.recipes;
  const bindings = { daprStateStore: {}, daprConfigurationStore: {}, daprVault: {}, daprPubSub: {} };
  assert.deepEqual(recipes({ acaEnvironmentId }), {
    [containerType]: {
      kind: 'bicep',
      source: 'ghcr.io/radius-project/azure-aca-recipes/containers:latest',
      parameters: { acaEnvironmentId, acaLocation: '', acrLoginServer: '', acrPullIdentityId: '', ...bindings },
    },
    'Radius.Compute/routes': {
      kind: 'bicep',
      source: 'ghcr.io/radius-project/azure-aca-recipes/routes:latest',
      parameters: { acaEnvironmentId, allowHttpRoutes: false },
    },
    'Radius.Compute/persistentVolumes': {
      kind: 'bicep',
      source: 'ghcr.io/radius-project/azure-aca-recipes/persistentvolumes:latest',
      parameters: { acaEnvironmentId, acaLocation: '' },
    },
    'Radius.Security/secrets': {
      kind: 'bicep',
      source: 'ghcr.io/radius-project/azure-aca-recipes/secrets:latest',
      parameters: { acaLocation: '' },
    },
    ...Object.fromEntries(Object.entries({
      stateStores: 'daprStateStore', configurationStores: 'daprConfigurationStore',
      secretStores: 'daprVault', pubSubBrokers: 'daprPubSub',
    }).map(([type, key]) => [`Radius.Dapr/${type}`, {
      kind: 'bicep',
      source: `ghcr.io/radius-project/azure-aca-recipes/${type.toLowerCase()}:latest`,
      parameters: { acaEnvironmentId, [key]: {} },
    }])),
  });
  const enabled = recipes({ acaEnvironmentId, acaLocation: 'westus3', allowHttpRoutes: true, acrLoginServer, acrPullIdentityId });
  assert.equal(enabled['Radius.Compute/routes'].parameters.allowHttpRoutes, true);
  assert.deepEqual(enabled[containerType].parameters, { acaEnvironmentId, acaLocation: 'westus3', acrLoginServer, acrPullIdentityId, ...bindings });
});

test('the ACA containers test app compiles with the checkout schema', t => {
  const resources = template => Object.values(template.resources).filter(r => r.type?.startsWith(`${containerType}@`));
  const app = compileApp(t, 'Compute/containers/test/azure-aca/app.bicep', {
    containers: 'Compute/containers/containers.yaml',
    routes: 'Compute/routes/routes.yaml',
  });
  assert.equal(resources(app).length, 2);
  assert.ok(app.parameters.webImage && app.parameters.webWorkingDir && app.parameters.applicationName);
});
