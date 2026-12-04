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
const { createHash } = require('node:crypto');

const root = path.resolve(__dirname, '../../..');
const recipes = path.join(root, 'Messaging/kafka/recipes/kubernetes');
const bicep = process.env.BICEP_CLI || path.join(os.homedir(), '.rad/bin', process.platform === 'win32' ? 'bicep.exe' : 'bicep');
const run = (command, args, options = {}) => {
  const result = spawnSync(command, args, { encoding: 'utf8', ...options });
  assert.equal(result.status, 0, `${result.error || ''}\n${result.stdout}\n${result.stderr}`);
  return result.stdout;
};

function expectedName(id) {
  const namespace = Buffer.from('11fb06fb712d4ddd98c7e71bbd588830', 'hex');
  const hash = createHash('sha1').update(namespace).update(id.toLowerCase()).digest();
  hash[6] = (hash[6] & 0x0f) | 0x50;
  hash[8] = (hash[8] & 0x3f) | 0x80;
  return `kafka-${hash.subarray(0, 16).toString('hex')}`;
}

test('Bicep snapshots preserve persistence, topic startup and advertised endpoints', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-kafka-bicep-'));
  try {
    for (const file of ['kubernetes-kafka.bicep', 'create-topic.sh', 'check-topic.sh']) {
      fs.copyFileSync(path.join(recipes, 'bicep', file), path.join(dir, file));
    }
    run(bicep, ['build', path.join(dir, 'kubernetes-kafka.bicep'), '--outfile', path.join(dir, 'recipe.json')]);
    const template = JSON.parse(fs.readFileSync(path.join(dir, 'recipe.json'), 'utf8'));
    assert.deepEqual(Object.keys(template.outputs.result.value.values), ['host']);
    assert.deepEqual(Object.keys(template.outputs.result.value.secrets), ['connectionString']);
    assert.equal(template.outputs.result.value.resources.length, 3);
    const baseId = '/planes/radius/local/resourceGroups/test/providers/Radius.Messaging/kafka/broker';
    const longName = 'b'.repeat(100);
    const cases = [
      { topic: '', expected: 'events', id: baseId, name: 'broker' },
      { topic: 'topic: null', expected: 'events', id: baseId, name: 'broker' },
      { topic: "topic: 'order.events-1'", expected: 'order.events-1', id: baseId, name: 'broker' },
      { topic: '', expected: 'events', id: baseId.replace('/test/', '/other/'), name: 'broker' },
      { topic: '', expected: 'events', id: baseId.replace('/broker', `/${longName}`), name: longName },
      { topic: '', expected: 'events', id: baseId.toUpperCase(), name: 'BROKER' },
      { topic: "topic: '__orders'", expected: '__orders', id: baseId, name: 'broker' },
      { topic: `topic: '${'a'.repeat(249)}'`, expected: 'a'.repeat(249), id: baseId, name: 'broker' }
    ];
    const identities = [];
    for (const { topic, expected, id, name } of cases) {
      fs.writeFileSync(path.join(dir, 'test.bicepparam'), `using './kubernetes-kafka.bicep'
param context = {
  runtime: { kubernetes: { namespace: 'kafka-test' } }
  resource: {
    id: '${id}'
    name: '${name}'
    type: 'Radius.Messaging/kafka'
    properties: { ${topic} }
  }
}
`);
      run(bicep, ['snapshot', path.join(dir, 'test.bicepparam'), '--mode', 'Overwrite',
        '--subscription-id', '00000000-0000-0000-0000-000000000000', '--resource-group', 'test', '--location', 'westus3']);
      const resources = JSON.parse(fs.readFileSync(path.join(dir, 'test.snapshot.json'), 'utf8')).predictedResources;
      const broker = resources.find(r => r.type === 'apps/Deployment@v1').properties;
      const service = resources.find(r => r.type === 'core/Service@v1').properties;
      const pvc = resources.find(r => r.type === 'core/PersistentVolumeClaim@v1').properties;
      const container = broker.spec.template.spec.containers[0];
      const env = Object.fromEntries(container.env.map(e => [e.name, e.value]));
      const identity = expectedName(id);
      const expectedCluster = Buffer.from(identity.slice(6), 'hex').toString('base64url');
      assert.equal(env.CLUSTER_ID, expectedCluster, 'Encode the full stable resource UUID in Kafka UUID format');
      assert.equal(Buffer.from(env.CLUSTER_ID, 'base64url').length, 16);
      identities.push(service.metadata.name);
      assert.equal(service.metadata.name, identity, 'Use the full normalized Radius ID, not its display name');
      assert.equal(broker.metadata.name, identity);
      assert.equal(pvc.metadata.name, `${identity}-data`);
      for (const object of [service, broker, pvc]) {
        assert.match(object.metadata.name, /^[a-z][a-z0-9-]*[a-z0-9]$/);
        assert.ok(object.metadata.name.length <= 63, 'Bound all generated names, including the PVC suffix');
        assert.equal(object.metadata.labels['radapp.io/resource'], identity);
      }
      assert.deepEqual(service.spec.selector, { 'radapp.io/kafka-id': identity });
      assert.deepEqual(broker.spec.selector.matchLabels, service.spec.selector);
      assert.equal(broker.spec.template.metadata.labels['radapp.io/kafka-id'], identity);
      assert.equal(broker.spec.template.spec.enableServiceLinks, false,
        'Service-generated KAFKA_* variables must not enter broker configuration');
      assert.equal(env.RADIUS_KAFKA_TOPIC, expected);
      assert.equal(env.KAFKA_ADVERTISED_LISTENERS, `PLAINTEXT://${identity}.kafka-test.svc.cluster.local:9092,INTERNAL://127.0.0.1:19092`);
      assert.ok(env.KAFKA_LISTENERS.split(',').includes('INTERNAL://127.0.0.1:19092'),
        'The startup client must get loopback metadata before Kubernetes publishes the Pod IP');
      assert.equal(env.KAFKA_LISTENER_SECURITY_PROTOCOL_MAP, 'CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT,INTERNAL:PLAINTEXT');
      assert.equal(env.KAFKA_INTER_BROKER_LISTENER_NAME, 'INTERNAL');
      assert.equal(env.KAFKA_LISTENERS, 'PLAINTEXT://:9092,INTERNAL://127.0.0.1:19092,CONTROLLER://127.0.0.1:9093');
      assert.equal(env.KAFKA_CONTROLLER_QUORUM_VOTERS, '1@127.0.0.1:9093');
      assert.ok(Number(env.KAFKA_LOG_SEGMENT_BYTES) < Number(env.KAFKA_LOG_RETENTION_BYTES));
      assert.ok(Number(env.KAFKA_LOG_RETENTION_BYTES) + 2 * Number(env.KAFKA_LOG_SEGMENT_BYTES) +
        Number(env.KAFKA_METADATA_MAX_RETENTION_BYTES) < 512 * 1024 * 1024, 'Leave over half the 1 GiB volume for internal logs and cleanup');
      assert.equal(env.KAFKA_OFFSETS_TOPIC_NUM_PARTITIONS, '1');
      assert.equal(env.KAFKA_TRANSACTION_STATE_LOG_NUM_PARTITIONS, '1');
      assert.equal(broker.spec.strategy.type, 'Recreate');
      assert.equal(broker.spec.replicas, 1);
      assert.equal(broker.spec.template.spec.volumes[0].persistentVolumeClaim.claimName, `${identity}-data`);
      assert.equal(pvc.spec.resources.requests.storage, '1Gi');
      assert.equal(service.spec.publishNotReadyAddresses ?? false, false, 'Expose the broker only after topic readiness');
      assert.deepEqual(service.spec.ports, [{ name: 'kafka', port: 9092, targetPort: 'kafka' }],
        'Do not expose the loopback or controller listener');
      assert.equal(container.lifecycle.postStart.exec.command[2], fs.readFileSync(path.join(recipes, 'bicep/create-topic.sh'), 'utf8'));
      assert.equal(container.readinessProbe.exec.command[2], fs.readFileSync(path.join(recipes, 'bicep/check-topic.sh'), 'utf8'));
      assert.ok(container.readinessProbe.exec.command[2].includes('--bootstrap-server 127.0.0.1:19092'),
        'Readiness must not depend on its own Service endpoint');
    }
    assert.equal(identities[0], identities[1], 'Repeated deployment must keep the same objects');
    assert.notEqual(identities[0], identities[3], 'Same-name resources in different groups must not share objects or selectors');
    assert.equal(identities[0], identities[5], 'Radius ID casing must not change identity');
    for (const topic of ['', '.', '..', '__consumer_offsets', '__transaction_state', '__cluster_metadata',
      'a'.repeat(250), 'bad topic', '$(KAFKA_NODE_ID)', 'bad;topic', 'caf\u00e9']) {
      fs.writeFileSync(path.join(dir, 'invalid.bicepparam'), `using './kubernetes-kafka.bicep'
param context = {
  runtime: { kubernetes: { namespace: 'kafka-test' } }
  resource: {
    id: '${baseId}'
    name: 'broker'
    type: 'Radius.Messaging/kafka'
    properties: { topic: '${topic}' }
  }
}
`);
      const rejected = spawnSync(bicep, ['snapshot', path.join(dir, 'invalid.bicepparam'), '--mode', 'Overwrite',
        '--subscription-id', '00000000-0000-0000-0000-000000000000', '--resource-group', 'test', '--location', 'westus3'],
      { encoding: 'utf8' });
      assert.notEqual(rejected.status, 0, `Reject raw topic ${JSON.stringify(topic)} before provider execution`);
      assert.match(rejected.stdout + rejected.stderr, /Invalid Kafka topic/);
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('topic hook retries startup, creates idempotently and propagates errors', () => {
  const source = fs.readFileSync(path.join(recipes, 'bicep/create-topic.sh'), 'utf8');
  assert.equal(source, fs.readFileSync(path.join(recipes, 'terraform/create-topic.sh'), 'utf8'), 'Both publication bundles must carry the same hook');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-kafka-hook-'));
  try {
    // Stub only the external Kafka CLI and sleep; run the actual hook in Bash.
    fs.writeFileSync(path.join(dir, 'hook.sh'), `kafka_cli() {
  if [[ "$1" != --bootstrap-server || "$2" != 127.0.0.1:19092 ]]; then
    echo "Error: startup must not need Service metadata before Kubernetes publishes the Pod IP." >&2
    return 1
  fi
  if [[ " $* " == *" --list "* ]]; then
    calls=$((calls + 1))
    [[ "$MODE" != unavailable && "$calls" -gt 1 ]]
  else
    printf '%s\\n' "$@"
    [[ "$MODE" != create-failed ]]
  fi
}
sleep() { :; }
calls=0
${source.replaceAll('/opt/kafka/bin/kafka-topics.sh', 'kafka_cli')}
`);
    const execute = (topic, mode = 'ok') => spawnSync('bash', ['hook.sh'], {
      cwd: dir, encoding: 'utf8', env: { ...process.env, RADIUS_KAFKA_TOPIC: topic, MODE: mode }
    });
    const created = execute('order.events-1');
    assert.equal(created.status, 0, created.stderr);
    assert.deepEqual(created.stdout.trim().split(/\r?\n/), [
      '--bootstrap-server', '127.0.0.1:19092', '--create', '--if-not-exists',
      '--topic', 'order.events-1', '--partitions', '1', '--replication-factor', '1'
    ]);
    assert.notEqual(execute('events', 'create-failed').status, 0);
    assert.equal(execute('__orders').status, 0, 'A double underscore prefix alone is valid Kafka syntax');
    const unavailable = execute('events', 'unavailable');
    assert.notEqual(unavailable.status, 0);
    assert.match(unavailable.stderr, /did not become available/);
    for (const invalid of ['', '.', '..', '__consumer_offsets', '__transaction_state', '__cluster_metadata', 'a'.repeat(250), 'bad topic', '$(touch injected)', 'bad;topic']) {
      const result = execute(invalid);
      assert.notEqual(result.status, 0, `Reject ${JSON.stringify(invalid)}`);
      assert.match(result.stderr, /non-internal Kafka topic name/);
      assert.equal(result.stdout, '');
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('readiness compares literal topic names and propagates Kafka errors', () => {
  const source = fs.readFileSync(path.join(recipes, 'bicep/check-topic.sh'), 'utf8');
  assert.equal(source, fs.readFileSync(path.join(recipes, 'terraform/check-topic.sh'), 'utf8'));
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'rtc-kafka-ready-'));
  try {
    fs.writeFileSync(path.join(dir, 'check.sh'), `kafka_cli() {
  [[ "$1" == --bootstrap-server && "$2" == 127.0.0.1:19092 && "$5" == --list ]] || return 2
  [[ "$MODE" != failed ]] || return 1
  printf '%s\\n' "$TOPICS"
}
${source.replaceAll('/opt/kafka/bin/kafka-topics.sh', 'kafka_cli')}
`);
    const execute = (topics, mode = 'ok') => spawnSync('bash', ['check.sh'], {
      cwd: dir, encoding: 'utf8', env: { ...process.env, RADIUS_KAFKA_TOPIC: 'order.events', TOPICS: topics, MODE: mode }
    });
    assert.notEqual(execute('orderXevents').status, 0, 'A regex near-match is not the requested topic');
    assert.equal(execute('orderXevents\norder.events\nother').status, 0);
    assert.notEqual(execute('').status, 0);
    assert.notEqual(execute('order.events', 'failed').status, 0);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
