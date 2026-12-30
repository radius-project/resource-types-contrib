#!/bin/bash

set -euo pipefail

# Evaluate the Scaleway Recipes with `bicep snapshot` and check what a deploy
# would send and return, without a Scaleway account. The scaleway Bicep
# extension isn't published yet, so SCALEWAY_BICEP_EXTENSION names a package of
# it, such as the one `rad cloud install` writes.
REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
: "${SCALEWAY_BICEP_EXTENSION:?Set SCALEWAY_BICEP_EXTENSION to the scaleway Bicep extension package (.tgz)}"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/scaleway-recipes-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$SCALEWAY_BICEP_EXTENSION" "$WORK_DIR/scaleway.tgz"
echo '{"experimentalFeaturesEnabled": {"ociEnabled": true}, "extensions": {"scaleway": "./scaleway.tgz"}}' >"$WORK_DIR/bicepconfig.json"
cp "$REPO_ROOT/Storage/objectStorage/recipes/scaleway/bicep/scaleway-objectstorage.bicep" \
    "$REPO_ROOT/Messaging/queues/recipes/scaleway/bicep/scaleway-queues.bicep" "$WORK_DIR/"

fail() {
    echo "$1" >&2
    exit 1
}

# Prints the snapshot of a Recipe for a project, namespace, and resource. An
# empty project leaves the Environment without Scaleway.
snapshot() {
    local recipe="$1" project="$2" namespace="$3" resource="$4" clouds=""
    [[ -z "$project" ]] || clouds="clouds: { scaleway: { scope: '/planes/scaleway/scaleway/projects/$project/regions/fr-par', project: '$project', region: 'fr-par' } }"
    cat >"$WORK_DIR/$recipe.bicepparam" <<EOF
using './$recipe.bicep'
param context = {
  application: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app', name: 'My-App' }
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test', name: 'test' }
  $clouds
  runtime: { kubernetes: { namespace: '$namespace' } }
  resource: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Test/things/$resource', name: '$resource', properties: {} }
}
EOF
    rm -f "$WORK_DIR/$recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/$recipe.bicepparam" --mode Overwrite >/dev/null 2>"$WORK_DIR/error.txt" || return 1
    cat "$WORK_DIR/$recipe.snapshot.json"
}

BUCKET="$(snapshot scaleway-objectstorage project-a ns-a Uploads)" || fail "The objectStorage Recipe failed: $(cat "$WORK_DIR/error.txt")"
jq -e '
  (.predictedResources | length) == 1 and
  (.predictedResources[0] | .type == "Scaleway.ObjectStorage/Bucket@v1" and .properties.alias == .properties.properties.name and
    (.properties.properties.name | test("^radius-[a-z0-9]{13}$")) and
    .properties.properties.tags == {"radapp-io-application": "my-app", "radapp-io-environment": "test", "radapp-io-resource": "uploads"})
' <<<"$BUCKET" >/dev/null || fail "The objectStorage Recipe must create one bucket, named and tagged after its resource"
"$BICEP" build --stdout "$WORK_DIR/scaleway-objectstorage.bicep" | jq -e '
  .outputs.result.value | (has("secrets") | not) and .values.protocol == "s3" and
  (.values | keys) == ["containerName", "endpoint", "protocol", "region"] and
  .values.containerName == "[variables(\u0027bucketName\u0027)]"
' >/dev/null || fail "The objectStorage Recipe must return the bucket's name, endpoint, region, and protocol, and no keys"

QUEUE="$(snapshot scaleway-queues project-a ns-a Jobs)" || fail "The queues Recipe failed: $(cat "$WORK_DIR/error.txt")"
jq -e '
  (.predictedResources | length) == 1 and
  (.predictedResources[0] | .type == "Scaleway.Queues/Queue@v1" and .properties.alias == .properties.properties.name and
    (.properties.properties.name | test("^radius-jobs-[a-z0-9]{13}$")))
' <<<"$QUEUE" >/dev/null || fail "The queues Recipe must create one queue, named after its resource"
"$BICEP" build --stdout "$WORK_DIR/scaleway-queues.bicep" | jq -e '
  .outputs.result.value | (has("secrets") | not) and .values.protocol == "sqs" and
  .values.queueName == .values.subscriptionName and (.values.queueName | test("properties.url"))
' >/dev/null || fail "The queues Recipe must return the queue's URL for both names, and no keys"

# Radius resource IDs repeat across Environments and installations, so names
# must also depend on the project and the Environment's namespace.
for recipe in scaleway-objectstorage scaleway-queues; do
    names="$(for other in "project-a ns-a Jobs" "project-b ns-a Jobs" "project-a ns-b Jobs" "project-a ns-a Jobs2"; do
        # shellcheck disable=SC2086 # Each entry is a list of arguments.
        snapshot "$recipe" $other | jq -r '.predictedResources[0].properties.properties.name'
    done | sort -u | wc -l)"
    [[ "$names" -eq 4 ]] || fail "The $recipe name must hash the project, namespace, and resource ID"

    if snapshot "$recipe" "" ns-a Jobs >/dev/null; then
        fail "The $recipe Recipe must fail in an Environment without Scaleway"
    fi
    grep -q "needs an Environment with a Scaleway project and region" "$WORK_DIR/error.txt" ||
        fail "The $recipe Recipe must say it needs a Scaleway Environment: $(cat "$WORK_DIR/error.txt")"
done

# The pack must pass every required Recipe parameter and nothing a Recipe does
# not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK="$(rtc_build_recipe_pack "$REPO_ROOT/recipe-packs/scaleway-kubernetes/scaleway-kubernetes.bicep")"
rtc_check_recipe_pack_params "$PACK" "Radius.Storage/objectStorage" "$("$BICEP" build --stdout "$WORK_DIR/scaleway-objectstorage.bicep")"
rtc_check_recipe_pack_params "$PACK" "Radius.Messaging/queues" "$("$BICEP" build --stdout "$WORK_DIR/scaleway-queues.bicep")"

echo "Scaleway Recipes and pack test passed"
