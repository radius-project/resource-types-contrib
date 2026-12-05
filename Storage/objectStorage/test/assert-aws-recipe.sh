#!/bin/bash

set -euo pipefail

# CI deploys no AWS Recipes, so evaluate the Amazon S3 Recipe with `bicep
# snapshot` and check what a deploy would send and return. `extension aws`
# needs a bicepconfig.json next to the file, so work on a copy.
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/objectstorage-aws-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$TEST_DIR/../recipes/aws/bicep/aws-s3-objectstorage.bicep" "$WORK_DIR/recipe.bicep"
cat >"$WORK_DIR/bicepconfig.json" <<'JSON'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "aws": "br:ghcr.io/radius-project/bicep-types-aws:edge"
  }
}
JSON
TEMPLATE=$("$BICEP" build --stdout "$WORK_DIR/recipe.bicep")

fail() {
    echo "$1" >&2
    exit 1
}

ACCOUNT=123456789012
ID=/planes/radius/local/resourceGroups/test/providers/Radius.Storage/objectStorage/store

# Prints the snapshot of the Recipe for a cluster, namespace, resource ID,
# Region, and containerName.
snapshot() {
    local cluster="$1" namespace="$2" resource_id="$3" region="$4" container="$5"
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.bicep'
param context = {
  application: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app' }
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test' }
  aws: { account: '$ACCOUNT', region: '$region' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  resource: {
    id: '$resource_id'
    name: 'store'
    properties: { containerName: '$container' }
  }
}
param eksClusterName = '$cluster'
EOF
    # Command substitutions don't inherit set -e, so return on failure instead
    # of reading the previous sample's snapshot.
    rm -f "$WORK_DIR/recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite >/dev/null 2>&1 || return 1
    cat "$WORK_DIR/recipe.snapshot.json"
}

# Prints the bucket name after checking that the Recipe returns it as
# containerName.
bucket_name() {
    local snap name
    snap="$(snapshot "$@")" || return 1
    name="$(jq -r '.predictedResources[0].properties.properties.BucketName' <<<"$snap")"
    jq -e --arg name "$name" '.outputs.result.values.containerName == $name' <<<"$snap" >/dev/null ||
        { echo "The S3 Recipe must return its bucket name $name as containerName" >&2; return 1; }
    echo "$name"
}

SNAP="$(snapshot cluster-a ns-a "$ID" us-west-2 data)" || fail "The S3 Recipe failed to evaluate"

# One private, encrypted bucket in the account regional namespace, tagged
# with the Radius resource. Only the owning account can create a name in that
# namespace, so no other account can take it.
jq -e '
  (.predictedResources | length) == 1 and
  (.predictedResources[0] |
    .type == "AWS.S3/Bucket@default" and
    .properties.alias == .properties.properties.BucketName and
    (.properties.properties |
      .BucketNamespace == "account-regional" and
      .BucketEncryption.ServerSideEncryptionConfiguration == [{ServerSideEncryptionByDefault: {SSEAlgorithm: "AES256"}}] and
      .PublicAccessBlockConfiguration == {BlockPublicAcls: true, BlockPublicPolicy: true, IgnorePublicAcls: true, RestrictPublicBuckets: true} and
      .OwnershipControls.Rules == [{ObjectOwnership: "BucketOwnerEnforced"}] and
      (.Tags | from_entries) == {
        "radapp.io/application": "/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app",
        "radapp.io/environment": "/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test",
        "radapp.io/resource": "/planes/radius/local/resourceGroups/test/providers/Radius.Storage/objectStorage/store"
      }))
' <<<"$SNAP" >/dev/null || fail "The S3 Recipe must create one private, encrypted, tagged bucket in the account regional namespace"

# Apps reach S3 with their IAM role, so the Recipe returns no keys.
jq -e '
  .outputs.result |
  (has("secrets") | not) and
  (.values | keys | sort) == ["awsIamPolicy", "containerName", "endpoint", "protocol", "region"] and
  .values.protocol == "s3" and
  .values.endpoint == "https://s3.us-west-2.amazonaws.com" and
  .values.region == "us-west-2"
' <<<"$SNAP" >/dev/null || fail "The S3 Recipe must return protocol, containerName, endpoint, region, and awsIamPolicy, and no secrets"

# The containers Recipe calls json() on awsIamPolicy, so it must be a string.
# It grants the object actions an app needs on this bucket and nothing else.
name="$(jq -r '.predictedResources[0].properties.properties.BucketName' <<<"$SNAP")"
jq -e --arg arn "arn:aws:s3:::$name" '
  .outputs.result.values.awsIamPolicy | type == "string" and
  (fromjson |
    .Version == "2012-10-17" and
    .Statement == [
      {Effect: "Allow", Action: ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"], Resource: $arn},
      {Effect: "Allow", Action: ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"], Resource: ($arn + "/*")}
    ])
' <<<"$SNAP" >/dev/null || fail "The S3 Recipe's awsIamPolicy must grant object access to its own bucket only"

# A different name makes the next deploy create a new bucket and leave the old
# one with its objects, so existing names must not change.
[[ "$name" == "objectstorage-kb3gg6vorsg62-$ACCOUNT-us-west-2-an" ]] ||
    fail "The S3 Recipe bucket name changed to $name, which would replace existing buckets"

# Names in the account regional namespace end with the account and Region.
# The longest Region codes must still fit S3's 63 characters.
for region in ap-southeast-2 ap-northeast-3; do
    long="$(bucket_name cluster-a ns-a "$ID" "$region" data)" || exit 1
    [[ "$long" =~ ^objectstorage-[a-z0-9]{13}-$ACCOUNT-$region-an$ && ${#long} -le 63 ]] ||
        fail "The S3 Recipe bucket name $long must be 63 characters or less and end with -$ACCOUNT-$region-an"
done

# S3 has no account regional namespace in two Regions, so the Recipe must
# fail there before any AWS call, and say why.
for region in me-south-1 me-central-1; do
    if snapshot cluster-a ns-a "$ID" "$region" data >/dev/null; then
        fail "The S3 Recipe must fail in $region, where S3 has no account regional namespace"
    fi
    message="$("$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite 2>&1 || true)"
    [[ "$message" == *"S3 has no account regional namespace there"* ]] ||
        fail "The S3 Recipe must say why it can't create a bucket in $region: $message"
done

# Radius resource IDs repeat across installations, so names must also hash
# the cluster and the Environment's Kubernetes namespace. Cluster names and
# namespaces can contain `-`, so moving one across the boundary must change
# the name too.
expect_other_name() {
    local other
    other="$(bucket_name "$1" "$2" "$3" us-west-2 data)" || exit 1
    [[ "$other" != "$name" ]] ||
        fail "The S3 Recipe bucket name must hash the cluster, namespace, and resource ID: $* also gives $name"
}
expect_other_name cluster-b ns-a "$ID"
expect_other_name cluster-a ns-b "$ID"
expect_other_name cluster-a ns-a "${ID}2"
expect_other_name cluster a-ns-a "$ID"
expect_other_name cluster-a-ns a "$ID"

# Changing containerName must keep the bucket, because Radius wouldn't delete
# the old one.
same="$(bucket_name cluster-a ns-a "$ID" us-west-2 other)" || exit 1
[[ "$same" == "$name" ]] || fail "The S3 Recipe bucket name must not depend on containerName"

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Storage/objectStorage" "$TEMPLATE"

echo "AWS S3 object storage Recipe and pack parameter contract test passed"
