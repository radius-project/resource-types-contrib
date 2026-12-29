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

test('credential updates replace MySQL; invalid inputs cannot plan replacement', async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-mysql-tf-'));
  try {
    fs.cpSync(path.resolve(__dirname, '../recipes/kubernetes/terraform'), dir, {
      recursive: true,
      filter: file => !['.terraform', '.terraform.lock.hcl'].includes(path.basename(file)),
    });

    const run = (args, expected = 0) => {
      const result = spawnSync(process.env.TERRAFORM_CLI || 'terraform', args, {
        cwd: dir, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024,
      });
      if (result.error) throw result.error;
      const output = args.includes('-json')
        ? result.stdout.trim().split(/\r?\n/).map(line => JSON.parse(line))
          .filter(event => event.type === 'diagnostic' || event.type === 'test_summary')
          .map(event => JSON.stringify(event)).join('\n')
        : result.stdout;
      assert.equal(result.status, expected, `${output || ''}\n${result.stderr || ''}`);
      return result.stdout;
    };
    run(['init', '-backend=false', '-input=false', '-no-color']);
    run(['fmt', '-check', '-recursive']);
    run(['validate', '-no-color']);
    const context = {
      runtime: { kubernetes: { namespace: 'mysql-fixture' } },
      resource: {
        id: '/planes/radius/local/resourceGroups/test/providers/Radius.Data/mySqlDatabases/mysql',
        name: 'mysql', type: 'Radius.Data/mySqlDatabases',
        properties: { username: 'fixture', password: 'fixture-only' },
      },
    };
    const variables = path.join(dir, 'context.tfvars.json');
    fs.writeFileSync(variables, JSON.stringify({ context }));
    // Apply only the built-in credential tracker; no Kubernetes API is contacted.
    run(['apply', '-target=terraform_data.credentials', '-auto-approve', '-input=false', '-no-color', `-var-file=${variables}`]);
    context.resource.properties.password = null;
    fs.writeFileSync(variables, JSON.stringify({ context }));
    assert.match(run(['destroy', '-auto-approve', '-input=false', '-no-color', `-var-file=${variables}`]),
      /1 destroyed/, 'A redacted password must not block deletion of the saved credential tracker');
    const events = run(['test', '-json', '-verbose']).trim().split(/\r?\n/).map(line => JSON.parse(line));
    for (const name of ['updated_credentials', 'updated_password', 'updated_username', 'unchanged_credentials']) {
      const plan = events.find(event => event.type === 'test_plan' && event['@testrun'] === name)?.test_plan;
      assert.ok(plan, `Missing plan for ${name}`);
      const change = address => plan.resource_changes.find(resource => resource.address === address).change;
      assert.deepEqual(change('kubernetes_deployment_v1.mysql').actions,
        name === 'unchanged_credentials' ? ['no-op'] : ['delete', 'create'], name);
      assert.deepEqual(change('kubernetes_secret_v1.mysql').actions,
        name === 'unchanged_credentials' ? ['no-op'] : ['update'], name);
      assert.deepEqual(change('kubernetes_service_v1.mysql').actions, ['no-op'], name);
      const trigger = change('terraform_data.credentials');
      assert.equal(trigger.after_sensitive.triggers_replace.password, true);
      assert.equal(trigger.after_sensitive.triggers_replace.username, true);
    }
    for (const name of ['reject_root_update', 'reject_empty_username_update', 'reject_empty_password_update', 'reject_null_password_update']) {
      assert.equal(events.find(event => event.type === 'test_run' && event['@testrun'] === name && event.test_run.progress === 'complete')?.test_run.status, 'pass', name);
      assert.ok(events.some(event => event.type === 'diagnostic' && event['@testrun'] === name &&
        event.diagnostic.summary === 'Resource precondition failed'),
      'Invalid credentials must fail the plan rather than reach apply');
    }
    for (const event of events.filter(event => event.type === 'diagnostic')) {
      assert.equal(JSON.stringify(event).includes('fixture-only'), false, 'Do not expose password values in errors');
    }
    if (process.env.MYSQL_RUNTIME_TEST === '1') {
      const plan = events.find(event => event.type === 'test_plan' && event['@testrun'] === 'literal_database_name').test_plan;
      const value = address => plan.resource_changes.find(resource => resource.address === address).change.after;
      const container = value('kubernetes_deployment_v1.mysql').spec[0].template[0].spec[0].container[0];
      const secret = value('kubernetes_secret_v1.mysql').data;
      await require('./mysql-runtime')({
        image: container.image, args: container.args, database: 'app$$db',
        readiness: container.readiness_probe[0].exec[0].command,
        env: Object.fromEntries(container.env.map(entry => [
          entry.name, entry.value_from.length ? secret[entry.value_from[0].secret_key_ref[0].key] : entry.value,
        ])),
      });
    }
    const file = path.join(dir, 'main.tf');
    const source = fs.readFileSync(file, 'utf8');
    for (const name of ['MYSQL_USER', 'MYSQL_PASSWORD']) {
      const nameIndex = source.indexOf(`name = "${name}"`);
      const start = source.lastIndexOf('          env {', nameIndex);
      let end = source.indexOf('{', start) + 1;
      let depth = 1;
      for (; depth > 0; end++) {
        if (source[end] === '{') depth++;
        if (source[end] === '}') depth--;
      }
      fs.writeFileSync(file, source.slice(0, start) + source.slice(end));
      const mutation = run(['test', '-json'], 1).trim().split(/\r?\n/).map(line => JSON.parse(line));
      assert.equal(mutation.find(event => event.type === 'test_run' && event['@testrun'] === 'defaults_and_contract' && event.test_run.progress === 'complete')?.test_run.status,
        'fail', `Removing ${name} must fail defaults_and_contract`);
    }
  } finally {
    await fs.promises.rm(dir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
  }
});

test('a missing Terraform executable reports ENOENT, not a TypeError', () => {
  const env = { ...process.env, TERRAFORM_CLI: path.join(os.tmpdir(), 'rtc-missing-terraform-executable') };
  delete env.NODE_TEST_CONTEXT;
  const result = spawnSync(process.execPath, ['--test', '--test-name-pattern=^credential updates', __filename], {
    encoding: 'utf8',
    env,
  });
  if (result.error) throw result.error;
  assert.notEqual(result.status, 0, result.stdout + result.stderr);
  assert.match(result.stdout + result.stderr, /ENOENT/);
  assert.doesNotMatch(result.stdout + result.stderr, /TypeError/);
});
