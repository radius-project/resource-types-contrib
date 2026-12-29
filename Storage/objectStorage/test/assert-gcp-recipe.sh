#!/bin/bash

set -euo pipefail

# Evaluate the Cloud Storage Recipe with `bicep snapshot` and check what a
# deploy would send and return, without a Google Cloud project. The gcp Bicep
# extension isn't published yet, so GCP_BICEP_EXTENSION names a package of it,
# such as the one `bicep publish-extension` builds from the Radius GCP types.
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep"
: "${GCP_BICEP_EXTENSION:?Set GCP_BICEP_EXTENSION to the gcp Bicep extension package (.tgz) or its OCI reference}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/objectstorage-gcp-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$TEST_DIR/../recipes/gcp/bicep/gcp-storage-objectstorage.bicep" "$WORK_DIR/recipe.bicep"
extension="$GCP_BICEP_EXTENSION"
if [[ -f "$extension" ]]; then
    cp "$extension" "$WORK_DIR/gcp.tgz"
    extension="./gcp.tgz"
fi
jq -n --arg gcp "$extension" \
    '{experimentalFeaturesEnabled: {ociEnabled: true}, extensions: {gcp: $gcp}}' \
    >"$WORK_DIR/bicepconfig.json"
TEMPLATE=$("$BICEP" build --stdout "$WORK_DIR/recipe.bicep")

fail() {
    echo "$1" >&2
    exit 1
}

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Storage/objectStorage/store

# Writes the parameters for a project, namespace, resource ID, region, prefix,
# and containerName. An empty project leaves the Environment without GCP.
write_params() {
    local project="$1" namespace="$2" resource_id="$3" region="$4" prefix="$5" container="$6" gcp=""
    [[ -z "$project" ]] || gcp="clouds: { gcp: { scope: '/planes/gcp/gcp/projects/$project/locations/$region', project: '$project', location: '$region' } }"
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.bicep'
param context = {
  application: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app', name: 'My-App' }
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test', name: 'test' }
  $gcp
  runtime: { kubernetes: { namespace: '$namespace' } }
  resource: {
    id: '$resource_id'
    name: 'store'
    properties: { containerName: '$container' }
  }
}
param bucketNamePrefix = '$prefix'
EOF
}

# Prints the snapshot of the Recipe for the arguments of write_params.
snapshot() {
    write_params "$@"
    # Command substitutions don't inherit set -e, so return on failure instead
    # of reading the previous sample's snapshot.
    rm -f "$WORK_DIR/recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite >/dev/null 2>&1 || return 1
    cat "$WORK_DIR/recipe.snapshot.json"
}

# Prints the error of a snapshot that must fail.
snapshot_error() {
    write_params "$@"
    if "$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite >/dev/null 2>"$WORK_DIR/error.txt"; then
        return 1
    fi
    cat "$WORK_DIR/error.txt"
}

# Prints the bucket name after checking that the Recipe returns it as
# containerName.
bucket_name() {
    local snap name
    snap="$(snapshot "$@")" || return 1
    name="$(jq -r '.predictedResources[0].properties.properties.name' <<<"$snap")"
    jq -e --arg name "$name" '.outputs.result.values.containerName == $name' <<<"$snap" >/dev/null ||
        { echo "The Cloud Storage Recipe must return its bucket name $name as containerName" >&2; return 1; }
    echo "$name"
}

SNAP="$(snapshot contoso-dev ns-a "$ID" us-central1 contoso-radius data)" || fail "The Cloud Storage Recipe failed to evaluate"

# One private bucket in the Environment's region, keyed by its name. Workload
# identity federation needs uniform bucket-level access, and labels hold only
# lowercase names.
jq -e '
  (.predictedResources | length) == 1 and
  (.predictedResources[0] |
    .type == "GCP.Storage/Bucket@v1" and
    .properties.alias == .properties.properties.name and
    (.properties.properties |
      .location == "US-CENTRAL1" and
      .storageClass == "STANDARD" and
      .iamConfiguration == {uniformBucketLevelAccess: {enabled: true}, publicAccessPrevention: "enforced"} and
      .labels == {"radapp-io-application": "my-app", "radapp-io-environment": "test", "radapp-io-resource": "store"}))
' <<<"$SNAP" >/dev/null || fail "The Cloud Storage Recipe must create one private, labeled, regional bucket with uniform bucket-level access"

# Apps reach Cloud Storage with workload identity, so the Recipe returns no
# keys, and nothing the connection would turn into an AWS policy.
jq -e '
  .outputs.result |
  (has("secrets") | not) and (has("resources") | not) and
  .values == {protocol: "gcs", containerName: .values.containerName, endpoint: "https://storage.googleapis.com", region: "us-central1"}
' <<<"$SNAP" >/dev/null || fail "The Cloud Storage Recipe must return protocol, containerName, endpoint, and region, and no secrets"

# The platform grants apps access to buckets by name prefix, so every name
# must start with the prefix and a hyphen. A different name makes the next
# deploy create a new bucket and leave the old one with its objects, so
# existing names must not change.
name="$(jq -r '.predictedResources[0].properties.properties.name' <<<"$SNAP")"
[[ "$name" == "contoso-radius-ah7gm5tdx4nzc" ]] ||
    fail "The Cloud Storage Recipe bucket name changed to $name, which would replace existing buckets"

# The longest prefix must still fit Cloud Storage's 63 characters.
long_prefix="$(printf 'a%.0s' {1..49})"
long="$(bucket_name contoso-dev ns-a "$ID" us-central1 "$long_prefix" data)" || fail "A 49-character prefix must work"
[[ "$long" =~ ^${long_prefix}-[a-z0-9]{13}$ && ${#long} -eq 63 ]] ||
    fail "The Cloud Storage Recipe bucket name $long must be the prefix, a hyphen, and 13 characters"

# Bad prefixes and an Environment without GCP must fail before any Google
# Cloud call, and say why.
for prefix in "$long_prefix"a Contoso googlebucket goog-x a.b; do
    message="$(snapshot_error contoso-dev ns-a "$ID" us-central1 "$prefix" data)" ||
        fail "The Cloud Storage Recipe must reject the bucket name prefix $prefix"
    [[ "$message" == *"Set bucketNamePrefix on the gcp-kubernetes Recipe Pack"* ]] ||
        fail "The Cloud Storage Recipe must say why it rejects the prefix $prefix: $message"
done
message="$(snapshot_error "" ns-a "$ID" us-central1 contoso-radius data)" ||
    fail "The Cloud Storage Recipe must fail in an Environment without Google Cloud"
[[ "$message" == *"needs an Environment with a Google Cloud project and region"* ]] ||
    fail "The Cloud Storage Recipe must say it needs a Google Cloud Environment: $message"

# Radius resource IDs repeat across installations, so names must also hash
# the project and the Environment's Kubernetes namespace. Moving a `-` across
# the boundary between them must change the name too.
expect_other_name() {
    local other
    other="$(bucket_name "$1" "$2" "$3" us-central1 contoso-radius data)" || exit 1
    [[ "$other" != "$name" ]] ||
        fail "The Cloud Storage Recipe bucket name must hash the project, namespace, and resource ID: $* also gives $name"
}
expect_other_name contoso-prod ns-a "$ID"
expect_other_name contoso-dev ns-b "$ID"
expect_other_name contoso-dev ns-a "${ID}2"
expect_other_name contoso dev-ns-a "$ID"
expect_other_name contoso-dev-ns a "$ID"

# Changing containerName or the region must keep the name. Radius wouldn't
# delete the old bucket, and Cloud Storage can't move one.
same="$(bucket_name contoso-dev ns-a "$ID" us-central1 contoso-radius other)" || exit 1
[[ "$same" == "$name" ]] || fail "The Cloud Storage Recipe bucket name must not depend on containerName"
same="$(bucket_name contoso-dev ns-a "$ID" us-east1 contoso-radius data)" || exit 1
[[ "$same" == "$name" ]] || fail "The Cloud Storage Recipe bucket name must not depend on the region"

# The gcp-kubernetes pack must pass every required Recipe parameter and
# nothing the Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Storage/objectStorage" "$TEMPLATE"

echo "Cloud Storage object storage Recipe and pack parameter contract test passed"
