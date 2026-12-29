#!/bin/bash

set -euo pipefail

# CI deploys no Google Cloud Recipes, so evaluate this one with `bicep
# snapshot` and check the wiring a deploy would otherwise catch. The Recipe
# calls the Kubernetes Recipe as a module, so evaluate copies of both in a
# scratch directory.
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/gcp-kubernetes/gcp-kubernetes.bicep"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/containers-gcp-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/recipes"
cp -R "$TEST_DIR/../recipes/gcp" "$TEST_DIR/../recipes/kubernetes" "$WORK_DIR/recipes/"
RECIPE="$WORK_DIR/recipes/gcp/bicep/gcp-kubernetes-containers.bicep"
TEMPLATE=$("$BICEP" build --stdout "$RECIPE")
PROVIDER=projects/123456789012/locations/global/workloadIdentityPools/radius/providers/kind

fail() {
    echo "$1" >&2
    exit 1
}

# Writes parameters for a Recipe file name, a workload identity provider, and
# extra parameter lines. The containers resource has an app container that
# sets GOOGLE_CLOUD_PROJECT itself, an init container, and a volume.
write_params() {
    local recipe="$1" provider="$2" extra="${3:-}" provider_param=""
    [[ -z "$provider" ]] || provider_param="param workloadIdentityProvider = '$provider'"
    cat >"$WORK_DIR/recipes/$recipe.bicepparam" <<EOF
using './$(basename "$recipe").bicep'
param context = {
  application: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app', name: 'app' }
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test', name: 'test' }
  clouds: { gcp: { scope: '/planes/gcp/gcp/projects/contoso-dev/locations/us-central1', project: 'contoso-dev', location: 'us-central1' } }
  runtime: { kubernetes: { namespace: 'ns-a' } }
  resource: {
    id: '/planes/radius/local/resourceGroups/test/providers/Radius.Compute/containers/Web'
    name: 'Web'
    type: 'Radius.Compute/containers'
    connections: { store: { properties: { endpoint: 'https://storage.googleapis.com' } } }
    properties: {
      environment: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test'
      connections: { store: { source: '/planes/radius/local/resourceGroups/test/providers/Radius.Storage/objectStorage/store' } }
      containers: {
        main: { image: 'app', env: { GOOGLE_CLOUD_PROJECT: { value: 'other' } }, volumeMounts: [ { volumeName: 'scratch', mountPath: '/scratch' } ] }
        setup: { image: 'setup', initContainer: true }
      }
      volumes: { scratch: { emptyDir: {} } }
    }
  }
}
$provider_param
$extra
EOF
}

# Prints the snapshot of a Recipe for the arguments of write_params.
snapshot() {
    local recipe="$1"
    write_params "$@"
    rm -f "$WORK_DIR/recipes/$recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/recipes/$recipe.bicepparam" --mode Overwrite >/dev/null 2>"$WORK_DIR/error.txt" || return 1
    cat "$WORK_DIR/recipes/$recipe.snapshot.json"
}

GCP=gcp/bicep/gcp-kubernetes-containers
SNAP="$(snapshot "$GCP" "$PROVIDER")" || fail "The Google Cloud containers Recipe failed to evaluate: $(cat "$WORK_DIR/error.txt")"

# The pods run as their own service account. Its projected token has the
# provider's default allowed audience, and the credential configuration in
# the ConfigMap reads that token where the pod mounts it. Every container,
# init containers too, finds the configuration through
# GOOGLE_APPLICATION_CREDENTIALS, and a variable the container sets wins.
jq -e --arg provider "$PROVIDER" '
  (.predictedResources[] | select(.type == "core/ConfigMap@v1")) as $cm |
  ($cm.properties.data["credential-configuration.json"] | fromjson) as $config |
  (.predictedResources[] | select(.type == "apps/Deployment@v1") | .properties.spec.template.spec) as $pod |
  ($pod.volumes | map(select(.name == "radius-gcp-token"))[0].projected.sources[0].serviceAccountToken) as $token |
  (.predictedResources | map(.type) | sort) == ["apps/Deployment@v1", "core/ConfigMap@v1", "core/ServiceAccount@v1"] and
  (.predictedResources[] | select(.type == "core/ServiceAccount@v1") | .properties.metadata.name) == "radius-app-web" and
  ($cm.properties.metadata | .name == "radius-app-web-gcp" and .namespace == "ns-a") and
  ($config | .type == "external_account" and
    .audience == "//iam.googleapis.com/" + $provider and
    .subject_token_type == "urn:ietf:params:oauth:token-type:jwt" and
    .token_url == "https://sts.googleapis.com/v1/token" and
    .credential_source.format.type == "text") and
  $pod.serviceAccountName == "radius-app-web" and
  $token.audience == "https://iam.googleapis.com/" + $provider and
  $token.expirationSeconds == 3600 and
  ($pod.volumes | map(select(.name == "radius-gcp-credentials"))[0].configMap.name) == "radius-app-web-gcp" and
  ($pod.volumes | map(.name) | index("scratch")) != null and
  ([$pod.containers[], $pod.initContainers[]] | length) == 2 and
  all($pod.containers[], $pod.initContainers[];
    (.volumeMounts | map(select(.name == "radius-gcp-token"))[0].mountPath + "/" + $token.path) == $config.credential_source.file and
    ((.volumeMounts | map(select(.name == "radius-gcp-credentials"))[0].mountPath + "/credential-configuration.json") as $path |
      (.env | map(select(.name == "GOOGLE_APPLICATION_CREDENTIALS"))) == [{name: "GOOGLE_APPLICATION_CREDENTIALS", value: $path}])) and
  ($pod.containers[0] | (.env | map(select(.name == "GOOGLE_CLOUD_PROJECT")) == [{name: "GOOGLE_CLOUD_PROJECT", value: "other"}]) and
    (.volumeMounts | map(.name) | index("scratch")) != null) and
  ($pod.initContainers[0].env | map(select(.name == "GOOGLE_CLOUD_PROJECT")) == [{name: "GOOGLE_CLOUD_PROJECT", value: "contoso-dev"}])
' <<<"$SNAP" >/dev/null ||
    fail "Every container must get Google credentials from its own service account's token through the ConfigMap's credential configuration"

# Radius deletes the ConfigMap with the resource only if the result lists it.
jq -e '
  (.outputs.result.value | contains("variables(\u0027credentialsResource\u0027)")) and
  (.variables.credentialsResource | contains("/providers/core/ConfigMap/{1}\u0027, variables(\u0027namespace\u0027), variables(\u0027configMapName\u0027)"))
' <<<"$TEMPLATE" >/dev/null ||
    fail "The Google Cloud containers Recipe must return the ConfigMap in its resources"

# On GKE the metadata server gives credentials, so the Recipe adds only the
# service account and the project.
SNAP="$(snapshot "$GCP" "")" || fail "The Google Cloud containers Recipe failed to evaluate without a provider"
jq -e '
  (.predictedResources[] | select(.type == "apps/Deployment@v1") | .properties.spec.template.spec) as $pod |
  (.predictedResources | map(.type) | sort) == ["apps/Deployment@v1", "core/ServiceAccount@v1"] and
  $pod.serviceAccountName == "radius-app-web" and
  ($pod.volumes | map(.name)) == ["scratch"] and
  ([$pod.containers[], $pod.initContainers[]] | all(.env | map(.name) | index("GOOGLE_APPLICATION_CREDENTIALS") == null)) and
  ($pod.initContainers[0].env | map(select(.name == "GOOGLE_CLOUD_PROJECT")) == [{name: "GOOGLE_CLOUD_PROJECT", value: "contoso-dev"}])
' <<<"$SNAP" >/dev/null || fail "Without a workload identity provider the Recipe must add only the service account and GOOGLE_CLOUD_PROJECT"

# A malformed provider must fail before any change, and say why.
for provider in projects/123456789012/locations/global/workloadIdentityPools/radius \
    projects//locations/global/workloadIdentityPools/radius/providers/kind \
    projects/123456789012/locations/us/workloadIdentityPools/radius/providers/kind \
    "//iam.googleapis.com/$PROVIDER" kind; do
    if snapshot "$GCP" "$provider" >/dev/null; then
        fail "The Google Cloud containers Recipe must reject the provider $provider"
    fi
    grep -q "Set workloadIdentityProvider on the gcp-kubernetes Recipe Pack" "$WORK_DIR/error.txt" ||
        fail "The Google Cloud containers Recipe must say why it rejects $provider: $(cat "$WORK_DIR/error.txt")"
done

# The Kubernetes Recipe keeps what a container or a connection sets when a
# wrapping Recipe adds a variable with the same name.
KUBE=kubernetes/bicep/kubernetes-containers
SNAP="$(snapshot "$KUBE" "" "param extraEnv = [
  { name: 'CONNECTION_STORE_ENDPOINT', value: 'extra' }
  { name: 'GOOGLE_CLOUD_PROJECT', value: 'extra' }
  { name: 'EXTRA', value: 'extra' }
]")" || fail "The Kubernetes containers Recipe failed to evaluate with extraEnv: $(cat "$WORK_DIR/error.txt")"
jq -e '
  (.predictedResources[] | select(.type == "apps/Deployment@v1") | .properties.spec.template.spec.containers[0].env) as $env |
  ($env | map(select(.name == "CONNECTION_STORE_ENDPOINT")) == [{name: "CONNECTION_STORE_ENDPOINT", value: "https://storage.googleapis.com"}]) and
  ($env | map(select(.name == "GOOGLE_CLOUD_PROJECT")) == [{name: "GOOGLE_CLOUD_PROJECT", value: "other"}]) and
  ($env | map(select(.name == "EXTRA")) == [{name: "EXTRA", value: "extra"}])
' <<<"$SNAP" >/dev/null || fail "extraEnv must not replace a variable that the container or a connection sets"

# The gcp-kubernetes pack must pass every required Recipe parameter and
# nothing the Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Compute/containers" "$TEMPLATE"

echo "Google Cloud containers Recipe and pack parameter contract test passed"
