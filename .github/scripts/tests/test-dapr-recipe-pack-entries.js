// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { test } = require('node:test');

const root = path.resolve(__dirname, '../../..');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8');
const entriesOf = pack => [...pack.matchAll(/^      '(Radius\.[^']+)': \{\r?\n([\s\S]*?)^      \}/gm)];
const daprTypes = ['stateStores', 'pubSubBrokers', 'secretStores', 'configurationStores'];

// Packs whose containers Recipe adds Dapr sidecars through the Kubernetes
// containers Recipe. Azure ACI containers do not support Dapr sidecars.
const daprPacks = [
  'recipe-packs/kubernetes/default.bicep',
  'recipe-packs/azure-aks/azure-aks.bicep',
  'recipe-packs/aws-eks/aws-eks.bicep',
];

for (const packPath of daprPacks) {
  test(`${packPath} registers each Dapr type once with its Kubernetes Recipe`, () => {
    const entries = entriesOf(read(packPath));
    for (const name of daprTypes) {
      const type = `Radius.Dapr/${name}`;
      const matches = entries.filter(entry => entry[1] === type);
      assert.equal(matches.length, 1, `${packPath} must register ${type} once`);
      const body = matches[0][2];
      assert.match(body, /kind: 'bicep'/);
      assert.ok(body.includes(`source: 'ghcr.io/radius-project/kube-recipes/dapr${name.toLowerCase()}:latest'`),
        `${packPath} must use the published Kubernetes Recipe for ${type}`);
      assert.doesNotMatch(body, /parameters:/, `${type} Recipes take no pack parameters`);
    }
  });
}

test('azure-aci pack does not register Dapr types', () => {
  const entries = entriesOf(read('recipe-packs/azure-aci/azure-aci.bicep'));
  assert.deepEqual(entries.filter(entry => entry[1].startsWith('Radius.Dapr/')), []);
});
