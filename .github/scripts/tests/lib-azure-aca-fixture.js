// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

// Shared fixture for the offline Azure Container Apps Recipe tests. It copies
// checked-in Bicep into a temporary directory and evaluates it with
// `bicep snapshot`, which needs no Azure subscription.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const root = path.resolve(__dirname, '../../..');
const bicep = process.env.BICEP_CLI || path.join(os.homedir(), '.rad/bin', process.platform === 'win32' ? 'bicep.exe' : 'bicep');
const subscription = '00000000-0000-0000-0000-000000000001';
const group = 'test-rg';
const location = 'eastus2';
const scope = `/subscriptions/${subscription}/resourceGroups/${group}`;
const acaEnvironmentId = `${scope}/providers/Microsoft.App/managedEnvironments/aca-test-env`;
const radiusGroup = '/planes/radius/local/resourceGroups/test';
const applicationId = `${radiusGroup}/providers/Radius.Core/applications/app`;
const environmentId = `${radiusGroup}/providers/Radius.Core/environments/env`;
const radiusConfig = {
  experimentalFeaturesEnabled: { ociEnabled: true },
  extensions: { radius: 'br:ghcr.io/radius-project/bicep-types-radius:edge' },
};

function run(command, args, options = {}) {
  const result = spawnSync(command, args, { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024, ...options });
  if (result.status !== 0) {
    const error = new Error(`${command} ${args.join(' ')} failed:\n${result.error || ''}${result.stdout}\n${result.stderr}`);
    error.stderr = `${result.error || ''}${result.stderr}`;
    throw error;
  }
  return result.stdout;
}

// Copies files ({ target: repo-relative source }) into a new directory that the test removes.
function stage(t, files, config = radiusConfig) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-aca-'));
  t.after(() => fs.rmSync(dir, { force: true, recursive: true }));
  for (const [target, source] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(dir, target)), { recursive: true });
    // Snapshots omit secure inputs, so drop the decorator in this temporary copy only.
    fs.writeFileSync(path.join(dir, target),
      fs.readFileSync(path.join(root, source), 'utf8').replace(/^@secure\(\)\r?\n/m, ''));
  }
  fs.writeFileSync(path.join(dir, 'bicepconfig.json'), JSON.stringify(config));
  return dir;
}

// Evaluates a template with parameters. A fail() in the template throws an
// error whose message holds the template's error text.
function snapshot(dir, template, params) {
  fs.writeFileSync(path.join(dir, 'inputs.json'), JSON.stringify(params));
  fs.writeFileSync(path.join(dir, 'test.bicepparam'), `using './${template}'\n` +
    Object.keys(params).map(key => `param ${key} = loadJsonContent('./inputs.json', '$.${key}')\n`).join(''));
  fs.rmSync(path.join(dir, 'test.snapshot.json'), { force: true });
  try {
    run(bicep, ['snapshot', 'test.bicepparam', '--mode', 'Overwrite',
      '--subscription-id', subscription, '--resource-group', group, '--location', location], { cwd: dir });
  } catch (error) {
    const reason = /ExpressionException: (.*)/.exec(error.stderr ?? '') ??
      /is not valid: (.*?)\.? Please see/.exec(error.stderr ?? '');
    throw new Error(reason ? reason[1] : error.message);
  }
  const result = JSON.parse(fs.readFileSync(path.join(dir, 'test.snapshot.json'), 'utf8'));
  assert.deepEqual(result.diagnostics, []);
  return result;
}

// Compiles a test app against the checkout's schema for the given Resource Type YAML files.
function compileApp(t, app, schemas, assets = []) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-aca-app-'));
  t.after(() => fs.rmSync(dir, { force: true, recursive: true }));
  const extensions = { ...radiusConfig.extensions };
  for (const [alias, schema] of Object.entries(schemas)) {
    run(process.env.RAD_CLI || 'rad', ['bicep', 'publish-extension', '-f', path.join(root, schema),
      '--target', path.join(dir, `${alias}.tgz`)]);
    extensions[alias] = `./${alias}.tgz`;
  }
  fs.writeFileSync(path.join(dir, 'bicepconfig.json'), JSON.stringify({ ...radiusConfig, extensions }));
  for (const file of [app, ...assets]) {
    fs.mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
    fs.copyFileSync(path.join(root, file), path.join(dir, file));
  }
  return JSON.parse(run(bicep, ['build', app, '--stdout'], { cwd: dir }));
}

module.exports = {
  acaEnvironmentId, applicationId, compileApp, environmentId, location, radiusGroup, scope, snapshot, stage,
};
