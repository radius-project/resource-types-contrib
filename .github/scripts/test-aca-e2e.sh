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

# =============================================================================
# End-to-end test of the Azure Container Apps Recipe Pack, for CI and laptops.
#
# Creates a new resource group tagged with this run's owner, an ACA environment
# inside it, and a disposable kind cluster with Radius. Deploys the ACA pack,
# runs the Recipe Pack entry tests and the lifecycle checks in
# aca-e2e-checks.sh, then deletes the group (only if it carries this run's tag)
# and the cluster on exit, including on failure or interrupt, and confirms the
# group is gone. Set KEEP_RESOURCES=1 to keep everything for debugging.
#
# Required: AZURE_SUBSCRIPTION_ID, AZURE_TENANT_ID, AZURE_CLIENT_ID,
#           AZURE_LOCATION, and either AZURE_CLIENT_SECRET (laptop, service
#           principal) or TEST_AZURE_OIDC_JSON (CI, workload identity).
# Optional: AZURE_RESOURCE_GROUP (must not exist; default ns-aca-<random>),
#           RTC_ACA_RUN_OWNER (ownership tag; default random),
#           RTC_ACA_USE_PUBLISHED_PACK=true to use the pack's published
#           Recipes instead of building them locally, KEEP_RESOURCES=1.
#
# Usage: test-aca-e2e.sh            run the test
#        test-aca-e2e.sh --cleanup  delete AZURE_RESOURCE_GROUP if it carries
#                                   RTC_ACA_RUN_OWNER's tag
# =============================================================================

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly REPO_ROOT
: "${AZURE_SUBSCRIPTION_ID:?Set AZURE_SUBSCRIPTION_ID}"

# Delete the group only if this run created it, and confirm it is gone.
cleanup_group() {
    local exists owner
    exists="$(timeout 30s az group exists --name "$AZURE_RESOURCE_GROUP" \
        --subscription "$AZURE_SUBSCRIPTION_ID" --output tsv)" || return 1
    case "$exists" in
        false)
            echo "Resource group $AZURE_RESOURCE_GROUP does not exist."
            return 0
            ;;
        true) ;;
        *)
            echo "Error: could not determine whether $AZURE_RESOURCE_GROUP exists." >&2
            return 1
            ;;
    esac
    owner="$(timeout 30s az group show --name "$AZURE_RESOURCE_GROUP" \
        --subscription "$AZURE_SUBSCRIPTION_ID" --query tags.rtcAcaRun --output tsv)" || return 1
    if [[ "$owner" != "$RTC_ACA_RUN_OWNER" ]]; then
        echo "Error: refusing to delete $AZURE_RESOURCE_GROUP; it does not carry this run's rtcAcaRun tag." >&2
        return 1
    fi
    bash "$REPO_ROOT/.github/scripts/cleanup-azure-resources.sh"
}

if [[ "${1:-}" == --cleanup ]]; then
    : "${AZURE_RESOURCE_GROUP:?Set AZURE_RESOURCE_GROUP}"
    : "${RTC_ACA_RUN_OWNER:?Set RTC_ACA_RUN_OWNER}"
    cleanup_group
    exit
fi
[[ $# -eq 0 ]] || { echo "Usage: $0 [--cleanup]" >&2; exit 1; }

: "${AZURE_TENANT_ID:?Set AZURE_TENANT_ID}"
: "${AZURE_CLIENT_ID:?Set AZURE_CLIENT_ID}"
: "${AZURE_LOCATION:?Set AZURE_LOCATION}"
if [[ -z "${TEST_AZURE_OIDC_JSON:-}" ]]; then
    : "${AZURE_CLIENT_SECRET:?Set AZURE_CLIENT_SECRET for your service principal, or TEST_AZURE_OIDC_JSON in CI}"
fi
case "${RTC_ACA_USE_PUBLISHED_PACK:-false}" in
    true | false) ;;
    *) echo "Error: RTC_ACA_USE_PUBLISHED_PACK must be true or false." >&2; exit 1 ;;
esac
if ((BASH_VERSINFO[0] < 5)); then
    echo "Error: run with Bash 5 or later (on macOS, install bash with Homebrew)." >&2
    exit 1
fi
for tool in az curl docker helm jq kind kubectl node openssl rad timeout; do
    command -v "$tool" >/dev/null || { echo "Error: $tool is required." >&2; exit 1; }
done

tmp="$(mktemp -d)"
export AZURE_RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-ns-aca-${tmp##*.}}"
AZURE_RESOURCE_GROUP="${AZURE_RESOURCE_GROUP,,}"
export RTC_ACA_RUN_OWNER="${RTC_ACA_RUN_OWNER:-${tmp##*/}}"
export KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-ns-aca}"
cluster_started=false
group_started=false

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
    local status=$? registry pod
    trap - EXIT
    if [[ "${KEEP_RESOURCES:-0}" == 1 ]]; then
        echo "KEEP_RESOURCES=1: kept everything. Delete it with:"
        [[ "$group_started" != true ]] ||
            echo "  AZURE_SUBSCRIPTION_ID=$AZURE_SUBSCRIPTION_ID AZURE_RESOURCE_GROUP=$AZURE_RESOURCE_GROUP RTC_ACA_RUN_OWNER=$RTC_ACA_RUN_OWNER $0 --cleanup"
        [[ "$cluster_started" != true ]] ||
            echo "  kind delete cluster --name $KIND_CLUSTER_NAME && docker rm -f reciperegistry"
        echo "  rm -rf $tmp"
        exit "$status"
    fi
    if ((status != 0)) && [[ "$cluster_started" == true ]]; then
        echo "==> Radius logs for the failed run"
        # Diagnostics are best effort; the cluster may be the thing that failed.
        for pod in $(kubectl get pods -n radius-system -o name || true); do
            kubectl logs "$pod" -n radius-system --all-containers --tail=200 --prefix || true
        done
    fi
    if [[ "$group_started" == true ]] && ! cleanup_group; then
        echo "Error: deletion of $AZURE_RESOURCE_GROUP was not confirmed." >&2
        status=1
    fi
    if [[ "$cluster_started" == true ]]; then
        kind delete cluster --name "$KIND_CLUSTER_NAME" || status=1
        if ! registry="$(docker ps -aq --filter name='^/reciperegistry$')"; then
            status=1
        elif [[ -n "$registry" ]]; then
            docker rm -f "$registry" >/dev/null || status=1
        fi
    fi
    cd "$REPO_ROOT" || status=1
    rm -rf -- "$tmp" || status=1
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Cleanup deletes the cluster and registry, so refuse to start if either exists.
clusters="$(kind get clusters)"
registry="$(docker ps -aq --filter name='^/reciperegistry$')"
if grep -Fxq "$KIND_CLUSTER_NAME" <<<"$clusters" || [[ -n "$registry" ]]; then
    echo "Error: the $KIND_CLUSTER_NAME kind cluster and the reciperegistry container must not already exist." >&2
    exit 1
fi

# Work in a copy so building types and Recipes does not touch the checkout, and
# use a private kubeconfig, rad config and Azure CLI login.
mkdir -p "$tmp/bin" "$tmp/.github" "$tmp/Compute" "$tmp/recipe-packs"
ln -s "$REPO_ROOT/.github/scripts" "$tmp/.github/scripts"
cp -R "$REPO_ROOT/Compute/containers" "$REPO_ROOT/Compute/routes" "$tmp/Compute/"
cp -R "$REPO_ROOT/recipe-packs/azure-aca" "$tmp/recipe-packs/"
export KUBECONFIG="$tmp/kubeconfig"
export RTC_ACA_RAD RTC_ACA_RAD_CONFIG="$tmp/radius.yaml"
RTC_ACA_RAD="$(command -v rad)"
cat >"$tmp/bin/rad" <<'EOF'
#!/bin/bash
exec "$RTC_ACA_RAD" --config "$RTC_ACA_RAD_CONFIG" "$@"
EOF
chmod +x "$tmp/bin/rad"
export PATH="$tmp/bin:$PATH"
cd "$tmp"

if [[ -z "${TEST_AZURE_OIDC_JSON:-}" ]]; then
    export AZURE_CONFIG_DIR="$tmp/azure"
    az login --service-principal --username "$AZURE_CLIENT_ID" \
        --password="$AZURE_CLIENT_SECRET" --tenant "$AZURE_TENANT_ID" --output none
fi
if [[ "$(timeout 30s az group exists --name "$AZURE_RESOURCE_GROUP" \
    --subscription "$AZURE_SUBSCRIPTION_ID" --output tsv)" != false ]]; then
    echo "Error: $AZURE_RESOURCE_GROUP already exists; this test only uses a group it creates." >&2
    exit 1
fi

echo "==> Creating resource group $AZURE_RESOURCE_GROUP in $AZURE_LOCATION"
group_started=true
timeout 120s az group create --name "$AZURE_RESOURCE_GROUP" --subscription "$AZURE_SUBSCRIPTION_ID" \
    --location "$AZURE_LOCATION" --output none \
    --tags "creationTime=$(date +%s)" "rtcAcaRun=$RTC_ACA_RUN_OWNER"
AZURE_ACA_ENVIRONMENT_ID="$(timeout 20m bash .github/scripts/aca-environment.sh create)"
export AZURE_ACA_ENVIRONMENT_ID

echo "==> Creating kind cluster $KIND_CLUSTER_NAME with Radius"
cluster_started=true
if [[ -n "${TEST_AZURE_OIDC_JSON:-}" ]]; then
    bash .github/scripts/create-cluster.sh
else
    # Without AZURE_TENANT_ID the cluster skips workload identity; the
    # service principal credential is registered below instead.
    env -u AZURE_TENANT_ID bash .github/scripts/create-cluster.sh
fi
bash .github/scripts/verify-ucp-readiness.sh
bash .github/scripts/create-workspace.sh
if [[ -n "${TEST_AZURE_OIDC_JSON:-}" ]]; then
    AZURE_ENVIRONMENT_NAME=default bash .github/scripts/configure-azure-provider.sh
else
    rad env update default --azure-subscription-id "$AZURE_SUBSCRIPTION_ID" \
        --azure-resource-group "$AZURE_RESOURCE_GROUP"
    rad credential register azure sp --tenant-id "$AZURE_TENANT_ID" \
        --client-id "$AZURE_CLIENT_ID" --client-secret "$AZURE_CLIENT_SECRET"
fi

echo "==> Deploying the ACA Recipe Pack"
bash .github/scripts/build-resource-type.sh Compute/containers
bash .github/scripts/build-resource-type.sh Compute/routes
bash .github/scripts/update-bicepconfig.sh
if [[ "${RTC_ACA_USE_PUBLISHED_PACK:-false}" == true ]]; then
    bash .github/scripts/deploy-all-checked-in-recipe-packs.sh azure-aca
else
    RECIPE_PACK_USE_LOCAL_RECIPES=true bash .github/scripts/deploy-all-checked-in-recipe-packs.sh azure-aca
fi

bash .github/scripts/test-all-recipe-pack-entries.sh azure-aca
bash .github/scripts/aca-e2e-checks.sh
