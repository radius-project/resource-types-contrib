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
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { test } = require('node:test');

const root = path.resolve(__dirname, '../../..');
const packFile = path.join(root, 'recipe-packs/kubernetes-terraform/kubernetes-terraform.bicep');
const bicep = process.env.BICEP_CLI || path.join(os.homedir(), '.rad', 'bin',
  process.platform === 'win32' ? 'bicep.exe' : 'bicep');
const run = (args) => {
  const result = spawnSync(bicep, args, { encoding: 'utf8' });
  assert.equal(result.status, 0, `${result.error || ''}\n${result.stdout}\n${result.stderr}`);
  return result.stdout;
};

test('Terraform alternative compiles to only the seventeen pinned Kubernetes entries', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-tf-pack-'));
  try {
    fs.copyFileSync(packFile, path.join(dir, 'pack.bicep'));
    fs.writeFileSync(path.join(dir, 'bicepconfig.json'), JSON.stringify({
      experimentalFeaturesEnabled: { ociEnabled: true },
      extensions: { radius: 'br:ghcr.io/radius-project/bicep-types-radius:edge' },
    }));
    const template = JSON.parse(run(['build', path.join(dir, 'pack.bicep'), '--stdout']));
    const resources = Object.values(template.resources);
    assert.equal(resources.length, 1, 'pack must not create an Environment or application resources');
    const pack = resources[0];
    assert.equal(pack.type, 'Radius.Core/recipePacks@2025-08-01-preview');
    assert.equal(pack.properties.name, 'kubernetes-terraform');
    const entries = pack.properties.properties.recipes;
    const types = [
      'Compute/containers', 'Compute/containerImages', 'Compute/persistentVolumes', 'Compute/routes',
      'Security/secrets', 'Data/mySqlDatabases', 'Data/mongoDatabases', 'Data/postgreSqlDatabases',
      'Data/redisCaches', 'Data/sqlServerDatabases', 'Messaging/kafka', 'Messaging/rabbitMQ',
      'Storage/objectStorage', 'Dapr/stateStores', 'Dapr/pubSubBrokers', 'Dapr/secretStores',
      'Dapr/configurationStores',
    ].map(type => `Radius.${type}`).sort();
    assert.deepEqual(Object.keys(entries).sort(), types);
    for (const [type, entry] of Object.entries(entries)) {
      assert.equal(entry.kind, 'terraform', type);
      assert.equal(entry.plainHttp, undefined, 'Git sources must use HTTPS');
      const source = /^git::https:\/\/github\.com\/radius-project\/resource-types-contrib\.git\/\/([^?]+)\?ref=([a-f0-9]{40})$/.exec(entry.source);
      assert.ok(source, `${type} must use a full-commit-pinned public module`);
      assert.equal(source[1], `${type.slice('Radius.'.length)}/recipes/kubernetes/terraform`);
      assert.equal(entry.outputs, undefined, 'authored Recipes supply their own output contract');
    }
    assert.equal(template.parameters.containerImagesRegistry.defaultValue, undefined);
    assert.equal(template.parameters.sqlServerAcceptEula.defaultValue, '');
    assert.deepEqual(template.parameters.sqlServerAcceptEula.allowedValues, ['', 'Y']);
    assert.deepEqual(entries['Radius.Compute/routes'].parameters, {
      gateway_name: "[parameters('routesGatewayName')]",
      gateway_namespace: "[parameters('routesGatewayNamespace')]",
    });

    assert.deepEqual(entries['Radius.Compute/containerImages'].parameters, {
      registry: "[parameters('containerImagesRegistry')]",
      registrySecretName: "[parameters('containerImagesRegistrySecretName')]",
    });
    // Both branches must omit absent inputs, not pass an empty credential name
    // or an empty SQL consent value to the modules.
    assert.equal(entries['Radius.Data/sqlServerDatabases'].parameters,
      "[if(equals(parameters('sqlServerAcceptEula'), 'Y'), createObject('sqlServerAcceptEula', parameters('sqlServerAcceptEula')), createObject())]");
    assert.equal(entries['Radius.Data/mongoDatabases'].parameters,
      "[if(equals(parameters('mongoCredentialsSecretName'), ''), createObject(), createObject('mongoCredentialsSecretName', parameters('mongoCredentialsSecretName')))]");
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('all pinned Git modules download and validate without a plan, apply, or SQL consent', {
  skip: process.env.RTC_VERIFY_TERRAFORM_SOURCES !== '1',
  timeout: 600000,
}, () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-tf-sources-'));
  try {
    const sources = [...fs.readFileSync(packFile, 'utf8').matchAll(/source: '(git::[^']+)'/g)]
      .map(match => match[1]);
    assert.equal(sources.length, 17);
    const modules = Object.fromEntries(sources.map((source, index) => {
      const inputs = { source, context: '${var.context}' };
      if (source.includes('//Compute/containerImages/')) inputs.registry = 'example.invalid/fixture';
      if (source.includes('//Data/sqlServerDatabases/')) {
        inputs.sqlServerAcceptEula = '${var.operator_sql_consent}';
      }
      return [`recipe${index}`, inputs];
    }));
    fs.writeFileSync(path.join(dir, 'main.tf.json'), JSON.stringify({
      variable: {
        context: { type: 'any' },
        operator_sql_consent: { type: 'string' },
      },
      module: modules,
    }));
    for (const command of [
      ['get', '-no-color'],
      ['init', '-backend=false', '-input=false', '-no-color'],
      ['validate', '-no-color'],
    ]) {
      const result = spawnSync('terraform', [`-chdir=${dir}`, ...command], {
        encoding: 'utf8', timeout: 180000, maxBuffer: 8 * 1024 * 1024,
      });
      assert.equal(result.status, 0,
        `terraform ${command[0]}: ${result.error || ''}\n${result.stdout}\n${result.stderr}`);
      for (const warning of new Set(result.stdout.match(/^Warning: .+$/gm))) {
        console.log(warning);
      }
    }
    const downloaded = JSON.parse(fs.readFileSync(
      path.join(dir, '.terraform/modules/modules.json'), 'utf8')).Modules;
    for (const [key, inputs] of Object.entries(modules)) {
      const entry = downloaded.find(item => item.Key === key);
      assert.equal(entry?.Source, inputs.source);
      assert.ok(fs.existsSync(path.resolve(dir, entry.Dir, 'main.tf')));
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
