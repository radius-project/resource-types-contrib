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

# Unit tests for lib-recipe-packs.sh. Builds a small fixture repo with a
# "kubernetes"-style pack with only repo-owned entries and an "azure-aks"-style
# pack with a mix of repo-owned and direct-module entries (later cases add an
# "azure-aca" pack to check platform-group isolation) and asserts the discovery helpers return exactly what the fixture implies,
# with no dependency on the real repo content.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rtc-recipe-pack-lib-tests-XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

FIXTURE_ROOT="$TEST_ROOT/repo with spaces"

# --- Resource types -----------------------------------------------------
# Data/widgets: has a test app and a kubernetes recipe folder -> repo-owned,
# never a gap for either pack.
mkdir -p "$FIXTURE_ROOT/Data/widgets/test" "$FIXTURE_ROOT/Data/widgets/recipes/kubernetes/bicep"
touch "$FIXTURE_ROOT/Data/widgets/test/app.bicep" "$FIXTURE_ROOT/Data/widgets/recipes/kubernetes/bicep/main.bicep"

# Data/gadgets: has a test app but NO recipes/ folder at all -> direct-module
# gap wherever its pack entry uses a non-repo source.
mkdir -p "$FIXTURE_ROOT/Data/gadgets/test"
touch "$FIXTURE_ROOT/Data/gadgets/test/app.bicep"

# Data/untested: no test app at all -> never a gap, nothing to deploy.
mkdir -p "$FIXTURE_ROOT/Data/untested"

# --- Recipe packs --------------------------------------------------------
mkdir -p "$FIXTURE_ROOT/recipe-packs/kubernetes" "$FIXTURE_ROOT/recipe-packs/azure-aks"

cat >"$FIXTURE_ROOT/recipe-packs/kubernetes/default.bicep" <<'EOF'
resource kubernetesRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'kubernetes'
  properties: {
    recipes: {
      'Radius.Data/widgets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/widgets:latest'
      }
    }
  }
}
EOF

cat >"$FIXTURE_ROOT/recipe-packs/azure-aks/azure-aks.bicep" <<'EOF'
resource azureAksRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'azure-aks'
  properties: {
    recipes: {
      'Radius.Data/widgets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/widgets:latest'
      }
      'Radius.Data/gadgets': {
        kind: 'bicep'
        source: 'mcr.microsoft.com/bicep/avm/res/some/gadget-module:1.0.0'
        parameters: {
          nested: {
            source: 'user-override'
          }
        }
      }
      'Radius.Data/untested': {
        kind: 'bicep'
        source: 'mcr.microsoft.com/bicep/avm/res/some/untested-module:1.0.0'
      }
    }
  }
}
EOF

run_in_fixture() {
    (
        # Disable GNU regex extensions so CI also catches non-portable awk patterns.
        awk() { POSIXLY_CORRECT=1 command awk "$@"; }
        RTC_REPO_ROOT="$FIXTURE_ROOT"
        unset RTC_LIB_NAMESPACES_SOURCED RTC_LIB_RECIPE_PACKS_SOURCED
        cd "$FIXTURE_ROOT"
        # shellcheck source=/dev/null
        source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
        "$@"
    )
}

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    [[ "$expected" == "$actual" ]] || fail "$label: expected [$expected] got [$actual]"
}

# rtc_list_recipe_packs discovers both fixture packs.
actual="$(run_in_fixture rtc_list_recipe_packs | sort | tr '\n' ',')"
assert_eq "azure-aks,kubernetes," "$actual" "rtc_list_recipe_packs"

# rtc_recipe_pack_platform_group maps both fixture packs correctly, and
# rejects an unknown pack id with a non-zero exit instead of silently
# returning nothing.
actual="$(run_in_fixture rtc_recipe_pack_platform_group kubernetes)"
assert_eq "kubernetes" "$actual" "platform group for kubernetes"
actual="$(run_in_fixture rtc_recipe_pack_platform_group kubernetes-terraform)"
assert_eq "kubernetes" "$actual" "platform group for kubernetes-terraform"
mkdir -p "$FIXTURE_ROOT/Data/mySqlDatabases/recipes/kubernetes/terraform"
if run_in_fixture rtc_recipe_pack_verifies_mysql_transport kubernetes-terraform; then
    fail "Terraform MySQL without a transport argument must stay connection-only"
fi
echo 'args = ["--require-secure-transport=ON"]' >"$FIXTURE_ROOT/Data/mySqlDatabases/recipes/kubernetes/terraform/main.tf"
run_in_fixture rtc_recipe_pack_verifies_mysql_transport kubernetes-terraform ||
    fail "Terraform MySQL with a transport argument must verify transport"
actual="$(run_in_fixture rtc_recipe_pack_platform_group azure-aks)"
assert_eq "azure" "$actual" "platform group for azure-aks"
actual="$(run_in_fixture rtc_recipe_pack_platform_group aws-eks)"
assert_eq "aws" "$actual" "platform group for aws-eks"
if run_in_fixture rtc_recipe_pack_platform_group not-a-real-pack >/dev/null 2>&1; then
    fail "rtc_recipe_pack_platform_group should fail for an unmapped pack id"
fi

# rtc_recipe_packs_for_platform_group filters correctly.
actual="$(run_in_fixture rtc_recipe_packs_for_platform_group azure | tr '\n' ',')"
assert_eq "azure-aks," "$actual" "packs for azure"
actual="$(run_in_fixture rtc_recipe_packs_for_platform_group kubernetes | tr '\n' ',')"
assert_eq "kubernetes," "$actual" "packs for kubernetes"

# rtc_list_platform_groups returns the distinct, sorted set.
actual="$(run_in_fixture rtc_list_platform_groups | tr '\n' ',')"
assert_eq "azure,kubernetes," "$actual" "list of platform groups"

# rtc_recipe_pack_entries extracts type/source pairs, ignoring the nested
# "source: 'user-override'" line inside Data/gadgets' parameters.
expected="Radius.Data/widgets	ghcr.io/radius-project/kube-recipes/widgets:latest|Radius.Data/gadgets	mcr.microsoft.com/bicep/avm/res/some/gadget-module:1.0.0|Radius.Data/untested	mcr.microsoft.com/bicep/avm/res/some/untested-module:1.0.0|"
actual="$(run_in_fixture rtc_recipe_pack_entries "$FIXTURE_ROOT/recipe-packs/azure-aks/azure-aks.bicep" | tr '\n' '|')"
assert_eq "$expected" "$actual" "rtc_recipe_pack_entries for azure-aks"

actual="$(run_in_fixture rtc_recipe_pack_name "$FIXTURE_ROOT/recipe-packs/azure-aks/azure-aks.bicep")"
assert_eq "azure-aks" "$actual" "space-indented recipe pack name"

tab_template="$TEST_ROOT/tab-indented.bicep"
sed $'s/^  */\t/' "$FIXTURE_ROOT/recipe-packs/azure-aks/azure-aks.bicep" >"$tab_template"
actual="$(run_in_fixture rtc_recipe_pack_entries "$tab_template" | tr '\n' '|')"
assert_eq "$expected" "$actual" "tab-indented recipe pack entries"
actual="$(run_in_fixture rtc_recipe_pack_name "$tab_template")"
assert_eq "azure-aks" "$actual" "tab-indented recipe pack name"

crlf_template="$FIXTURE_ROOT/crlf template.bicep"
sed $'s/$/\r/' "$tab_template" >"$crlf_template"
actual="$(run_in_fixture rtc_recipe_pack_entries "$crlf_template" | tr '\n' '|')"
assert_eq "$expected" "$actual" "CRLF recipe pack entries"
actual="$(run_in_fixture rtc_recipe_pack_name "$crlf_template")"
assert_eq "azure-aks" "$actual" "CRLF recipe pack name"

# rtc_check_recipe_pack_params reads the parameter names of the compiled pack,
# as `bicep build` writes them for a pack with `extension radius`. Only the
# first level of `parameters` counts, so "source" inside the nested object is
# not a parameter, and other resources' recipes don't count.
pack_json() {
    jq -cn --argjson gadgets "$1" '{
      languageVersion: "2.0",
      resources: {
        pack: {
          import: "radius",
          type: "Radius.Core/recipePacks@2025-08-01-preview",
          properties: { name: "azure-aks", properties: { recipes: {
            "Radius.Data/widgets": { kind: "bicep", source: "ghcr.io/radius-project/kube-recipes/widgets:latest" },
            "Radius.Data/gadgets": $gadgets
          } } }
        },
        other: {
          import: "radius",
          type: "Radius.Core/environments@2025-08-01-preview",
          properties: { name: "env", properties: { recipes: { "Radius.Data/gadgets": { parameters: { region: "x" } } } } }
        }
      }
    }'
}
pack="$(pack_json '{"kind":"bicep","source":"gadget-module","parameters":{"nested":{"source":"user-override"}}}')"

# Passes when the entry passes every required parameter and only declared
# ones. Optional parameters may be omitted.
template='{"parameters":{"context":{"type":"object"},"nested":{"type":"object"},"tier":{"type":"string","defaultValue":"basic"}}}'
run_in_fixture rtc_check_recipe_pack_params "$pack" "Radius.Data/gadgets" "$template" ||
    fail "rtc_check_recipe_pack_params should accept a pack that passes the required parameters"
run_in_fixture rtc_check_recipe_pack_params "$pack" "Radius.Data/widgets" '{"parameters":{"context":{"type":"object"}}}' ||
    fail "rtc_check_recipe_pack_params should accept an entry without parameters for a Recipe that requires none"

template='{"parameters":{"context":{"type":"object"},"nested":{"type":"object"},"region":{"type":"string"}}}'
if output="$(run_in_fixture rtc_check_recipe_pack_params "$pack" "Radius.Data/gadgets" "$template" 2>&1)"; then
    fail "rtc_check_recipe_pack_params should reject a missing required parameter"
fi
[[ "$output" == *'requires ["nested","region"]'* ]] ||
    fail "the missing-parameter error should list the required parameters: $output"

template='{"parameters":{"context":{"type":"object"}}}'
if output="$(run_in_fixture rtc_check_recipe_pack_params "$pack" "Radius.Data/gadgets" "$template" 2>&1)"; then
    fail "rtc_check_recipe_pack_params should reject an undeclared parameter"
fi
[[ "$output" == *'passes ["nested"]'* ]] ||
    fail "the undeclared-parameter error should list the passed parameters: $output"

if output="$(run_in_fixture rtc_check_recipe_pack_params "$pack" "Radius.Data/missing" "$template" 2>&1)"; then
    fail "rtc_check_recipe_pack_params should reject a pack without the entry"
fi
[[ "$output" == *"exactly one entry for Radius.Data/missing"* ]] ||
    fail "the missing-entry error should name the Resource Type: $output"

two_packs="$(jq -c '.resources.second = .resources.pack' <<<"$pack")"
if output="$(run_in_fixture rtc_check_recipe_pack_params "$two_packs" "Radius.Data/gadgets" "$template" 2>&1)"; then
    fail "rtc_check_recipe_pack_params should reject two entries for the same Resource Type"
fi
[[ "$output" == *"exactly one entry for Radius.Data/gadgets"* ]] ||
    fail "the duplicate-entry error should name the Resource Type: $output"

# Bicep compiles a value that isn't an object literal to an expression string,
# which has no names to read.
pack="$(pack_json '{"kind":"bicep","source":"gadget-module","parameters":"[variables(\u0027gadgetParameters\u0027)]"}')"
if output="$(run_in_fixture rtc_check_recipe_pack_params "$pack" "Radius.Data/gadgets" "$template" 2>&1)"; then
    fail "rtc_check_recipe_pack_params should reject parameters it can't read"
fi
[[ "$output" == *"can't read the parameter names of Radius.Data/gadgets"* ]] ||
    fail "the expression-parameters error should name the Resource Type: $output"

pack="$(jq -c '.resources.pack.properties.properties.recipes = "[variables(\u0027recipes\u0027)]"' <<<"$pack")"
if output="$(run_in_fixture rtc_check_recipe_pack_params "$pack" "Radius.Data/gadgets" "$template" 2>&1)"; then
    fail "rtc_check_recipe_pack_params should reject recipes it can't read"
fi
[[ "$output" == *"can't read the recipes of the pack"* ]] ||
    fail "the expression-recipes error should say the recipes can't be read: $output"

# rtc_list_direct_module_types: kubernetes pack has zero gaps (its only entry
# is repo-owned); azure-aks pack flags only Data/gadgets (Data/widgets is
# repo-owned, Data/untested has no test app to deploy).
actual="$(run_in_fixture rtc_list_direct_module_types kubernetes | tr '\n' ',')"
assert_eq "" "$actual" "direct-module gaps for kubernetes"
actual="$(run_in_fixture rtc_list_direct_module_types azure-aks | tr '\n' ',')"
assert_eq "Data/gadgets," "$actual" "direct-module gaps for azure-aks"

mkdir -p "$FIXTURE_ROOT/recipe-packs/azure-aca"
touch "$FIXTURE_ROOT/recipe-packs/azure-aca/azure-aca.bicep"
assert_eq "azure-aca" "$(run_in_fixture rtc_recipe_packs_for_platform_group azure-aca)" \
    "ACA pack must have its own platform group"
assert_eq "azure-aks" "$(run_in_fixture rtc_recipe_packs_for_platform_group azure)" \
    "the Azure platform group must not include ACA"
assert_eq "azure-aca" "$(RTC_ACA_TEST_SCOPE=only run_in_fixture rtc_recipe_packs_for_platform_group azure-aca)" \
    "ACA-only scope keeps the ACA pack"
for group in azure kubernetes; do
    assert_eq "" "$(RTC_ACA_TEST_SCOPE=only run_in_fixture rtc_recipe_packs_for_platform_group "$group")" \
        "ACA-only scope must drop $group packs"
done
assert_eq "" "$(RTC_ACA_TEST_SCOPE=exclude run_in_fixture rtc_recipe_packs_for_platform_group azure-aca)" \
    "ACA-exclude scope drops the ACA pack"
assert_eq "" "$(RTC_ACI_TEST_SCOPE=only run_in_fixture rtc_recipe_packs_for_platform_group azure-aca)" \
    "ACI-only scope must not include ACA"
aca_id='/subscriptions/test/resourceGroups/test-rg/providers/Microsoft.App/managedEnvironments/aca-test-env'
assert_eq "$aca_id" "$(AZURE_ACA_ENVIRONMENT_ID="$aca_id" run_in_fixture rtc_recipe_pack_param_value acaEnvironmentId)" \
    "ACA parameter must use the provisioned environment ID"
if AZURE_ACA_ENVIRONMENT_ID='' run_in_fixture rtc_recipe_pack_param_value acaEnvironmentId; then
    fail "ACA parameter must reject a missing environment ID"
fi

mkdir -p "$FIXTURE_ROOT/recipe-packs/aaa-unmapped"
touch "$FIXTURE_ROOT/recipe-packs/aaa-unmapped/main.bicep"
if run_in_fixture rtc_list_platform_groups >/dev/null 2>&1; then
    fail "platform discovery must propagate unmapped pack errors"
fi
if run_in_fixture rtc_recipe_packs_for_platform_group azure >/dev/null 2>&1; then
    fail "filtered discovery must propagate unmapped pack errors"
fi
rm "$FIXTURE_ROOT/recipe-packs/aaa-unmapped/main.bicep"

touch "$FIXTURE_ROOT/recipe-packs/azure-aks/second.bicep"
if run_in_fixture rtc_list_direct_module_types azure-aks >/dev/null 2>&1; then
    fail "direct-module discovery must propagate ambiguous template errors"
fi

echo "Recipe pack library test passed"
