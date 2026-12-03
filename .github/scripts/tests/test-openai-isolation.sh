#!/bin/bash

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

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rtc-openai-isolation-XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
FIXTURE="$TEST_ROOT/repo with spaces"
mkdir -p "$FIXTURE/.github/scripts"
cp "$REPO_ROOT/.github/scripts/"{generate-recipe-pack,list-recipe-folders,lib-recipe-platform-filter,test-all-recipes}.sh \
    "$FIXTURE/.github/scripts/"
for recipe in AI/models/azure AI/models/kubernetes Data/unrelated/azure \
    Compute/containers/azure Compute/containers/kubernetes \
    Security/secrets/azure Security/secrets/kubernetes; do
    type="${recipe%/*}" platform="${recipe##*/}"
    mkdir -p "$FIXTURE/$type/recipes/$platform/bicep"
    touch "$FIXTURE/$type/recipes/$platform/bicep/main.bicep"
done
mkdir -p "$FIXTURE/Data/unrelated/recipes/azure/terraform"
touch "$FIXTURE/Data/unrelated/recipes/azure/terraform/main.tf"
export CALL_LOG="$TEST_ROOT/calls"
cat >"$FIXTURE/.github/scripts/test-recipe.sh" <<'EOF'
#!/bin/bash
echo "$1" >>"$CALL_LOG"
exit "${TEST_EXIT_CODE:-0}"
EOF
chmod +x "$FIXTURE/.github/scripts/"*.sh

fail() { echo "FAIL: $*" >&2; exit 1; }

discover() {
    RTC_OPENAI_TEST_SCOPE="$1" RECIPE_PLATFORM_FILTER=azure \
        bash "$FIXTURE/.github/scripts/list-recipe-folders.sh" "$FIXTURE" "${2:-bicep}"
}

for scope in all only exclude; do
    discover "$scope" >"$TEST_ROOT/selected"
    if [[ "$scope" == only ]]; then
        [[ "$(cat "$TEST_ROOT/selected")" == "$FIXTURE/AI/models/recipes/azure/bicep" ]] ||
            fail "OpenAI-only discovery must select just the Azure model recipe"
    else
        grep -Fq '/Data/unrelated/recipes/azure/bicep' "$TEST_ROOT/selected" ||
            fail "$scope must retain unrelated Azure recipes"
        if [[ "$scope" == all ]]; then
            grep -Fq '/AI/models/recipes/azure/bicep' "$TEST_ROOT/selected" ||
                fail "default scope must retain OpenAI"
        elif grep -Fq '/AI/models/' "$TEST_ROOT/selected"; then
            fail "general discovery must exclude OpenAI"
        fi
    fi
done
[[ "$(discover exclude terraform)" == "$FIXTURE/Data/unrelated/recipes/azure/terraform" ]] ||
    fail "OpenAI exclusion must retain Terraform recipes"
RTC_OPENAI_TEST_SCOPE=exclude RECIPE_PLATFORM_FILTER=kubernetes \
    bash "$FIXTURE/.github/scripts/list-recipe-folders.sh" "$FIXTURE" bicep >"$TEST_ROOT/selected"
grep -Fq '/AI/models/recipes/kubernetes/bicep' "$TEST_ROOT/selected" ||
    fail "Azure OpenAI exclusion must not suppress non-Azure models"
if discover invalid >"$TEST_ROOT/error" 2>&1; then fail "invalid scope must fail discovery"; fi
grep -q 'RTC_OPENAI_TEST_SCOPE must be' "$TEST_ROOT/error" || fail "invalid scope needs an explicit error"

PACK="$TEST_ROOT/pack.bicep"
for scope in only exclude; do
    RTC_OPENAI_TEST_SCOPE="$scope" RTC_ACI_TEST_SCOPE=exclude RECIPE_PLATFORM_FILTER=azure \
        bash "$FIXTURE/.github/scripts/generate-recipe-pack.sh" "$FIXTURE" basic "$PACK" >/dev/null
    if [[ "$scope" == only ]]; then
        [[ "$(grep -c "^      'Radius\\." "$PACK")" == 3 ]] ||
            fail "OpenAI pack must contain exactly the model and its two dependencies"
        grep -q "'Radius.AI/models':" "$PACK" || fail "OpenAI pack lost models"
    elif grep -q "'Radius.AI/models':" "$PACK"; then
        fail "general pack must exclude OpenAI"
    fi
    for dependency in Compute/containers Security/secrets; do
        [[ "$(grep -Fc "'Radius.$dependency':" "$PACK")" == 1 ]] ||
            fail "$scope needs exactly one $dependency entry"
        grep -A4 "'Radius.$dependency':" "$PACK" | grep -q '/kubernetes/bicep/main:latest' ||
            fail "$scope must use Kubernetes $dependency, not Azure"
    done
    : >"$CALL_LOG"
    (
        cd "$FIXTURE"
        RTC_OPENAI_TEST_SCOPE="$scope" RTC_ACI_TEST_SCOPE=exclude RECIPE_PLATFORM_FILTER=azure \
            bash .github/scripts/test-all-recipes.sh "$FIXTURE" default bicep >/dev/null
    ) || fail "$scope per-recipe runner"
    if [[ "$scope" == only ]]; then
        [[ "$(cat "$CALL_LOG")" == "$FIXTURE/AI/models/recipes/azure/bicep" ]] ||
            fail "dedicated runner must test only the model, not its dependencies"
    else
        [[ "$(wc -l <"$CALL_LOG")" == 2 ]] || fail "general runner lost unrelated recipes"
        ! grep -q '/AI/models/' "$CALL_LOG" || fail "general runner must not deploy OpenAI"
    fi
done
if (
    cd "$FIXTURE"
    RTC_OPENAI_TEST_SCOPE=only RECIPE_PLATFORM_FILTER=azure TEST_EXIT_CODE=1 \
        bash .github/scripts/test-all-recipes.sh "$FIXTURE" default bicep >/dev/null
); then fail "OpenAI recipe failures must propagate"; fi
mkdir -p "$TEST_ROOT/empty"
if RTC_OPENAI_TEST_SCOPE=only bash "$FIXTURE/.github/scripts/test-all-recipes.sh" \
    "$TEST_ROOT/empty" default bicep >"$TEST_ROOT/error" 2>&1; then
    fail "empty OpenAI scope must fail testing"
fi
grep -q 'Error: no OpenAI recipes found to test.' "$TEST_ROOT/error" ||
    fail "empty OpenAI scope needs an explicit error"

# Exercise the real runners and shared helper, replacing only external commands.
cp "$REPO_ROOT/.github/scripts/"{test-recipe,test-recipe-pack-entry,lib-recipe-test}.sh \
    "$FIXTURE/.github/scripts/"
mkdir -p "$FIXTURE/AI/models/test" "$FIXTURE/Data/unrelated/test" "$TEST_ROOT/bin"
cp "$REPO_ROOT/AI/models/test/app.bicep" "$FIXTURE/AI/models/test/app.bicep"
printf 'param applicationName string\n' >"$FIXTURE/Data/unrelated/test/app.bicep"
cat >"$TEST_ROOT/bin/rad" <<'EOF'
#!/bin/bash
set -euo pipefail
case "$1 $2" in
    "workspace switch"|"app delete") ;;
    "env show") echo '{"id":"/envs/test","properties":{"providers":{"kubernetes":{"namespace":"test-ns"}}}}' ;;
    "deploy "*)
        printf '%s\0' "$@" >>"$CALL_LOG"
        ;;
    *) echo "Unexpected rad command: $*" >&2; exit 99 ;;
esac
EOF
cat >"$TEST_ROOT/bin/kubectl" <<'EOF'
#!/bin/bash
[[ "$1" == delete && "$*" == *"test-ns"* ]] || exit 99
EOF
chmod +x "$TEST_ROOT/bin/"*
for runner in pack recipe; do
    for resource_type in AI/models Data/unrelated; do
        : >"$CALL_LOG"
        (
            cd "$FIXTURE"
            export PATH="$TEST_ROOT/bin:$PATH"
            export GITHUB_ACTIONS=false RTC_TEST_PLATFORM=azure
            unset AZURE_RESOURCE_GROUP RTC_PURGE_OPENAI_ACCOUNTS RTC_AZURE_TEST_STEP_DEADLINE_EPOCH
            if [[ "$runner" == pack ]]; then
                bash .github/scripts/test-recipe-pack-entry.sh "$resource_type" default default
            else
                bash .github/scripts/test-recipe.sh "$resource_type/recipes/azure/bicep"
            fi
        ) >"$TEST_ROOT/output" 2>&1 || { cat "$TEST_ROOT/output" >&2; fail "$runner $resource_type"; }
        python3 - "$CALL_LOG" "$resource_type" <<'PY'
import pathlib
import sys

args = pathlib.Path(sys.argv[1]).read_bytes().decode().rstrip("\0").split("\0")
assert args[:2] == ["deploy", f"{sys.argv[2]}/test/app.bicep"], args
assert args.count("deploy") == 1, args
parameters = [args[i + 1] for i, arg in enumerate(args) if arg == "--parameters"]
assert len([p for p in parameters if p.startswith("applicationName=")]) == 1, args
if sys.argv[2] == "AI/models":
    assert len(parameters) == 3, args
    assert parameters[1:] == ["modelName=gpt-4.1-mini", "modelVersion=2025-04-14"], args
else:
    assert len(parameters) == 1, args
PY
    done
done

python3 - "$REPO_ROOT" <<'PY'
import os
import pathlib
import re
import subprocess
import sys
import textwrap

root = pathlib.Path(sys.argv[1])
workflows = root / ".github/workflows"
app = (root / "AI/models/test/app.bicep").read_text()
assert re.findall(r"^extension .+$", app, re.M) == ["extension radius"]
assert "resource model 'Radius.AI/models@2025-08-01-preview'" in app
assert "param modelName string = 'gpt-5-mini'" in app
assert "param modelVersion string = '2025-08-07'" in app
assert re.search(r"^\s+model: modelName$", app, re.M)
assert re.search(r"^\s+modelVersion: modelVersion$", app, re.M)
schema = (root / "AI/models/models.yaml").read_text()
version_property = re.search(
    r"^            modelVersion:\n(.*?)(?=^            \w+:|\Z)",
    schema, re.M | re.S)
assert version_property, "models must expose modelVersion"
assert re.search(r"^              type: string$", version_property.group(1), re.M)
assert re.search(r'^              default: "2025-08-07"$', version_property.group(1), re.M), (
    "omitting modelVersion must preserve the existing deployment version")
assert "readOnly:" not in version_property.group(1), "applications must be able to set modelVersion"
assert "required: [environment]" in schema, "modelVersion must remain optional"
pack = (root / "recipe-packs/azure-aks/azure-aks.bicep").read_text()
entry = re.search(r"'Radius\.AI/models': \{(.*?)\n      \}", pack, re.S).group(1)
for setting in (
    "kind: 'bicep'",
    "source: 'mcr.microsoft.com/bicep/avm/res/cognitive-services/account:0.19.3'",
    "name: 'oai-{{context.azure.resourceNameHash}}'",
    "customSubDomainName: 'oai-{{context.azure.resourceNameHash}}'",
    "kind: 'OpenAI'",
    "sku: 'S0'",
    "disableLocalAuth: false",
    "publicNetworkAccess: 'Enabled'",
    "enableTelemetry: false",
    "kind: 'None'",
):
    assert setting in entry, setting
assert re.search(
    r"deployments: \[\s*\{\s*name: 'chat'\s*model: \{\s*format: 'OpenAI'\s*"
    r"name: '\{\{context.resource.properties.model\}\}'\s*"
    r"version: '\{\{context.resource.properties.modelVersion\}\}'\s*\}\s*"
    r"sku: \{\s*name: 'GlobalStandard'\s*capacity: 1\s*\}\s*\}\s*\]", entry)
assert re.search(
    r"outputs: \{\s*endpoint: 'endpoint'\s*secrets: \{\s*apiKey: 'primaryKey'\s*\}\s*\}", entry)

for filename, job in (
    ("validate-azure-recipes", "validate-azure-recipes"),
    ("nightly-recipe-pack-tests", "nightly-azure-recipe-pack-tests"),
    ("release-candidate-recipe-pack-tests", "rc-azure-recipe-pack-tests"),
):
    source = (workflows / f"{filename}.yaml").read_text()
    body = re.search(rf"^  {job}:\n(.*?)(?=^  [\w-]+:|\Z)", source, re.M | re.S).group(1)
    assert "RTC_OPENAI_TEST_SCOPE: exclude" in body, filename
    assert "test-azure-openai.yaml" not in body, filename

worker = (workflows / "test-azure-openai.yaml").read_text()
assert "group: azure-openai-test-capacity\n" in worker
assert "cancel-in-progress: false\n      queue: max" in worker
assert "RTC_OPENAI_TEST_SCOPE: only" in worker
assert "RTC_ACI_TEST_SCOPE: exclude" in worker
assert "make build-azure-recipes" in worker
assert worker.index("make build-azure-recipes") < worker.index("- name: Deploy checked-in OpenAI Recipe Pack")
assert "test_checked_in_pack" not in worker
assert "Test generated OpenAI Bicep recipe" not in worker
deploy = worker.split("- name: Deploy checked-in OpenAI Recipe Pack", 1)[1].split("- name:", 1)[0]
assert "if:" not in deploy, "every OpenAI run must deploy the checked-in pack"
assert "RECIPE_PACK_USE_LOCAL_RECIPES: ${{ !inputs.release_candidate && 'true' || 'false' }}" in worker
step = worker.split("- name: Test checked-in OpenAI Recipe Pack entry", 1)[1].split("- name:", 1)[0]
assert "if: steps.pack_deploy.outcome == 'success'" in step
assert 'bash "$RTC_OPENAI_SCRIPTS_DIR/test-all-recipe-pack-entries.sh"' in step
assert 'bash "$RTC_OPENAI_SCRIPTS_DIR/cleanup-openai-accounts.sh" true begin' in step
assert "continue-on-error:" not in step
assert "RTC_AZURE_TEST_STEP_DEADLINE_EPOCH" in step
report = worker.split("- name: Report OpenAI test failures", 1)[1].split("- name:", 1)[0]
command = textwrap.dedent(report.split("        run: |\n", 1)[1])
for deploy_outcome in ("success", "failure", "cancelled", "skipped"):
    for test_outcome in ("success", "failure", "cancelled", "skipped"):
        result = subprocess.run(
            ["bash", "-c", command], cwd=root, capture_output=True, text=True,
            env={**os.environ, "PACK_DEPLOY_OUTCOME": deploy_outcome,
                 "PACK_TEST_OUTCOME": test_outcome})
        assert (result.returncode == 0) == (deploy_outcome == test_outcome == "success"), (
            deploy_outcome, test_outcome, result.stdout, result.stderr)
assert re.search(r'name: Release OpenAI capacity.*?if: always\(\).*?bash "\$RTC_OPENAI_SCRIPTS_DIR/cleanup-azure-resources.sh"',
                 worker, re.S)
assert "cleanup-openai-resources:" in worker
fallback = worker.split("  cleanup-openai-resources:", 1)[1]
assert "inputs.checkout_ref" not in fallback
assert "if: always()" in fallback
assert worker.count("RTC_PURGE_OPENAI_ACCOUNTS: \"true\"") == 2
assert worker.count("AZURE_LOCATION: ${{ vars.AZURE_LOCATION || 'westus3' }}") == 2
for tag in ("rtcRepository=$GITHUB_REPOSITORY", "rtcRunId=$GITHUB_RUN_ID",
            "rtcRunAttempt=$GITHUB_RUN_ATTEMPT", "rtcPurpose=azure-openai-test"):
    assert tag in worker, tag
assert "Refusing to claim an existing or unverified resource group." in worker
assert worker.index("Release OpenAI capacity") < worker.index("\n  cleanup-openai-resources:")
assert worker.count("\n  cleanup-") == 1, "do not add a separate purge job"
assert "timeout-minutes: 30" in worker.split("- name: Release OpenAI capacity", 1)[1].split(
    "\n  cleanup-openai-resources:", 1)[0]
assert "timeout-minutes: 35" in fallback.split("    steps:", 1)[0]
assert "timeout-minutes: 30" in fallback.split("- name: Confirm OpenAI purge", 1)[1]
assert "bash .github/scripts/cleanup-azure-resources.sh" in fallback
assert worker.count("ref: ${{ github.workflow_sha }}") == 2
assert "path: .openai-workflow" in worker
assert "ref: ${{ inputs.checkout_ref || github.sha }}" in worker
assert "cleanup_result: ${{ steps.openai_cleanup.outcome }}" in worker
assert "cleanup_attempt: ${{ steps.openai_cleanup.outputs.attempt }}" in worker
assert 'echo "attempt=$GITHUB_RUN_ATTEMPT" >>"$GITHUB_OUTPUT"' in worker
assert "AZURE_RESOURCE_GROUP: rrttest-${{ github.run_id }}-${{ needs.test-openai.outputs.cleanup_attempt }}-openai" in fallback
assert "RTC_OPENAI_WORKER_ATTEMPT: ${{ needs.test-openai.outputs.cleanup_attempt }}" in fallback
assert fallback.index("- name: Validate OpenAI worker attempt") < fallback.index("- name: Azure Login")
validation = fallback.split("- name: Validate OpenAI worker attempt", 1)[1].split("- name:", 1)[0]
assert 'RTC_OPENAI_WORKER_ATTEMPT > GITHUB_RUN_ATTEMPT' in validation
assert 'AZURE_RESOURCE_GROUP" != "rrttest-$GITHUB_RUN_ID-$RTC_OPENAI_WORKER_ATTEMPT-openai"' in validation
confirmation = fallback.split("- name: Confirm OpenAI purge", 1)[1]
assert 'export GITHUB_RUN_ATTEMPT="$RTC_OPENAI_WORKER_ATTEMPT"' in confirmation
assert "RTC_OPENAI_RELEASE_CONFIRMED: ${{ needs.test-openai.outputs.cleanup_result == 'success' && 'true' || 'false' }}" in fallback
assert "RTC_REPO_ROOT: ${{ github.workspace }}" in worker
assert 'export RTC_RECIPE_PACK_LIBRARY="$RTC_REPO_ROOT/.github/scripts/lib-recipe-packs.sh"' in step
assert worker.index("Require the CI repository before provisioning") < worker.index("- name: Checkout")

ci = (workflows / "validate-azure-openai-recipes.yaml").read_text()
assert "pull_request_target:" in ci and "merge_group:" in ci
assert "environment: azure" in ci
assert "needs.check-trust.result == 'success'" in ci
assert "needs.approval-gate.result == 'success'" in ci
assert "needs.check-trust.outputs.is-external == 'false'" in ci
assert "checkout_ref: ${{ github.event.pull_request.head.sha || github.sha }}" in ci
assert "uses: ./.github/workflows/test-azure-openai.yaml" in ci
result_job = ci.split("  openai-validation-result:", 1)[1]
assert "if: always()" in result_job
command = textwrap.dedent(result_job.split("        run: |\n", 1)[1])
for path_result in ("success", "failure", "cancelled", "skipped"):
    for changed in ("true", "false", "", "invalid"):
        for test_result in ("success", "failure", "cancelled", "skipped"):
            result = subprocess.run(
                ["bash", "-c", command], capture_output=True, text=True,
                env={**os.environ, "PATH_RESULT": path_result,
                     "OPENAI_CHANGED": changed, "TEST_RESULT": test_result})
            should_pass = path_result == "success" and (
                changed == "false" or changed == "true" and test_result == "success")
            assert (result.returncode == 0) == should_pass, (
                path_result, changed, test_result, result.stdout, result.stderr)

for filename in ("nightly-azure-openai-tests", "release-candidate-recipe-pack-tests"):
    source = (workflows / f"{filename}.yaml").read_text()
    caller = source.split("uses: ./.github/workflows/test-azure-openai.yaml", 1)[1].split("secrets: inherit", 1)[0]
    assert "test_checked_in_pack:" not in caller, filename
assert "release_candidate: true" in (workflows / "release-candidate-recipe-pack-tests.yaml").read_text()
PY

echo "OpenAI isolation tests passed"
