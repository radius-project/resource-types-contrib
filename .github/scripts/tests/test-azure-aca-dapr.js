// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

const assert = require('node:assert/strict');
const test = require('node:test');
const { acaEnvironmentId, applicationId, compileApp, environmentId, radiusGroup, scope, snapshot, stage } = require('./lib-azure-aca-fixture');

const identityId = `${scope}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/aca-test-dapr`;
const containerId = `${radiusGroup}/providers/Radius.Compute/containers/demo`;
const common = {
  'Dapr/aca-dapr.bicep': 'Dapr/aca-dapr.bicep',
  'Dapr/aca-redis.bicep': 'Dapr/aca-redis.bicep',
};
const redis = { redisId: `${scope}/providers/Microsoft.Cache/redisEnterprise/aca-test-redis` };
const fixtures = {
  stateStores: ['daprStateStore', 'state.redis', redis],
  configurationStores: ['daprConfigurationStore', 'configuration.redis', redis],
  secretStores: ['daprVault', 'secretstores.azure.keyvault', { vaultId: `${scope}/providers/Microsoft.KeyVault/vaults/aca-test-vault` }],
  pubSubBrokers: ['daprPubSub', 'pubsub.azure.servicebus.topics', {
    namespaceId: `${scope}/providers/Microsoft.ServiceBus/namespaces/aca-test-bus`,
    topic: 'aca-test-topic', publishers: ['demo'], subscriber: 'demo',
  }],
};

for (const [type, [parameter, componentType, service]] of Object.entries(fixtures)) {
  const resourceType = `Radius.Dapr/${type}`;
  const resourceId = `${radiusGroup}/providers/${resourceType}/example`;
  const recipe = `Dapr/${type}/recipes/azure-aca/bicep/azure-aca-dapr-${type.toLowerCase()}.bicep`;
  const binding = { resourceId, environmentId, applicationId, identityId, consumers: { demo: containerId }, ...service };
  const context = {
    azure: { resourceNameHash: '1234567890abcdef' },
    resource: { id: resourceId, type: resourceType, properties: { scopes: ['demo'] } },
    application: { id: applicationId },
    environment: { id: environmentId },
  };
  test(`${type} produces a scoped ACA component and deletes only that component`, t => {
    const dir = stage(t, { ...common, [recipe]: recipe });
    const result = snapshot(dir, recipe, { acaEnvironmentId, context, [parameter]: binding });
    const component = result.predictedResources.find(resource => resource.type === 'Microsoft.App/managedEnvironments/daprComponents');
    assert.ok(component, JSON.stringify(result.predictedResources));
    assert.equal(component.properties.componentType, componentType);
    assert.match(component.id, /\/daprComponents\/dapr-[a-z0-9]+$/);
    assert.equal(result.predictedResources.filter(resource => resource.type !== 'Microsoft.Resources/deployments').length, 1);
    const metadata = Object.fromEntries(component.properties.metadata.map(item => [item.name, item.value]));
    assert.ok(Object.hasOwn(metadata, 'azureClientId'));
    assert.ok(!component.properties.secrets);
    if (componentType.endsWith('.redis')) {
      assert.equal(metadata.enableTLS, 'true');
      assert.equal(metadata.useEntraID, 'true');
      assert.deepEqual(component.properties.scopes, ['demo']);
    } else if (type === 'pubSubBrokers') {
      assert.equal(metadata.disableEntityManagement, 'true');
      assert.equal(metadata.allowedTopics, 'aca-test-topic');
      assert.equal(metadata.protectedTopics, 'aca-test-topic');
      assert.equal(metadata.publishingScopes, 'demo=aca-test-topic');
      assert.equal(metadata.subscriptionScopes, 'demo=aca-test-topic');
    } else {
      assert.equal(metadata.vaultName, 'aca-test-vault');
      assert.deepEqual(component.properties.scopes, ['demo']);
    }
  });

  test(`${type} rejects unbound resources and overrides, mismatched scopes and unsupported component types`, t => {
    const dir = stage(t, { ...common, [recipe]: recipe });
    const deploy = (patch, approved = binding) => snapshot(dir, recipe, {
      acaEnvironmentId,
      context: { ...context, resource: { ...context.resource, properties: { scopes: ['demo'], ...patch } } },
      [parameter]: approved,
    });
    assert.throws(() => deploy({}, {}), /platform.*configure an ACA Dapr binding/);
    assert.throws(() => deploy({}, { ...binding, applicationId: `${applicationId}-other` }), /binding must match/);
    assert.throws(() => deploy({ scopes: ['other'] }), /scopes matching/);
    assert.throws(() => deploy({ recipe: { parameters: { [parameter]: {} } } }), /cannot override/);
    assert.throws(() => deploy({ componentType: 'other' }), /supports only/);
    assert.throws(() => deploy({ metadata: { insecure: { value: 'true' } } }), /does not support metadata/);
  });

  test(`the shared ${type} app uses the checkout's Dapr Resource Type extension`, t => {
    const template = compileApp(t, `Dapr/${type}/test/app.bicep`, {
      [type]: `Dapr/${type}/${type}.yaml`,
    }, ['Dapr/dapr-test-client.py', `Dapr/${type}/test/dapr-client.py`]);
    const resources = Object.values(template.resources);
    assert.equal(resources.find(resource => resource.type.startsWith(`${resourceType}@`))?.import, type);
    assert.ok(resources.some(resource => resource.type.startsWith('Radius.Compute/containers@')));
  });
}

test('only the approved consumer receives the component name and backing identity', t => {
  const consumerRecipe = 'Compute/containers/recipes/azure-aca/bicep/azure-aca-containers.bicep';
  const storeRecipe = 'Dapr/secretStores/recipes/azure-aca/bicep/azure-aca-dapr-secretstores.bicep';
  const dir = stage(t, { ...common, [consumerRecipe]: consumerRecipe, [storeRecipe]: storeRecipe });
  const type = 'Radius.Dapr/secretStores';
  const id = `${radiusGroup}/providers/${type}/example`;
  const owners = { application: { id: applicationId }, environment: { id: environmentId } };
  const daprVault = {
    resourceId: id, environmentId, applicationId, identityId,
    consumers: { demo: containerId }, ...fixtures.secretStores[2],
  };
  const store = snapshot(dir, storeRecipe, {
    acaEnvironmentId, daprVault,
    context: { ...owners, resource: { id, type, properties: { scopes: ['demo'] } } },
  }).predictedResources.find(resource => resource.type === 'Microsoft.App/managedEnvironments/daprComponents');
  const componentName = store.id.split('/').at(-1);
  const resolved = {
    id, type, properties: { status: { computedValues: { componentName } } },
  };
  const deploy = ({ name = 'demo', appId = 'demo', linked = resolved, overrides = {} } = {}) =>
    snapshot(dir, consumerRecipe, {
      acaEnvironmentId, daprVault,
      context: {
        ...owners, azure: { resourceNameHash: '1234567890abcdef' },
        resource: {
          id: `${radiusGroup}/providers/Radius.Compute/containers/${name}`, name,
          connections: linked ? { store: linked } : {},
          properties: {
            containers: { demo: { image: 'example.invalid/demo:v1' } },
            extensions: { daprSidecar: { appId } },
            connections: linked ? { store: { source: id } } : {},
            recipe: { parameters: overrides },
          },
        },
      },
    }).predictedResources[0];
  const consumer = deploy();
  assert.deepEqual(consumer.identity.userAssignedIdentities, { [identityId]: {} });
  assert.deepEqual(consumer.properties.template.containers[0].env, [{
    name: 'CONNECTION_STORE_COMPONENTNAME', value: componentName,
  }]);
  assert.throws(() => deploy({ name: 'other', linked: null }), /platform-approved app ID/);
  assert.throws(() => deploy({ linked: null }), /Connect exactly one platform-approved Dapr component/);
  assert.throws(() => deploy({ linked: { ...resolved, properties: {} } }), /missing or belongs to a different ACA environment/);
  for (const parameter of ['DaprStateStore', 'daprConfigurationStore', 'daprVault', 'daprPubSub']) {
    assert.throws(() => deploy({ overrides: { [parameter]: {} } }), /cannot override Recipe Pack parameters/, parameter);
  }
});
