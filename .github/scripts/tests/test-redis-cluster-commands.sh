#!/bin/bash

# ------------------------------------------------------------
# Copyright 2026 The Radius Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ------------------------------------------------------------

# The AWS Redis Recipe returns an ElastiCache Serverless endpoint, which speaks
# the Redis Cluster protocol. Unlike the standalone Kubernetes Redis, clients
# must follow cluster redirects, and multi-key commands, transactions, and
# scripts must keep their keys in one hash slot. This runs the commands the
# aws-eks README documents against a local three-node Valkey 8 cluster with
# TLS. A local cluster stands in for Serverless: it checks the Redis Cluster
# rules Serverless follows, not Serverless itself. Requires Docker and OpenSSL.

set -euo pipefail

for dependency in docker openssl; do
    command -v "$dependency" >/dev/null 2>&1 || {
        echo "Error: Redis cluster command tests require $dependency." >&2
        exit 1
    }
done
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rtc-redis-cluster-XXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -keyout "$TEST_ROOT/key.pem" -out "$TEST_ROOT/cert.pem" \
    -subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1 >"$TEST_ROOT/openssl.log" 2>&1 || {
        echo "Error: Could not create the local Valkey test certificate." >&2
        exit 1
    }
chmod 644 "$TEST_ROOT/key.pem"

# No host ports or external network access; the certificate is a fixture.
docker run --rm -i --network none \
    --mount "type=bind,src=$TEST_ROOT,dst=/fixtures,readonly" \
    valkey/valkey:8-alpine sh -s <<'SH'
set -eu
fail() { echo "FAIL: $1" >&2; exit 1; }
tls="--tls --cacert /fixtures/cert.pem"
for port in 7000 7001 7002; do
    mkdir -p "/data/$port"
    valkey-server --dir "/data/$port" --port 0 --tls-port "$port" --tls-cluster yes \
        --tls-cert-file /fixtures/cert.pem --tls-key-file /fixtures/key.pem \
        --tls-ca-cert-file /fixtures/cert.pem --tls-auth-clients no \
        --cluster-enabled yes --cluster-config-file nodes.conf --logfile "/data/$port/log" --daemonize yes
done
for port in 7000 7001 7002; do
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        test "$(valkey-cli $tls -p "$port" PING 2>/dev/null)" = PONG && break
        sleep 1
    done
done
valkey-cli $tls --cluster create 127.0.0.1:7000 127.0.0.1:7001 127.0.0.1:7002 --cluster-yes >/tmp/create.log 2>&1 ||
    { cat /tmp/create.log >&2; fail "the local cluster did not form"; }
for attempt in $(seq 1 30); do
    valkey-cli $tls -p 7000 CLUSTER INFO | grep -q '^cluster_state:ok' && break
    sleep 1
done
valkey-cli $tls -p 7000 CLUSTER INFO | grep -q '^cluster_state:ok' || fail "the local cluster is not ready"

cluster() { valkey-cli $tls -c -p 7000 "$@" 2>&1; }
standalone() { port="$1"; shift; valkey-cli $tls -p "$port" "$@" 2>&1; }

# Keys that share a hash tag ({user1}) map to one slot, so a cluster client
# can run multi-key commands, transactions, and scripts on them.
test "$(cluster MSET '{user1}:a' 1 '{user1}:b' 2)" = OK || fail "same-slot MSET must work through a cluster client"
test "$(cluster MGET '{user1}:a' '{user1}:b' | tr '\n' ' ')" = "1 2 " || fail "same-slot MGET must work through a cluster client"
test "$(cluster EVAL "return redis.call('GET', KEYS[1]) .. redis.call('GET', KEYS[2])" 2 '{user1}:a' '{user1}:b')" = 12 ||
    fail "a same-slot script must work through a cluster client"

# The same commands on keys in different slots fail, whatever the client.
test "$(cluster CLUSTER KEYSLOT foo)" != "$(cluster CLUSTER KEYSLOT bar)" || fail "foo and bar must be in different slots"
cluster MGET foo bar | grep -q '^CROSSSLOT' || fail "a cross-slot MGET must fail with CROSSSLOT"
cluster EVAL "return redis.call('MGET', KEYS[1], KEYS[2])" 2 foo bar | grep -q 'CROSSSLOT\|different slots' ||
    fail "a cross-slot script must fail"

# A transaction must keep its keys in one slot: find the node that owns the
# {user1} slot and run MULTI there, then try a key from another slot.
slot="$(cluster CLUSTER KEYSLOT '{user1}:a')"
owner=""
for node in 7000 7001 7002; do
    if ! standalone "$node" GET '{user1}:a' | grep -q '^MOVED'; then owner="$node"; fi
done
test -n "$owner" || fail "no node owns slot $slot"
out="$(printf 'MULTI\nINCR {user1}:a\nINCR {user1}:b\nEXEC\n' | valkey-cli $tls -p "$owner" 2>&1)"
printf '%s\n' "$out" | grep -qx 2 && printf '%s\n' "$out" | grep -qx 3 || fail "a same-slot transaction must work: $out"
other=""
for key in foo bar baz qux; do
    standalone "$owner" GET "$key" | grep -q '^MOVED' && { other="$key"; break; }
done
test -n "$other" || fail "every test key is on node $owner"
out="$(printf 'MULTI\nINCR {user1}:a\nINCR %s\nEXEC\n' "$other" | valkey-cli $tls -p "$owner" 2>&1)"
printf '%s\n' "$out" | grep -q 'MOVED\|EXECABORT' || fail "a transaction with a key from another slot must fail: $out"

# Valkey 8 in cluster mode has only database 0.
cluster SELECT 1 | grep -q 'ERR' || fail "SELECT 1 must fail in cluster mode"

# On a multi-node cluster, a standalone client doesn't follow redirects, so
# it gets MOVED for a key that another node owns. Serverless answers single-key
# commands through one endpoint, so this shows why AWS requires cluster
# clients, not what Serverless returns.
moved=0
for node in 7000 7001 7002; do
    standalone "$node" GET foo | grep -q '^MOVED' && moved=1
done
test "$moved" = 1 || fail "a standalone client must get MOVED for a key on another node"
echo "Redis cluster command tests passed"
SH
