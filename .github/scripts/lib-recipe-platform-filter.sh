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

rtc_parse_recipe_platform_filter() {
    local raw="${RECIPE_PLATFORM_FILTER:-}"
    local entry trimmed
    local -a entries=()
    RTC_RECIPE_PLATFORM_FILTERS=()
    if [[ -n "$raw" ]]; then
        IFS=',' read -ra entries <<< "$raw"
        for entry in "${entries[@]}"; do
            trimmed="$(printf '%s' "$entry" | xargs)"
            if [[ -n "$trimmed" ]]; then
                RTC_RECIPE_PLATFORM_FILTERS+=("$(printf '%s' "$trimmed" | tr '[:upper:]' '[:lower:]')")
            fi
        done
    fi
}

rtc_matches_recipe_platform() {
    local platform="$1"
    local filter
    if [[ ${#RTC_RECIPE_PLATFORM_FILTERS[@]} -eq 0 ]]; then
        return 0
    fi

    platform="$(printf '%s' "$platform" | tr '[:upper:]' '[:lower:]')"
    for filter in "${RTC_RECIPE_PLATFORM_FILTERS[@]}"; do
        # ACA requires its own environment; legacy Azure jobs must opt in.
        if [[ "$filter" == azure-aca || "$platform" == azure-aca ]]; then
            [[ "$platform" == "$filter" ]] && return 0
            continue
        fi
        # Other filters retain literal prefix matching.
        if [[ "$platform" == "$filter"* ]]; then
            return 0
        fi
    done
    return 1
}

rtc_validate_aca_test_scope() {
    case "${RTC_ACA_TEST_SCOPE:-all}" in
        all | only | exclude) ;;
        *) echo "Error: RTC_ACA_TEST_SCOPE must be all, only, or exclude." >&2; return 1 ;;
    esac
}

rtc_matches_aca_test_scope() {
    local platform
    platform="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "${RTC_ACA_TEST_SCOPE:-all}" in
        only) [[ "$platform" == azure-aca ]] ;;
        exclude) [[ "$platform" != azure-aca ]] ;;
        all) return 0 ;;
    esac
}

# Print the test app for a Resource Type directory. ACA runs prefer
# test/azure-aca/app.bicep because ACA rejects options the shared app uses.
rtc_recipe_test_app() {
    local type_dir="$1" platform="$2"
    if [[ "$platform" == azure-aca && -f "$type_dir/test/azure-aca/app.bicep" ]]; then
        printf '%s\n' "$type_dir/test/azure-aca/app.bicep"
    else
        printf '%s\n' "$type_dir/test/app.bicep"
    fi
}

rtc_is_azure_test_dependency() {
    [[ "${RTC_ACI_TEST_SCOPE:-}" == exclude ]] || return 1
    rtc_matches_aca_test_scope azure || return 1
    case "/${1#./}" in
        */Compute/containers/recipes/kubernetes/bicep|*/Compute/containers/recipes/kubernetes/bicep/*.bicep|\
        */Security/secrets/recipes/kubernetes/bicep|*/Security/secrets/recipes/kubernetes/bicep/*.bicep)
            rtc_matches_recipe_platform azure
            ;;
        *) return 1 ;;
    esac
}

rtc_validate_openai_test_scope() {
    case "${RTC_OPENAI_TEST_SCOPE:-all}" in
        all | only | exclude) ;;
        *) echo "Error: RTC_OPENAI_TEST_SCOPE must be all, only, or exclude." >&2; return 1 ;;
    esac
}

rtc_matches_openai_test_scope() {
    local resource_type="$1" platform="$2" is_openai=false
    if [[ "$resource_type" == AI/models && ( "$platform" == azure || "$platform" == azure-* ) ]]; then
        is_openai=true
    fi
    [[ ! ( "${RTC_OPENAI_TEST_SCOPE:-all}" == only && "$is_openai" != true ||
           "${RTC_OPENAI_TEST_SCOPE:-all}" == exclude && "$is_openai" == true ) ]]
}
