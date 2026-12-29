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
# Runs test-direct-module-recipe.sh for every direct-module Resource Type
# across every checked-in Recipe Pack targeting a platform group. Retained as
# a compatibility command for focused direct-module checks; the nightly
# workflow uses test-all-recipe-pack-entries.sh. This script assumes
# deploy-all-checked-in-recipe-packs.sh has already deployed the group's packs.
# Each pack is activated before its mappings are tested.
#
# A type in two packs is tested twice: each pack can use a different mapping.
#
# Usage: ./test-all-direct-module-recipes.sh <platform-group> [workspace] [environment]
# Example: ./test-all-direct-module-recipes.sh azure default default
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$SCRIPT_DIR/lib-recipe-packs.sh"

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <platform-group> [workspace] [environment]" >&2
    exit 1
fi

platform_group="$1"
workspace_name="${2:-default}"
environment_name="${3:-default}"

pack_list="$(rtc_recipe_packs_for_platform_group "$platform_group")"
packs=()
if [[ -n "$pack_list" ]]; then
    mapfile -t packs <<<"$pack_list"
fi

if [[ ${#packs[@]} -eq 0 ]]; then
    echo "No checked-in recipe packs target platform group '$platform_group'; nothing to test."
    exit 0
fi

failures=0
tested=0
skipped=0

for pack_id in "${packs[@]}"; do
    direct_types="$(rtc_list_direct_module_types "$pack_id")"
    [[ -z "$direct_types" ]] && continue
    template="$(rtc_recipe_pack_template "$pack_id")"
    pack_name="$(rtc_recipe_pack_name "$template")"
    if [[ -z "$pack_name" ]]; then
        echo "Error: could not determine the recipe pack name in $template." >&2
        exit 1
    fi
    rad env update "$environment_name" --workspace "$workspace_name" --recipe-packs "$pack_name"

    while IFS= read -r resource_type_dir; do
        [[ -z "$resource_type_dir" ]] && continue
        if reason="$(rtc_recipe_pack_entry_skip_reason "$pack_id" "$resource_type_dir")"; then
            echo "==> SKIPPED: $resource_type_dir from pack '$pack_id': $reason"
            skipped=$((skipped + 1))
            continue
        fi
        tested=$((tested + 1))

        test_args=("$resource_type_dir" "$workspace_name" "$environment_name")
        if [[ "$resource_type_dir" == "Data/mySqlDatabases" ]]; then
            mysql_test_mode="connection-only"
            if rtc_recipe_pack_verifies_mysql_transport "$pack_id"; then
                mysql_test_mode="verify-transport"
            fi
            test_args+=("$mysql_test_mode")
        fi

        echo "=============================================================="
        echo "==> Direct-module test: $resource_type_dir (from pack '$pack_id')"
        echo "=============================================================="
        if RTC_TEST_PLATFORM="$platform_group" "$SCRIPT_DIR/test-direct-module-recipe.sh" "${test_args[@]}"; then
            test_status=0
        else
            test_status=$?
        fi
        if [[ "$test_status" -eq 77 ]]; then
            echo "==> SKIPPED: $resource_type_dir from pack '$pack_id': entry returned 77"
            tested=$((tested - 1))
            skipped=$((skipped + 1))
        elif [[ "$test_status" -ne 0 ]]; then
            echo "==> FAILED: $resource_type_dir" >&2
            failures=$((failures + 1))
        fi
    done <<<"$direct_types"
done

echo "=============================================================="
echo "==> Direct-module tests complete: $tested tested, $skipped skipped, $failures failed"
echo "=============================================================="

if [[ "$tested" -eq 0 && "$skipped" -eq 0 ]]; then
    echo "No direct-module Resource Types with test apps found for platform group '$platform_group'."
fi

if [[ "$tested" -eq 0 && "$skipped" -gt 0 && "$failures" -eq 0 ]]; then
    exit 77
fi

[[ "$failures" -eq 0 ]]
