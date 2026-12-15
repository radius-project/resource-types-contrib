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
# Tests every runnable entry in every checked-in Recipe Pack for a platform
# group. Each pack is activated before its entries are deployed.
#
# Temporarily excluded entries are reported as explicit skips. Any other entry
# without test/app.bicep fails so nightly cannot silently lose coverage.
#
# Usage: ./test-all-recipe-pack-entries.sh <platform-group> [workspace] [environment] [pack-template]
# Example: ./test-all-recipe-pack-entries.sh azure default default
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "${RTC_RECIPE_PACK_LIBRARY:-$SCRIPT_DIR/lib-recipe-packs.sh}"
# shellcheck source=.github/scripts/lib-azure-postgres-test.sh
source "$SCRIPT_DIR/lib-azure-postgres-test.sh"
# shellcheck source=.github/scripts/lib-recipe-platform-filter.sh
source "$SCRIPT_DIR/lib-recipe-platform-filter.sh"
rtc_validate_openai_test_scope

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 <platform-group> [workspace] [environment]" >&2
    exit 1
fi

platform_group="$1"
workspace_name="${2:-default}"
environment_name="${3:-default}"
test_template="${4:-}"
entry_phase="${RTC_AZURE_PACK_ENTRY_PHASE:-all}"

if [[ "$platform_group" == azure && -n "${RTC_AZURE_SELECTION_FILE+x}" ]]; then
    case "$entry_phase" in
        all | postgres | unrelated | data-ai | remaining) ;;
        *) echo "Error: invalid Azure Recipe Pack entry phase '$entry_phase'." >&2; exit 1 ;;
    esac
elif [[ "$entry_phase" != all ]]; then
    echo "Error: Azure entry phases require a PostgreSQL selection file." >&2
    exit 1
fi

if [[ -n "$test_template" ]]; then
    [[ "$platform_group" == kubernetes ]] || {
        echo "Error: an explicit test pack template is supported only for Kubernetes." >&2; exit 1;
    }
    [[ -f "$test_template" ]] || { echo "Error: test pack template not found: $test_template" >&2; exit 1; }
    pack_list=template
else
    pack_list="$(rtc_recipe_packs_for_platform_group "$platform_group")"
fi
if [[ "$platform_group" == azure && -n "${RTC_AZURE_SELECTION_FILE+x}" &&
    "$entry_phase" == all ]]; then
    # Use the shared PostgreSQL deadline before unrelated cloud deployments.
    pack_list="$(awk '$0 == "azure-aks" {print; next}
        {rest = rest $0 ORS} END {printf "%s", rest}' <<<"$pack_list")"
fi
packs=()
if [[ -n "$pack_list" ]]; then
    mapfile -t packs <<<"$pack_list"
fi

if [[ ${#packs[@]} -eq 0 ]]; then
    echo "Error: no checked-in Recipe Packs target platform group '$platform_group'." >&2
    exit 1
fi

failures=0
tested=0
skipped=0
empty_packs=0

# Checks a cloud dependency immediately before its entry deploys, so a known
# provider capacity limit is reported as such instead of as a recipe failure.
preflight() {
    postgres_test_size=S
    postgres_deadline=""
    case "$platform_group:$1" in
        azure:Data/postgreSqlDatabases)
            rtc_validate_postgres_test_pack "$template" || return 1
            local location
            local -a subscription_args=()
            [[ -z "${AZURE_SUBSCRIPTION_ID:-}" ]] || subscription_args=(--subscription "$AZURE_SUBSCRIPTION_ID")
            if [[ -z "${AZURE_RESOURCE_GROUP:-}" ]] ||
                ! location=$(timeout --kill-after=5s 30s az group show --name "$AZURE_RESOURCE_GROUP" \
                    "${subscription_args[@]}" --query location --output tsv) ||
                [[ ! "$location" =~ ^[a-z0-9]+$ ]]; then
                echo "Error: PostgreSQL selection requires the existing resource group's region." >&2
                return 1
            fi
            postgres_deadline="${RTC_AZURE_TEST_STEP_DEADLINE_EPOCH:-$(( $(date +%s) + 1800 ))}"
            if [[ -n "${RTC_AZURE_SELECTION_FILE+x}" ]]; then
                RTC_POSTGRES_TEST_PHASE="recipe-pack:$pack_id" \
                    rtc_read_postgres_test_selection "$location" "$postgres_deadline" || return 1
            else
                # Never relocate an existing group or repeat the full region search.
                AZURE_LOCATION="$location" RTC_POSTGRES_TEST_SIZE=S \
                    RTC_POSTGRES_PROBE_ATTEMPTS=1 RTC_POSTGRES_PROBE_WAIT_SECONDS=0 \
                    RTC_POSTGRES_PROBE_CREATE_TIMEOUT_SECONDS=900 \
                    "$SCRIPT_DIR/probe-azure-postgres-capacity.sh" || return 1
            fi
            ;;
    esac
}

for pack_id in "${packs[@]}"; do
    if [[ -n "$test_template" ]]; then
        template="$test_template"
        selected_entries="$(rtc_recipe_pack_entries "$template")"
        resource_types="$(cut -f1 <<<"$selected_entries" | sed 's/^Radius\.//')"
    else
        template="$(rtc_recipe_pack_template "$pack_id")"
        resource_types="$(rtc_list_recipe_pack_types "$pack_id")"
    fi
    scoped_types=""
    while IFS= read -r resource_type_dir; do
        [[ -n "$resource_type_dir" ]] || continue
        if ! rtc_matches_openai_test_scope "$resource_type_dir" "$platform_group"; then
            continue
        fi
        is_aci=false
        if [[ "$pack_id" == azure-aci && "$resource_type_dir" == Compute/containers ]]; then
            is_aci=true
        fi
        if [[ "${RTC_ACI_TEST_SCOPE:-all}" == only && "$is_aci" != true ||
              "${RTC_ACI_TEST_SCOPE:-all}" == exclude && "$is_aci" == true ]]; then
            continue
        fi
        scoped_types+="$resource_type_dir"$'\n'
    done <<<"$resource_types"
    resource_types="${scoped_types%$'\n'}"
    if [[ "$platform_group" == azure && -n "${RTC_AZURE_SELECTION_FILE+x}" ]]; then
        case "$entry_phase" in
            all)
                resource_types="$(awk '$0 == "Data/postgreSqlDatabases" {print; next}
                    {rest = rest $0 ORS} END {printf "%s", rest}' <<<"$resource_types")"
                ;;
            postgres)
                resource_types="$(awk '$0 == "Data/postgreSqlDatabases" {print}' <<<"$resource_types")"
                ;;
            unrelated)
                resource_types="$(awk '$0 != "Data/postgreSqlDatabases" {print}' <<<"$resource_types")"
                ;;
            data-ai)
                resource_types="$(awk '$0 != "Data/postgreSqlDatabases" && /^(Data|AI)\//' <<<"$resource_types")"
                ;;
            remaining)
                resource_types="$(awk '!/^(Data|AI)\//' <<<"$resource_types")"
                ;;
        esac
    fi
    if [[ "$platform_group" == kubernetes ]] &&
        grep -Fxq Data/sqlServerDatabases <<<"$resource_types"; then
        # shellcheck source=.github/scripts/lib-sqlserver-eula.sh
        source "$SCRIPT_DIR/lib-sqlserver-eula.sh"
        sqlserver_eula="$(rtc_read_sqlserver_eula)"
        if [[ "$sqlserver_eula" != Y ]]; then
            echo "==> SKIPPED: Data/sqlServerDatabases from pack '$pack_id': no operator EULA consent"
            skipped=$((skipped + 1))
            resource_types="$(awk '$0 != "Data/sqlServerDatabases"' <<<"$resource_types")"
        fi
    fi
    [[ -n "$resource_types" ]] || continue
    pack_name="$(rtc_recipe_pack_name "$template")"
    if [[ -z "$pack_name" ]]; then
        echo "Error: could not determine the Recipe Pack name in $template." >&2
        exit 1
    fi

    rad env update "$environment_name" --workspace "$workspace_name" --recipe-packs "$pack_name"
    pack_tested=0
    pack_skipped=0

    while IFS= read -r resource_type_dir; do
        [[ -z "$resource_type_dir" ]] && continue
        if reason="$(rtc_recipe_pack_entry_skip_reason "$pack_id" "$resource_type_dir")"; then
            echo "==> SKIPPED: $resource_type_dir from pack '$pack_id': $reason"
            skipped=$((skipped + 1))
            pack_skipped=$((pack_skipped + 1))
            continue
        fi

        if [[ ! -f "$resource_type_dir/test/app.bicep" ]]; then
            echo "==> FAILED: $resource_type_dir from pack '$pack_id' has no test/app.bicep" >&2
            failures=$((failures + 1))
            continue
        fi

        tested=$((tested + 1))
        pack_tested=$((pack_tested + 1))

        entry_kind="$(rtc_recipe_pack_entry_body "$template" "Radius.$resource_type_dir" |
            sed -nE "s/^[[:space:]]*kind: '(bicep|terraform)'[[:space:]]*$/\1/p")"
        if [[ "$entry_kind" != bicep && "$entry_kind" != terraform ]]; then
            echo "Error: expected a literal recipe kind for $resource_type_dir." >&2
            failures=$((failures + 1))
            continue
        fi
        test_args=("$resource_type_dir" "$workspace_name" "$environment_name")
        if [[ "$resource_type_dir" == "Data/mySqlDatabases" ]]; then
            mysql_test_mode="connection-only"
            if [[ -z "$test_template" ]] && rtc_recipe_pack_verifies_mysql_transport "$pack_id"; then
                mysql_test_mode="verify-transport"
            fi
            test_args+=("$mysql_test_mode")
        elif [[ "$platform_group" == kubernetes && "$resource_type_dir" == Data/mongoDatabases &&
                "$entry_kind" == terraform ]]; then
            test_args+=("verify-mongodb-credentials" "$entry_kind")
        elif [[ "$resource_type_dir" == "Data/postgreSqlDatabases" && "$platform_group" == kubernetes ]]; then
            if [[ -f "$resource_type_dir/test/test-kubernetes.sh" ]]; then
                test_args+=("verify-postgresql-transport" "$entry_kind")
            else
                echo "==> Pinned PostgreSQL sources have no transport lifecycle; running the legacy application test."
            fi
        elif [[ "$platform_group" == kubernetes &&
                ( "$resource_type_dir" == Data/mongoDatabases || "$resource_type_dir" == Storage/objectStorage ) ]]; then
            entry_body="$(rtc_recipe_pack_entry_body "$template" "Radius.$resource_type_dir")"
            if grep -Eq "^[[:space:]]*kind:[[:space:]]*'bicep'" <<<"$entry_body"; then
                test_args+=("verify-kubernetes-credentials")
            fi
        fi

        echo "=============================================================="
        echo "==> Recipe Pack entry test: $resource_type_dir (from pack '$pack_id')"
        echo "=============================================================="
        if ! preflight "$resource_type_dir"; then
            echo "==> FAILED: $resource_type_dir (from pack '$pack_id'): preflight check failed" >&2
            failures=$((failures + 1))
            continue
        fi
        if RTC_TEST_PLATFORM="$platform_group" RTC_POSTGRES_TEST_SIZE="$postgres_test_size" \
            RTC_RECIPE_PACK_TEST_KIND="$entry_kind" \
            RTC_POSTGRES_TEST_PHASE="recipe-pack:$pack_id" \
            RTC_POSTGRES_TEST_DEADLINE_EPOCH="$postgres_deadline" \
            "$SCRIPT_DIR/test-recipe-pack-entry.sh" "${test_args[@]}"; then
            test_status=0
        else
            test_status=$?
        fi
        if [[ "$test_status" -eq 77 ]]; then
            echo "==> SKIPPED: $resource_type_dir from pack '$pack_id': entry returned 77"
            tested=$((tested - 1))
            skipped=$((skipped + 1))
        elif [[ "$test_status" -ne 0 ]]; then
            echo "==> FAILED: $resource_type_dir (from pack '$pack_id')" >&2
            failures=$((failures + 1))
        fi
    done <<<"$resource_types"

    if [[ "$pack_tested" -eq 0 && "$pack_skipped" -eq 0 ]]; then
        echo "Error: Recipe Pack '$pack_id' has no entries with test applications." >&2
        empty_packs=$((empty_packs + 1))
    fi
done

echo "=============================================================="
echo "==> Recipe Pack entry tests complete: $tested tested, $skipped skipped, $failures failed"
echo "=============================================================="

if [[ "$tested" -eq 0 && "$skipped" -gt 0 && "$failures" -eq 0 && "$empty_packs" -eq 0 ]]; then
    exit 77
fi

[[ "$tested" -gt 0 && "$failures" -eq 0 && "$empty_packs" -eq 0 ]]
