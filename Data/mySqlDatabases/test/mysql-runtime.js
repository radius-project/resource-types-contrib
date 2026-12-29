// Copyright 2026 The Radius Authors.
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
// Unless required by applicable law or agreed to in writing, software distributed
// under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.

const assert = require('node:assert/strict');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { setTimeout } = require('node:timers/promises');

module.exports = async function checkRuntime({ image, args, env, readiness, database }) {
  const docker = (args, options = {}) => {
    const result = spawnSync('docker', args, { encoding: 'utf8', timeout: 30000, ...options });
    if (result.error) throw result.error;
    return result;
  };
  const transport = fs.readFileSync(path.join(__dirname, 'verify-transport.sh'), 'utf8');
  for (const replacement of [false, true]) {
    const name = `rtc-mysql-${randomUUID()}`;
    const credentials = { ...env };
    if (replacement) {
      credentials.MYSQL_USER = 'updated';
      credentials.MYSQL_PASSWORD = 'updated-fixture-only';
    }
    // Kubelet unescapes $$ in env.value before starting the process.
    credentials.MYSQL_DATABASE = credentials.MYSQL_DATABASE.replaceAll('$$', '$');
    let started = false;
    try {
      const start = docker(['run', '-d', '--name', name, '--label', 'rtc-test=mysql-review',
        ...(image === 'mysql:5.7' ? ['--platform', 'linux/amd64'] : []),
        ...Object.keys(credentials).flatMap(key => ['--env', key]), image, ...args],
      { env: { ...process.env, ...credentials } });
      assert.equal(start.status, 0, start.stderr);
      started = true;
      assert.notEqual(docker(['exec', name, ...readiness]).status, 0,
        'An uninitialized server must not pass the account/database readiness query');
      const deadline = Date.now() + 300000;
      let ready = false;
      while (Date.now() < deadline) {
        if (docker(['exec', name, ...readiness]).status === 0) {
          ready = true;
          break;
        }
        assert.equal(docker(['inspect', '--format', '{{.State.Running}}', name]).stdout.trim(), 'true',
          'MySQL exited during initialization');
        await setTimeout(1000);
      }
      assert.ok(ready, 'MySQL did not pass readiness before the deadline');
      assert.notEqual(docker(['exec', '-e', 'MYSQL_PASSWORD=wrong-fixture', name, ...readiness]).status, 0,
        'The readiness query must reject a stale password');
      const query = docker(['exec', name, '/bin/sh', '-ec',
        'MYSQL_PWD="$MYSQL_PASSWORD" mysql --protocol=TCP --host=127.0.0.1 --user="$MYSQL_USER" --database="$MYSQL_DATABASE" --ssl-mode=REQUIRED --batch --skip-column-names --execute="SELECT DATABASE()"']);
      assert.equal(query.status, 0, query.stderr);
      assert.equal(query.stdout.trim(), database);
      const policy = args.includes('--require-secure-transport=OFF') ? 'optional' : 'required';
      const verify = expected => docker(['exec', '-i', '-e', `MYSQL_TLS=${expected}`,
        '-e', 'MYSQL_HOST=127.0.0.1', '-e', 'MYSQL_PORT=3306', '-e', `MYSQL_DB=${database}`,
        name, 'sh', '-s'], { input: transport });
      assert.equal(verify(policy).status, 0, 'The matching server transport policy must pass');
      assert.notEqual(verify(policy === 'required' ? 'optional' : 'required').status, 0,
        'A wrong server setting must fail even when the client can connect');
      const plaintext = docker(['exec', name, '/bin/sh', '-ec',
        'MYSQL_PWD="$MYSQL_PASSWORD" mysql --protocol=TCP --host=127.0.0.1 --user="$MYSQL_USER" --database="$MYSQL_DATABASE" --ssl-mode=DISABLED --execute="SELECT 1"']);
      assert.equal(plaintext.status === 0, policy === 'optional', 'Enforce the plaintext transport policy');
      const logs = docker(['logs', name]);
      assert.equal(logs.status, 0, logs.stderr);
      const transcript = logs.stdout + logs.stderr;
      for (const secret of [credentials.MYSQL_ROOT_PASSWORD, credentials.MYSQL_PASSWORD]) {
        assert.equal(transcript.includes(secret), false, 'Startup logs must not contain credentials');
      }
    } finally {
      if (started) {
        const cleanup = docker(['rm', '-f', '-v', name]);
        assert.equal(cleanup.status, 0, cleanup.stderr);
      }
    }
  }
};
