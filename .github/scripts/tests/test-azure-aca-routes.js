// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

// Offline checks for the Azure Container Apps routes Recipe and its test app.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');
const {
  acaEnvironmentId, applicationId, compileApp, environmentId, radiusGroup, scope, snapshot, stage,
} = require('./lib-azure-aca-fixture');

const routeType = 'Radius.Compute/routes';
const container = name => `${radiusGroup}/providers/Radius.Compute/containers/${name}`;
const to = (name, containerName = 'web', containerPort = 80) => ({ resourceId: container(name), containerName, containerPort });
const rule = (paths, destination) => ({ matches: paths.map(httpPath => ({ httpPath })), destinationContainer: destination });

function recipe(t) {
  return stage(t, { 'recipe.bicep': 'Compute/routes/recipes/azure-aca/bicep/azure-aca-routes.bicep' });
}

const deploy = (dir, properties, { allowHttpRoutes = true, environment = acaEnvironmentId } = {}) =>
  snapshot(dir, 'recipe.bicep', {
    acaEnvironmentId: environment,
    allowHttpRoutes,
    context: {
      azure: { resourceNameHash: '1234567890abcdef' },
      application: { id: applicationId, name: 'app' },
      environment: { id: environmentId, name: 'env' },
      resource: { id: `${radiusGroup}/providers/${routeType}/web`, name: 'web', type: routeType, properties },
    },
  });

test('one route owns one environment route config with literal paths, longest first', t => {
  const result = deploy(recipe(t), {
    kind: 'HTTP',
    rules: [
      rule(['/'], to('a')),
      rule(['/b/', '/api'], to('b')),
      rule(['/api/v1'], to('a')),
      rule(['/c'], to('b')),
    ],
  });
  assert.equal(result.predictedResources.length, 1);
  const [route] = result.predictedResources;
  assert.equal(route.type, 'Microsoft.App/managedEnvironments/httpRouteConfigs');
  assert.equal(route.id, `${acaEnvironmentId}/httpRouteConfigs/route-1234567890abcdef`);
  // Equal lengths keep their declared order; a trailing slash is dropped; / matches every path.
  assert.deepEqual(route.properties.rules.map(r => r.routes[0].match), [
    { pathSeparatedPrefix: '/api/v1', caseSensitive: true },
    { pathSeparatedPrefix: '/api', caseSensitive: true },
    { pathSeparatedPrefix: '/b', caseSensitive: true },
    { pathSeparatedPrefix: '/c', caseSensitive: true },
    { prefix: '/' },
  ]);
  assert.match(result.outputs.result, /'resources', createArray\('[^']*\/httpRouteConfigs\/route-1234567890abcdef'\)/);
  assert.match(result.outputs.result, /'listener', createObject\('hostname', reference\('[^']*route-1234567890abcdef', '[^']*'\)\.fqdn, 'port', 443, 'protocol', 'HTTPS'\)/);
});

test('rejects routes Azure Container Apps cannot serve, and routes when disabled', t => {
  const dir = recipe(t);
  const valid = { kind: 'HTTP', rules: [rule(['/'], to('a'))] };
  assert.throws(() => deploy(dir, valid, { allowHttpRoutes: false }), /HTTP routes are disabled.*allowHttpRoutes/);
  // The override check runs first, so an app can't turn routes on for itself.
  assert.throws(() => deploy(dir, { ...valid, recipe: { parameters: { AllowHttpRoutes: true } } }, { allowHttpRoutes: false }),
    /cannot override Recipe Pack parameters: AllowHttpRoutes\./);
  assert.throws(() => deploy(dir, { ...valid, recipe: { parameters: { acaEnvironmentId: 'other' } } }),
    /cannot override Recipe Pack parameters: acaEnvironmentId\./);
  for (const [properties, reason] of [
    [{ ...valid, kind: 'TCP' }, /kind HTTP with at least one rule and no hostnames/],
    [{ ...valid, hostnames: ['example.com'] }, /no hostnames/],
    [{ kind: 'HTTP', rules: [] }, /at least one rule/],
    [{ kind: 'HTTP', rules: [{ matches: [], destinationContainer: to('a') }] }, /rules\[0\] requires matches/],
    [{ kind: 'HTTP', rules: [{ matches: [{ httpPath: '/', httpMethod: 'GET' }], destinationContainer: to('a') }] }, /header, method or query/],
    [{ kind: 'HTTP', rules: [{ matches: [{ httpPath: '/', httpHeaders: [{ name: 'x', value: 'y' }] }], destinationContainer: to('a') }] }, /header, method or query/],
    [{ kind: 'HTTP', rules: [rule(['/api/*'], to('a'))] }, /absolute, literal HTTP path/],
    [{ kind: 'HTTP', rules: [rule(['api'], to('a'))] }, /absolute, literal HTTP path/],
    [{ kind: 'HTTP', rules: [rule(['/b'], to('a')), rule(['/b/'], to('b'))] }, /same path more than once/],
  ]) {
    assert.throws(() => deploy(dir, properties), reason, JSON.stringify(properties));
  }
  assert.throws(() => deploy(dir, valid, { environment: acaEnvironmentId.replace('/ns-aca-rg/', '/another-rg/') }),
    /managed environment in the Azure provider resource group/);
});

test('validates each destination container before routing to it', t => {
  const dir = stage(t, { 'recipe.bicep': 'Compute/routes/recipes/azure-aca/bicep/azure-aca-routes.bicep' });
  fs.writeFileSync(path.join(dir, 'destination.bicep'), `import { resolveApp } from 'recipe.bicep'
param dest object
param id string
param target object
param domain string
output app string = resolveApp(dest, id, target, '${applicationId}', '${environmentId}', domain, 'Route web rules[0]')
`);
  const domain = 'blue-1.eastus2.azurecontainerapps.io';
  const target = {
    application: applicationId,
    environment: environmentId,
    containers: { web: { image: 'x', ports: { http: { containerPort: 80 } } }, sidecar: { image: 'y' } },
    hosts: { web: `ca-1234.internal.${domain}` },
  };
  const resolve = (overrides = {}, dest = to('a')) =>
    snapshot(dir, 'destination.bicep', { dest, id: container('a'), target: { ...target, ...overrides }, domain }).outputs.app;
  assert.equal(resolve(), 'ca-1234');
  for (const [overrides, dest, reason] of [
    [{}, to('a', 'web', 8080), /must name the destination's container and its one port/],
    [{}, to('a', 'sidecar'), /must name the destination's container and its one port/],
    [{}, to('other'), /same Radius resource group, application and environment/],
    [{ application: applicationId.replace('/app', '/other') }, to('a'), /same Radius resource group, application and environment/],
    [{ environment: environmentId.replace('/env', '/other') }, to('a'), /same Radius resource group, application and environment/],
    [{ hosts: { web: `ca-1234.${domain}` } }, to('a'), /internal ingress in the configured Container Apps environment/],
    [{ hosts: { web: 'ca-1234.internal.other.eastus2.azurecontainerapps.io' } }, to('a'), /internal ingress/],
    [{ hosts: {} }, to('a'), /internal ingress/],
  ]) {
    assert.throws(() => resolve(overrides, dest), reason, JSON.stringify({ overrides, dest }));
  }
});

test('the ACA routes test app compiles with the checkout schemas', t => {
  const app = compileApp(t, 'Compute/routes/test/azure-aca/app.bicep', { containers: 'Compute/containers/containers.yaml', routes: 'Compute/routes/routes.yaml' });
  const route = Object.values(app.resources).find(r => r.type?.startsWith(`${routeType}@`));
  assert.ok(route, 'the test app must declare a route');
  assert.ok(app.parameters.routeToC && app.parameters.applicationName);
});
