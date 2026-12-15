#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$script_dir/lib-recipe-packs.sh"
# shellcheck source=.github/scripts/lib-sqlserver-eula.sh
source "$script_dir/lib-sqlserver-eula.sh"
export RTC_TEST_PLATFORM=kubernetes RTC_MANAGED_CLUSTER_TESTS=1
export RTC_RECIPE_REGISTRY=reciperegistry.radius-recipe-registry.svc.cluster.local:5000

types="$(bash "$script_dir/managed-kubernetes-preflight.sh")"
packs="$(rtc_recipe_packs_for_platform_group kubernetes)"
[[ "${GITHUB_REPOSITORY:-}" == radius-project/resource-types-contrib &&
    "${GITHUB_RUN_ID:-}" =~ ^[0-9]+$ && "${GITHUB_RUN_ATTEMPT:-}" =~ ^[0-9]+$ ]] || {
    echo "Error: managed pack tests require a GitHub run identity." >&2; exit 1;
}
marker="$(kubectl get configmap rtc-managed-cluster-owner --namespace kube-system -o json)"
jq -e --arg owner "$GITHUB_REPOSITORY/$GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT" \
    '.data.owner == $owner' <<<"$marker" >/dev/null || {
    echo "Error: current Kubernetes context is not owned by this test run." >&2; exit 1;
}

tmp="$(mktemp -d "$RTC_REPO_ROOT/.rtc-managed-packs-XXXXXX")"
forward_pid=""
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n "$forward_pid" ]]; then
        kill "$forward_pid" 2>/dev/null || true
        wait "$forward_pid" 2>/dev/null || true
    fi
    rm -rf -- "$tmp"
    exit "$status"
}
trap cleanup EXIT

sqlserver_eula="$(rtc_read_sqlserver_eula)"
if [[ "$sqlserver_eula" == Y ]] && grep -Fxq Data/sqlServerDatabases <<<"$types"; then
    # This is the disposable, run-owned Environment, not a shared landing zone.
    rad env show default --output json >"$tmp/environment.json"
    jq -e '
        select(.properties | type == "object") |
        {location, tags, properties: (.properties | del(.provisioningState, .status))} |
        .properties.recipeParameters["Radius.Data/sqlServerDatabases"].sqlServerAcceptEula = "Y" |
        with_entries(select(.value != null))
    ' "$tmp/environment.json" >"$tmp/consented-environment.json"
    rad resource create Radius.Core/environments default -f "$tmp/consented-environment.json"
fi

# Register only selected missing types; all test apps need local extensions.
registered="$(rad resource-type list)"
while IFS= read -r type; do
    [[ -n "$type" ]] || continue
    if ! awk -v type="Radius.$type" '{for (i=1;i<=NF;i++) if ($i==type) found=1}
        END {exit !found}' <<<"$registered"; then
        bash "$script_dir/build-resource-type.sh" "$RTC_REPO_ROOT/$type"
    else
        rad bicep publish-extension -f "$RTC_REPO_ROOT/$type/${type##*/}.yaml" \
            --target "$RTC_REPO_ROOT/$type/${type##*/}.yaml-extension.tgz"
    fi
done <<<"$types"
bash "$script_dir/update-bicepconfig.sh"

deploy_and_test_pack() {
    local template="$1" required parameter value
    local -a parameters=()
    required="$(rtc_recipe_pack_required_params "$template")" || return
    while IFS= read -r parameter; do
        [[ -n "$parameter" ]] || continue
        value="$(rtc_recipe_pack_param_value "$parameter")" || return
        parameters+=(--parameters "$parameter=$value")
    done <<<"$required"
    rad deploy "$template" --group default --environment default "${parameters[@]}" &&
        bash "$script_dir/test-all-recipe-pack-entries.sh" kubernetes default default "$template"
}

if [[ "${RTC_MANAGED_SOURCE_MODE:-checkout}" == published ]]; then
    # Only extension schemas are built locally. Keep released Recipe sources.
    failures=0
    while IFS= read -r pack; do
        template="$(rtc_recipe_pack_template "$pack")"
        if ! deploy_and_test_pack "$template"; then
            echo "Error: released Kubernetes pack '$pack' failed." >&2
            failures=$((failures + 1))
        fi
    done <<<"$packs"
    [[ "$failures" == 0 ]]
    exit
fi

kubectl create namespace radius-recipe-registry
kubectl apply -n radius-recipe-registry -f "$RTC_REPO_ROOT/.github/build/recipe-registry.yaml"
kubectl rollout status deployment/reciperegistry -n radius-recipe-registry --timeout=180s
kubectl port-forward -n radius-recipe-registry service/reciperegistry 5000:5000 >"$tmp/registry-forward.log" 2>&1 &
forward_pid=$!
ready=false
for ((attempt=0; attempt<30; attempt++)); do
    if ! kill -0 "$forward_pid" 2>/dev/null; then
        cat "$tmp/registry-forward.log" >&2
        echo "Error: recipe registry port-forward stopped." >&2
        exit 1
    fi
    if curl --max-time 2 -fsS http://localhost:5000/v2/ >/dev/null 2>&1; then ready=true; break; fi
    sleep 2
done
[[ "$ready" == true ]] || { echo "Error: recipe registry is not ready." >&2; exit 1; }

# Build the module server before deploying any checked-in Terraform pack.
while IFS= read -r type; do
    [[ -n "$type" ]] || continue
    bash "$script_dir/build-terraform-recipe.sh" "$RTC_REPO_ROOT/$type/recipes/kubernetes/terraform"
done <<<"$types"
kubectl rollout status deployment/tf-module-server -n radius-test-tf-module-server --timeout=180s

failures=0
while IFS= read -r pack; do
    template="$(rtc_recipe_pack_template "$pack")"
    # Keep the committed Bicep mappings; change only repo-owned source transport.
    local_template="$tmp/$pack.bicep"
    if RECIPE_PACK_USE_LOCAL_RECIPES=true bash "$script_dir/prepare-local-recipe-pack.sh" "$template" "$local_template" &&
        deploy_and_test_pack "$local_template"; then
        echo "==> PASSED: $pack"
    else
        echo "Error: checked-in Kubernetes pack '$pack' failed." >&2
        failures=$((failures + 1))
    fi
done <<<"$packs"

terraform_pack="$tmp/managedterraform.bicep"
# The generator intentionally omits SQL Server when recorded consent is absent.
terraform_types="$types"
if [[ "$sqlserver_eula" != Y ]]; then
    terraform_types="$(sed '/^Data\/sqlServerDatabases$/d' <<<"$types")"
fi
RTC_RECIPE_PACK_TYPES="$terraform_types" RECIPE_PLATFORM_FILTER=kubernetes \
    bash "$script_dir/generate-recipe-pack.sh" "$RTC_REPO_ROOT" managedterraform "$terraform_pack"
if ! deploy_and_test_pack "$terraform_pack"; then
    failures=$((failures + 1))
fi
[[ "$failures" == 0 ]]
