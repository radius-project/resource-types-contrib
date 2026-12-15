#!/bin/bash

# Checks what the AWS Search Recipe compiles to, without an AWS account: its
# result, the domain it sends for sample inputs, and the aws-eks pack entry.
# Needs the Bicep CLI that the rad CLI installs, and yq.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
RECIPE_PATH="$TEST_DIR/../recipes/aws/bicep/aws-opensearch.bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"

fail() {
    echo "AWS Search Recipe: $*" >&2
    exit 1
}

# `extension aws` resolves through a bicepconfig.json next to the file, so
# compile a copy in a scratch directory.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/search-aws-recipe-XXXXXX")"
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
  .resources.resultProbe = (.resources.domain | .properties = {alias: "result", properties: $result} | del(.dependsOn))
' <<<"$TEMPLATE" >"$WORK_DIR/recipe.json"

# The endpoint, the Region, and the IAM policy are values. OpenSearch has no
# API key, so there are no secrets.
jq -e '
  .outputs.result.value |
  (has("secrets") | not) and (.values | keys | sort) == ["awsIamPolicy", "endpoint", "region"]
' <<<"$TEMPLATE" >/dev/null || fail "the result must have only endpoint, region, and awsIamPolicy values"

# Radius drops a Recipe output that the type doesn't declare, so the type must
# declare region as an optional, read-only string.
yq -o=json '.types.search.apiVersions."2025-08-01-preview".schema' "$TEST_DIR/../search.yaml" | jq -e '
  .properties.region.type == "string" and .properties.region.readOnly == true and
  ((.required // []) | index("region") | not)
' >/dev/null || fail "search.yaml must declare region as an optional, read-only string"

ID=/planes/radius/local/resourceGroups/test/providers/Radius.AI/search/search

# Evaluates the Recipe and prints the AWS resources that a deploy would send,
# keyed by resource type, or the error when the Recipe fails. Arguments: the
# cluster, the namespace, the resource ID, and optionally subnetIds.
snapshot() {
    local cluster="$1" namespace="$2" resource_id="$3" subnets="${4-subnet-0abc,subnet-0def}" volume="${5:-}" output
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.json'
param context = {
  application: null
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  aws: { account: '123456789012', region: 'us-east-2' }
  resource: {
    id: '$resource_id'
    name: 'search'
    properties: {}
  }
}
param eksClusterName = '$cluster'
param subnetIds = '$subnets'
EOF
    [[ -z "$volume" ]] || echo "param volumeSize = $volume" >>"$WORK_DIR/recipe.bicepparam"
    rm -f "$WORK_DIR/recipe.snapshot.json"
    output="$("$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite 2>&1)" || true
    if [[ ! -f "$WORK_DIR/recipe.snapshot.json" ]]; then
        echo "$output"
        return 1
    fi
    jq -c '.predictedResources | map({key: (if .properties.alias == "result" then "result" else .type | sub("@.*$"; "") end), value: .properties}) | from_entries' \
        "$WORK_DIR/recipe.snapshot.json"
}

domain_name() {
    local out
    out="$(snapshot "$@")" || fail "the Recipe failed: $out"
    jq -r '."AWS.OpenSearchService/Domain" | if .alias == .properties.DomainName then .alias else error("alias") end' <<<"$out"
}

name="$(domain_name cluster-a ns-a "$ID")"
# A different name makes the next deploy create a new domain and leave the old
# one, so existing names must not change.
[[ "$name" == search-7d3jh6epw6b7o ]] || fail "names changed to $name, which would replace existing domains"
# Domain names are 3 to 28 lowercase letters, digits, and hyphens, starting
# with a letter.
[[ "$name" =~ ^[a-z][a-z0-9-]{2,27}$ ]] || fail "$name isn't a valid OpenSearch domain name"

# Radius resource IDs repeat across installations, so names must also hash the
# cluster and the Environment's Kubernetes namespace. Cluster names and
# namespaces can contain `-`, so moving one across the boundary must change
# the name too.
for args in "cluster-b ns-a $ID" "cluster-a ns-b $ID" "cluster-a ns-a ${ID}2" "cluster a-ns-a $ID" "cluster-a-ns a $ID"; do
    # shellcheck disable=SC2086
    other="$(domain_name $args)"
    [[ "$other" != "$name" ]] || fail "names must hash the cluster, namespace, and resource ID: $args also gives $name"
done

out="$(snapshot cluster-a ns-a "$ID" ' subnet-0abc , subnet-0def ')"
arn="arn:aws:es:us-east-2:123456789012:domain/$name"
jq -e --arg arn "$arn" '
  ."AWS.OpenSearchService/Domain".properties |
  .EngineVersion == "OpenSearch_2.19" and
  .ClusterConfig == {InstanceType: "t3.small.search", InstanceCount: 1, DedicatedMasterEnabled: false, ZoneAwarenessEnabled: false} and
  .EBSOptions == {EBSEnabled: true, VolumeType: "gp3", VolumeSize: 10} and
  .VPCOptions.SubnetIds == ["subnet-0abc"] and (.VPCOptions.SecurityGroupIds | length) == 1 and
  .EncryptionAtRestOptions.Enabled == true and .NodeToNodeEncryptionOptions.Enabled == true and
  .DomainEndpointOptions == {EnforceHTTPS: true, TLSSecurityPolicy: "Policy-Min-TLS-1-2-PFS-2023-10"} and
  (has("AdvancedSecurityOptions") | not) and
  .AccessPolicies == {Version: "2012-10-17", Statement: [{Effect: "Allow", Principal: {AWS: "arn:aws:iam::123456789012:root"}, Action: "es:ESHttp*", Resource: ($arn + "/*")}]} and
  ([.Tags[].Key] | sort) == ["radapp.io/application", "radapp.io/environment", "radapp.io/resource"]
' <<<"$out" >/dev/null || fail "unexpected domain properties: $(jq -c '."AWS.OpenSearchService/Domain".properties' <<<"$out")"

# The endpoint is the domain's HTTPS URL, read when the deploy runs. Apps sign
# requests for the domain's Region, the Environment's. The policy that
# connected containers get covers only this domain, as a string that the
# containers Recipe parses.
endpoint="[format('https://{0}', reference('domain').properties.DomainEndpoint)]"
jq -e --arg arn "$arn" --arg endpoint "$endpoint" '
  .result.properties.values |
  .endpoint == $endpoint and
  .region == "us-east-2" and
  (.awsIamPolicy | type) == "string" and
  (.awsIamPolicy | fromjson) == {Version: "2012-10-17", Statement: [{Effect: "Allow",
    Action: ["es:ESHttpDelete", "es:ESHttpGet", "es:ESHttpHead", "es:ESHttpPatch", "es:ESHttpPost", "es:ESHttpPut"],
    Resource: [$arn, ($arn + "/*")]}]}
' <<<"$out" >/dev/null || fail "unexpected result: $(jq -c .result <<<"$out")"

# Each deploy sets the volume size, so operators can raise it after storage
# grows outside Radius.
out="$(snapshot cluster-a ns-a "$ID" subnet-0abc 25)" || fail "volumeSize 25 failed: $out"
jq -e '."AWS.OpenSearchService/Domain".properties.EBSOptions.VolumeSize == 25' <<<"$out" >/dev/null ||
    fail "volumeSize must set the EBS volume size"
for volume in 9 101; do
    if snapshot cluster-a ns-a "$ID" subnet-0abc "$volume" >/dev/null; then
        fail "the Recipe must reject volumeSize $volume"
    fi
done

# An empty subnet list fails before any AWS resource.
if output="$(snapshot cluster-a ns-a "$ID" ' , ')"; then
    fail "empty subnetIds must fail"
fi
grep -qF "Set subnetIds on the aws-eks Recipe Pack" <<<"$output" || fail "empty subnetIds must say what to set: $output"

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe doesn't declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.AI/search" "$TEMPLATE"

# Prints the volumeSize that the pack passes to the Search Recipe, as JSON,
# for an optional searchVolumeSize value.
cp "$PACK_PATH" "$WORK_DIR/pack.bicep"
pack_volume() {
    local param value
    echo "using './pack.bicep'" >"$WORK_DIR/pack.bicepparam"
    while IFS= read -r param; do
        [[ -z "$param" ]] && continue
        value="$(rtc_recipe_pack_param_value "$param")" || return 1
        echo "param $param = '$value'" >>"$WORK_DIR/pack.bicepparam"
    done < <(jq -r '.parameters | to_entries[] | select(.value | has("defaultValue") | not) | .key' <<<"$PACK_TEMPLATE")
    [[ -z "${1:-}" ]] || echo "param searchVolumeSize = $1" >>"$WORK_DIR/pack.bicepparam"
    rm -f "$WORK_DIR/pack.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/pack.bicepparam" --mode Overwrite >/dev/null 2>&1 || return 1
    [[ -f "$WORK_DIR/pack.snapshot.json" ]] || return 1
    jq -c '[.predictedResources[] | select(.type | startswith("Radius.Core/recipePacks@"))
      | .properties.properties.recipes."Radius.AI/search".parameters.volumeSize] | .[0]' \
        "$WORK_DIR/pack.snapshot.json"
}

[[ "$(pack_volume)" == 10 ]] || fail "the aws-eks pack must pass volumeSize 10 by default"
[[ "$(pack_volume 25)" == 25 ]] || fail "the aws-eks pack must pass searchVolumeSize as volumeSize"
if pack_volume 9 >/dev/null; then
    fail "the aws-eks pack must reject searchVolumeSize below 10"
fi
[[ "$(pack_volume 100)" == 100 ]] || fail "the aws-eks pack must accept searchVolumeSize 100"
# t3.small.search takes at most 100 GiB of gp3.
if pack_volume 101 >/dev/null; then
    fail "the aws-eks pack must reject searchVolumeSize above 100"
fi

echo "AWS Search Recipe contract test passed"
