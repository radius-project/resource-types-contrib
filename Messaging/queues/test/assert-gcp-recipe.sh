#!/bin/bash

set -euo pipefail

# Evaluate the Pub/Sub queues Recipe with `bicep snapshot` and check what a
# deploy would send and return, without a Google Cloud project. The gcp Bicep
# extension isn't published yet, so GCP_BICEP_EXTENSION names a package of it,
# such as the one `bicep publish-extension` builds from the Radius GCP types.
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep"
: "${GCP_BICEP_EXTENSION:?Set GCP_BICEP_EXTENSION to the gcp Bicep extension package (.tgz) or its OCI reference}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/queues-gcp-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$TEST_DIR/../recipes/gcp/bicep/gcp-pubsub-queues.bicep" "$WORK_DIR/recipe.bicep"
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

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Messaging/queues/Jobs

# Writes the parameters for a project, namespace, resource ID, and prefix. An
# empty project leaves the Environment without GCP.
write_params() {
    local project="$1" namespace="$2" resource_id="$3" prefix="$4" gcp=""
    [[ -z "$project" ]] || gcp="clouds: { gcp: { scope: '/planes/gcp/gcp/projects/$project/locations/us-central1', project: '$project', location: 'us-central1' } }"
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.bicep'
param context = {
  application: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app', name: 'My-App' }
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test', name: 'test' }
  $gcp
  runtime: { kubernetes: { namespace: '$namespace' } }
  resource: {
    id: '$resource_id'
    name: '${resource_id##*/}'
    properties: {}
  }
}
param namePrefix = '$prefix'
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

# Prints the topic name after checking that the outputs name the topic and
# its subscription.
topic_name() {
    local snap name
    snap="$(snapshot "$@")" || return 1
    name="$(jq -r '.predictedResources[] | select(.type == "GCP.PubSub/Topic@v1") | .properties.properties.name' <<<"$snap")"
    jq -e --arg name "$name" --arg project "$1" '
      .outputs.result.values.queueName == "projects/\($project)/topics/\($name)" and
      .outputs.result.values.subscriptionName == "projects/\($project)/subscriptions/\($name)-sub"
    ' <<<"$snap" >/dev/null ||
        { echo "The queues Recipe must return the full names of its topic $name and subscription" >&2; return 1; }
    echo "$name"
}

SNAP="$(snapshot contoso-dev ns-a "$ID" contoso-radius)" || fail "The queues Recipe failed to evaluate"

# One labeled topic and one subscription to it, keyed by their names. The
# subscription refers to the topic by its full name, which UCP reads from the
# topic, so the subscription waits for the topic.
jq -e '
  (.predictedResources[] | select(.type == "GCP.PubSub/Topic@v1") | .properties.properties.name) as $topic |
  (.predictedResources | length) == 2 and
  (.predictedResources | map(.type) | sort) == ["GCP.PubSub/Subscription@v1", "GCP.PubSub/Topic@v1"] and
  all(.predictedResources[]; .properties.alias == .properties.properties.name and
    .properties.properties.labels == {"radapp-io-application": "my-app", "radapp-io-environment": "test", "radapp-io-resource": "jobs"}) and
  (.predictedResources[] | select(.type == "GCP.PubSub/Subscription@v1") | .properties.properties |
    .name == $topic + "-sub" and .ackDeadlineSeconds == 20)
' <<<"$SNAP" >/dev/null || fail "The queues Recipe must create one labeled topic and one subscription to it with a 20-second ack deadline"
jq -e '.resources.subscription.properties.properties.topic == "[reference(\u0027topic\u0027).properties.id]"' <<<"$TEMPLATE" >/dev/null ||
    fail "The subscription must name the topic by the full name UCP reads from it"

# Apps reach Pub/Sub with workload identity, so the Recipe returns no keys.
jq -e '
  .outputs.result | (has("secrets") | not) and (has("resources") | not) and
  (.values | keys | sort) == ["protocol", "queueName", "subscriptionName"] and .values.protocol == "pubsub"
' <<<"$SNAP" >/dev/null || fail "The queues Recipe must return protocol, queueName, and subscriptionName, and no secrets"

# A different name makes the next deploy create a new topic and delete the old
# one with its messages, so existing names must not change.
name="$(topic_name contoso-dev ns-a "$ID" contoso-radius)" || exit 1
[[ "$name" == "contoso-radius-jobs-r35cvj6xg6h7y" ]] ||
    fail "The queues Recipe topic name changed to $name, which would replace existing topics"

# Bad prefixes and an Environment without GCP must fail before any Google
# Cloud call, and say why. Pub/Sub names must start with a letter.
for prefix in "$(printf 'a%.0s' {1..50})" Contoso 1contoso goog-x a.b ""; do
    message="$(snapshot_error contoso-dev ns-a "$ID" "$prefix")" ||
        fail "The queues Recipe must reject the name prefix '$prefix'"
    [[ "$message" == *"Set objectStorageBucketNamePrefix on the gcp-kubernetes Recipe Pack"* ]] ||
        fail "The queues Recipe must say why it rejects the prefix '$prefix': $message"
done
message="$(snapshot_error "" ns-a "$ID" contoso-radius)" ||
    fail "The queues Recipe must fail in an Environment without Google Cloud"
[[ "$message" == *"needs an Environment with a Google Cloud project and region"* ]] ||
    fail "The queues Recipe must say it needs a Google Cloud Environment: $message"

# Radius resource IDs repeat across Environments and installations, so names
# must also hash the project and the Environment's Kubernetes namespace.
expect_other_name() {
    local other
    other="$(topic_name "$1" "$2" "$3" contoso-radius)" || exit 1
    [[ "$other" != "$name" ]] ||
        fail "The queues Recipe topic name must hash the project, namespace, and resource ID: $* also gives $name"
}
expect_other_name contoso-prod ns-a "$ID"
expect_other_name contoso-dev ns-b "$ID"
expect_other_name contoso-dev ns-a "${ID}2"
expect_other_name contoso dev-ns-a "$ID"

# The gcp-kubernetes pack must pass every required Recipe parameter and
# nothing the Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Messaging/queues" "$TEMPLATE"

echo "Pub/Sub queues Recipe and pack parameter contract test passed"
