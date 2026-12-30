// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

const assert = require('node:assert/strict');
const test = require('node:test');
const { compileApp, location, snapshot, stage } = require('./lib-azure-aca-fixture');

const data = { username: { value: 'sample-user' }, password: { value: 'sample-password' } };
const render = (dir, properties, acaLocation) => snapshot(dir, 'secrets.bicep', {
  context: { azure: { resourceNameHash: '1234567890abcdef' }, resource: { properties }, application: { name: 'app' } },
  ...(acaLocation === undefined ? {} : { acaLocation }),
});
const stageRecipe = t =>
  stage(t, { 'secrets.bicep': 'Security/secrets/recipes/azure-aca/bicep/azure-aca-secrets.bicep' });

test('one RBAC vault, one scoped reader and stable Key Vault secret names', t => {
  const dir = stageRecipe(t);
  const { predictedResources: resources, outputs } = render(dir, { data });
  const vault = resources.find(r => r.type === 'Microsoft.KeyVault/vaults');
  const reader = resources.find(r => r.type === 'Microsoft.ManagedIdentity/userAssignedIdentities');
  const role = resources.find(r => r.type === 'Microsoft.Authorization/roleAssignments');
  const entries = resources.filter(r => r.type === 'Microsoft.KeyVault/vaults/secrets');
  assert.equal(vault.location, location);
  assert.equal(vault.properties.enableRbacAuthorization, true);
  assert.equal(vault.properties.enableSoftDelete, true);
  assert.ok(role.id.startsWith(`${vault.id}/providers/Microsoft.Authorization/roleAssignments/`));
  assert.match(role.properties.roleDefinitionId, /4633458b-17de-408a-b874-0445c86b69e6$/);
  assert.match(role.properties.principalId, new RegExp(reader.name));
  assert.deepEqual(entries.map(r => r.properties.value).sort(), ['sample-password', 'sample-user']);
  const result = JSON.stringify(outputs.result);
  assert.match(result, /keyVaultUrls/);
  assert.match(result, /userAssignedIdentityId/);
  assert.doesNotMatch(result, /sample-password|sample-user/);
  for (const entry of entries) {
    assert.ok(result.includes(entry.name.split('/').pop()));
  }
  const previous = { computedValues: { keyVaultUrls: Object.fromEntries(
    Object.keys(data).map(key => [key, 'https://test-vault.vault.azure.net/secrets/existing']),
  ) } };
  const grown = render(dir, {
    status: previous, data: { ...data, aaa: { value: 'new-key' }, password: { value: 'rotated' } },
  });
  const grownEntries = grown.predictedResources.filter(r => r.type === 'Microsoft.KeyVault/vaults/secrets');
  for (const entry of entries) {
    assert.ok(grownEntries.some(r => r.id === entry.id));
  }
  assert.equal(grownEntries.length, 3);
  assert.throws(() => render(dir, { status: previous, data: { password: data.password, user: data.username } }),
    /Removing or renaming Key Vault keys/);
});

test('rejects empty or non-string secrets and overriding the pack location', t => {
  const dir = stageRecipe(t);
  for (const [properties, reason] of [
    [{ kind: 'certificate-pem', data }, /generic secret/],
    [{ data: {} }, /nonempty data keys/],
    [{ data: { empty: { value: '' } } }, /nonempty string secret/],
    [{ data: { binary: { value: 'dGVzdA==', encoding: 'base64' } } }, /not base64/],
    [{ data, recipe: { parameters: { ACAlocation: 'westus3' } } }, /cannot override Recipe Pack parameters/],
  ]) {
    assert.throws(() => render(dir, properties), reason);
  }
});

test('the ACA test harness can use the unmodified shared secrets app', t => {
  const app = compileApp(t, 'Security/secrets/test/app.bicep', {});
  assert.equal(app.parameters.password.type.toLowerCase(), 'securestring');
  assert.ok(Object.values(app.resources).some(r => r.type?.startsWith('Radius.Security/secrets@')));
});
