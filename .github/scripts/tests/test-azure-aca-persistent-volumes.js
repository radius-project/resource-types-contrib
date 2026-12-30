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
const { acaEnvironmentId, compileApp, scope, snapshot, stage } = require('./lib-azure-aca-fixture');

const stageRecipe = t => stage(t, {
  'volume.bicep': 'Compute/persistentVolumes/recipes/azure-aca/bicep/azure-aca-persistentvolumes.bicep',
});
const render = (dir, properties, environment = acaEnvironmentId) => snapshot(dir, 'volume.bicep', {
  acaEnvironmentId: environment, acaLocation: 'westus3',
  context: { azure: { resourceNameHash: '1234567890abcdef' }, resource: { properties }, application: { name: 'app' } },
});

test('publishes the SMB share and binding without outputting its account key', t => {
  const result = render(stageRecipe(t), { sizeInGib: 8, allowedAccessModes: 'ReadWriteMany' });
  const [account, share, binding] = result.predictedResources;
  assert.equal(account.location, 'westus3');
  assert.equal(account.properties.allowBlobPublicAccess, false);
  assert.equal(share.properties.shareQuota, 8);
  assert.equal(share.properties.enabledProtocols, 'SMB');
  const { accountKey, ...azureFile } = binding.properties.azureFile;
  assert.deepEqual(azureFile, { accountName: account.name, shareName: 'data', accessMode: 'ReadWrite' });
  assert.match(accountKey, /listKeys/);
  assert.equal(binding.id, `${acaEnvironmentId}/storages/files-1234567890abcdef`);
  assert.deepEqual(result.outputs.result, {
    resources: [binding.id, share.id, account.id],
    values: { acaEnvironmentId, storageName: 'files-1234567890abcdef' },
  });
});

test('rejects unsupported access modes, nonpositive capacity, an out-of-group environment and pack overrides', t => {
  const dir = stageRecipe(t);
  for (const properties of [
    { sizeInGib: 0 },
    { sizeInGib: 1, allowedAccessModes: 'ReadWriteOnce' },
    { sizeInGib: 1, allowedAccessModes: 'ReadOnlyMany' },
  ]) {
    assert.throws(() => render(dir, properties), /positive sizeInGib and supports only ReadWriteMany/);
  }
  assert.throws(() => render(dir, { sizeInGib: 1 }, acaEnvironmentId.replace(scope, `${scope}-other`)),
    /managed environment in the Azure provider resource group/);
  assert.throws(() => render(dir, { sizeInGib: 1, recipe: { parameters: { ACAEnvironmentId: 'other', ACALocation: 'other' } } }),
    /cannot override Recipe Pack parameters: ACAEnvironmentId, ACALocation/);
});

test('the ACA persistent volume fixture requests the supported access mode', t => {
  const app = compileApp(t, 'Compute/persistentVolumes/test/azure-aca/app.bicep', {});
  const volume = Object.values(app.resources).find(r => r.type?.startsWith('Radius.Compute/persistentVolumes@'));
  assert.equal(volume.properties.properties.allowedAccessModes, 'ReadWriteMany');
});
