#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$script_dir/lib-recipe-packs.sh"
# shellcheck source=.github/scripts/lib-sqlserver-eula.sh
source "$script_dir/lib-sqlserver-eula.sh"
sqlserver_eula="$(rtc_read_sqlserver_eula)"
source_mode="${RTC_MANAGED_SOURCE_MODE:-checkout}"
[[ "$source_mode" == checkout || "$source_mode" == published ]] || {
    echo "Error: managed source mode must be checkout or published." >&2; exit 1;
}

packs="$(rtc_recipe_packs_for_platform_group kubernetes)"
[[ -n "$packs" ]] || { echo "Error: no Kubernetes packs found." >&2; exit 1; }
types=""
while IFS= read -r pack; do
    pack_types="$(rtc_list_recipe_pack_types "$pack")"
    [[ -n "$pack_types" ]] || { echo "Error: pack '$pack' has no entries." >&2; exit 1; }
    template="$(rtc_recipe_pack_template "$pack")"
    required="$(rtc_recipe_pack_required_params "$template")"
    while IFS= read -r parameter; do
        [[ -n "$parameter" ]] || continue
        rtc_recipe_pack_param_value "$parameter" >/dev/null
    done <<<"$required"
    types+="$pack_types"$'\n'
done <<<"$packs"
types="$(printf '%s' "$types" | sed '/^$/d' | sort -u)"

failures=0
while IFS= read -r type; do
    type_root="$RTC_REPO_ROOT/$type"
    bicep_files=""
    if [[ -d "$type_root/recipes/kubernetes/bicep" ]]; then
        bicep_files="$(find "$type_root/recipes/kubernetes/bicep" -maxdepth 1 -type f -name '*.bicep')"
    fi
    if [[ "$source_mode" == checkout && ( -z "$bicep_files" || "$bicep_files" == *$'\n'* ) ]]; then
        echo "Error: expected one Kubernetes Bicep recipe for $type." >&2
        failures=$((failures + 1))
    fi
    if [[ "$source_mode" == checkout && ! -f "$type_root/recipes/kubernetes/terraform/main.tf" ]]; then
        echo "Error: missing Kubernetes Terraform backend for $type." >&2
        failures=$((failures + 1))
    fi
    if [[ ! -f "$type_root/${type##*/}.yaml" ]]; then
        echo "Error: missing resource type schema for $type." >&2
        failures=$((failures + 1))
    fi
    case "$type" in
        Compute/containerImages) continue ;;
        Data/sqlServerDatabases) [[ "$sqlserver_eula" == Y ]] || continue ;;
    esac
    if [[ ! -f "$type_root/test/app.bicep" ]]; then
        echo "Error: missing test/app.bicep for $type." >&2
        failures=$((failures + 1))
    fi
done <<<"$types"
[[ "$failures" == 0 ]] || exit 1
printf '%s\n' "$types"
