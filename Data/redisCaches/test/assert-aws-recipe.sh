#!/bin/bash

# Checks what the AWS Redis Recipe compiles to, without an AWS account: its
# result, the cache it sends for sample inputs, and the aws-eks pack entry.
# Needs the Bicep CLI that the rad CLI installs.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
RECIPE_PATH="$TEST_DIR/../recipes/aws/bicep/aws-elasticache-redis.bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"

fail() {
    echo "AWS Redis Recipe: $*" >&2
    exit 1
}

# `extension aws` resolves through a bicepconfig.json next to the file, so
# compile a copy in a scratch directory.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/redis-aws-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$RECIPE_PATH" "$WORK_DIR/recipe.bicep"
cat >"$WORK_DIR/bicepconfig.json" <<'EOF'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "aws": "br:ghcr.io/radius-project/bicep-types-aws:edge",
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge"
  }
}
EOF
TEMPLATE=$("$BICEP" build --stdout "$WORK_DIR/recipe.bicep")
# bicep snapshot evaluates resources, not outputs, so evaluate the compiled
# template with one more resource whose properties are the Recipe result.
jq --argjson result "$(jq '.outputs.result.value' <<<"$TEMPLATE")" '
  .resources.resultProbe = (.resources.cache | .properties = {alias: "result", properties: $result} | del(.dependsOn))
' <<<"$TEMPLATE" >"$WORK_DIR/recipe.json"

# Same keys as the Kubernetes Recipe: host and port, and a URL secret. No
# access key, because the cache has no password.
jq -e '
  .outputs.result.value |
  (.values | keys | sort) == ["host", "port"] and
  (.secrets | keys) == ["url"]
' <<<"$TEMPLATE" >/dev/null || fail "the result must have host and port values and only a url secret"

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Data/redisCaches/cache

# Evaluates the Recipe and prints the AWS resources that a deploy would send,
# keyed by resource type. Arguments: the cluster, the namespace, the resource
# ID, and optionally the Bicep text of the resource properties.
snapshot() {
    local cluster="$1" namespace="$2" resource_id="$3" properties="${4:-}" output
    [[ -n "$properties" ]] || properties='{}'
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.json'
param context = {
  application: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app' }
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  resource: {
    id: '$resource_id'
    name: 'cache'
    properties: $properties
  }
}
param eksClusterName = '$cluster'
param subnetIds = 'subnet-0abc, subnet-0def,'
EOF
    rm -f "$WORK_DIR/recipe.snapshot.json"
    output="$("$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite 2>&1)" || true
    [[ -f "$WORK_DIR/recipe.snapshot.json" ]] || fail "the Recipe failed: $output"
    jq -c '.predictedResources | map({key: (if .properties.alias == "result" then "result" else .type | sub("@.*$"; "") end), value: .properties}) | from_entries' \
        "$WORK_DIR/recipe.snapshot.json"
}

cache_name() {
    snapshot "$@" | jq -r '."AWS.ElastiCache/ServerlessCache" | if .alias == .properties.ServerlessCacheName then .alias else error("alias") end'
}

name="$(cache_name cluster-a ns-a "$ID")"
# A different name makes the next deploy create a new cache and leave the old
# one, so existing names must not change.
[[ "$name" == redis-suqw3gwcic3xy ]] || fail "names changed to $name, which would replace existing caches"
# ElastiCache Serverless names are 1 to 40 lowercase letters, digits, and
# hyphens, starting with a letter.
[[ "$name" =~ ^[a-z][a-z0-9-]{0,39}$ ]] || fail "$name isn't a valid ElastiCache Serverless name"

# Radius resource IDs repeat across installations, so names must also hash the
# cluster and the Environment's Kubernetes namespace. Cluster names and
# namespaces can contain `-`, so moving one across the boundary must change
# the name too.
for args in "cluster-b ns-a $ID" "cluster-a ns-b $ID" "cluster-a ns-a ${ID}2" "cluster a-ns-a $ID" "cluster-a-ns a $ID"; do
    # shellcheck disable=SC2086
    other="$(cache_name $args)"
    [[ "$other" != "$name" ]] || fail "names must hash the cluster, namespace, and resource ID: $args also gives $name"
done

out="$(snapshot cluster-a ns-a "$ID")"
jq -e '
  ."AWS.ElastiCache/ServerlessCache".properties |
  .Engine == "valkey" and .MajorEngineVersion == "8" and
  .SubnetIds == ["subnet-0abc", "subnet-0def"] and (.SecurityGroupIds | length) == 1 and
  (has("UserGroupId") | not) and (has("ConnectionType") | not) and
  ([.Tags[].Key] | sort) == ["radapp.io/application", "radapp.io/environment", "radapp.io/resource"]
' <<<"$out" >/dev/null || fail "unexpected cache properties: $out"

# The URL uses TLS and has no password. Host and port come from the endpoint
# ElastiCache returns.
jq -e '
  .result.properties | .values.host == "[reference(\u0027cache\u0027).properties.Endpoint.Address]" and
  .values.port == "[int(reference(\u0027cache\u0027).properties.Endpoint.Port)]" and
  .secrets.url == "[format(\u0027rediss://{0}:{1}\u0027, reference(\u0027cache\u0027).properties.Endpoint.Address, int(reference(\u0027cache\u0027).properties.Endpoint.Port))]"
' <<<"$out" >/dev/null || fail "unexpected result: $(jq -c .result <<<"$out")"

# Serverless scales with use, so size doesn't change the cache.
for size in S M L; do
    [[ "$(snapshot cluster-a ns-a "$ID" "{ size: '$size' }")" == "$out" ]] || fail "size $size must not change the cache"
done

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe doesn't declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Data/redisCaches" "$TEMPLATE"

echo "AWS Redis Recipe contract test passed"
