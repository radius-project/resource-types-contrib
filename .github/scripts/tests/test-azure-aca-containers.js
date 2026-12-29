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

function recipe(t) {
  return stage(t, { 'recipe.bicep': 'Compute/containers/recipes/azure-aca/bicep/azure-aca-containers.bicep' });
}

const deploy = (dir, properties, { connections, acaLocation, environment = acaEnvironmentId } = {}) =>
  snapshot(dir, 'recipe.bicep', {
    acaEnvironmentId: environment,
    ...(acaLocation === undefined ? {} : { acaLocation }),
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

test('rejects fields and values Azure Container Apps cannot honor', t => {
  const dir = recipe(t);
  const one = spec => ({ containers: { web: { image, ...spec } } });
  const secretId = `${radiusGroup}/providers/Radius.Security/secrets/creds`;
  for (const [properties, reason, connections] of [
    [one({ workingDir: '/tmp' }), /does not support: containers\.web\.workingDir/],
    [one({ resources: { limits: { cpu: '1' } } }), /containers\.web\.resources\.limits/],
    [one({ initContainer: true }), /containers\.web\.initContainer/],
    [one({ volumeMounts: [{ volumeName: 'data', mountPath: '/data' }] }), /containers\.web\.volumeMounts/],
    [{ ...one({}), autoScaling: { metrics: [] } }, /does not support: autoScaling/],
    [{ ...one({}), extensions: { daprSidecar: { appId: 'web' } } }, /does not support: extensions/],
    [{ ...one({}), volumes: { data: { emptyDir: {} } } }, /does not support: volumes/],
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
    [one({ env: { PASSWORD: { valueFrom: { secretKeyRef: { secretName: 'creds', key: 'password' } } } } }), /only literal values/],
    [{ ...one({}), replicas: 0 }, /between 1 and 1000/],
    [{ ...one({}), connections: { creds: { source: secretId } } }, /connections only to Radius\.Compute\/containers/,
      { creds: { id: secretId, type: 'Radius.Security/secrets', properties: {} } }],
    [{ ...one({}), connections: { web: { source: webId } } }, /did not resolve to its declared source/,
      { web: { id: `${radiusGroup}/providers/${containerType}/other`, type: containerType, properties: {} } }],
  ]) {
    assert.throws(() => deploy(dir, properties, { connections }), reason, JSON.stringify(properties));
  }
  assert.throws(() => deploy(dir, one({}), {
    environment: acaEnvironmentId.replace('/ns-aca-rg/', '/another-rg/'),
  }), /managed environment in the Azure provider resource group/);
});

test('the checked-in pack wires both Recipes and keeps routes off by default', t => {
  const dir = stage(t, { 'pack.bicep': 'recipe-packs/azure-aca/azure-aca.bicep' });
  const recipes = params => snapshot(dir, 'pack.bicep', params).predictedResources[0].properties.properties.recipes;
  assert.deepEqual(recipes({ acaEnvironmentId }), {
    [containerType]: {
      kind: 'bicep',
      source: 'ghcr.io/radius-project/azure-aca-recipes/containers:latest',
      parameters: { acaEnvironmentId, acaLocation: '' },
    },
    'Radius.Compute/routes': {
      kind: 'bicep',
      source: 'ghcr.io/radius-project/azure-aca-recipes/routes:latest',
      parameters: { acaEnvironmentId, allowHttpRoutes: false },
    },
  });
  const enabled = recipes({ acaEnvironmentId, acaLocation: 'westus3', allowHttpRoutes: true });
  assert.equal(enabled['Radius.Compute/routes'].parameters.allowHttpRoutes, true);
  assert.equal(enabled[containerType].parameters.acaLocation, 'westus3');
});

test('the ACA test apps compile with the checkout schemas', t => {
  const resources = template => Object.values(template.resources).filter(r => r.type?.startsWith(`${containerType}@`));
  const app = compileApp(t, 'Compute/containers/test/azure-aca/app.bicep', { containers: 'Compute/containers/containers.yaml' });
  assert.equal(resources(app).length, 2);
  assert.ok(app.parameters.webImage && app.parameters.webWorkingDir && app.parameters.applicationName);
  const voting = compileApp(t, 'Compute/containers/test/azure-aca/voting.bicep', { containers: 'Compute/containers/containers.yaml', routes: 'Compute/routes/routes.yaml' });
  assert.equal(resources(voting).length, 1);
  assert.equal(voting.parameters.postgresPassword.type, 'securestring');
});
