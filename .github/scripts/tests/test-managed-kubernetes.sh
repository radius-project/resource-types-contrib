#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/scripts"
cp "$root/.github/scripts/managed-kubernetes-cluster.sh" "$tmp/scripts/"
cp "$root/.github/scripts/cleanup-managed-eks.sh" "$tmp/scripts/"
export CALL_LOG="$tmp/calls" STORAGE_MANIFEST="$tmp/storage.yaml"
export GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=2 GITHUB_REPOSITORY=radius-project/resource-types-contrib
export RUNNER_TEMP="$tmp" GITHUB_OUTPUT="$tmp/output" GITHUB_ENV="$tmp/env"
export RTC_CLOUD_TESTS_APPROVED=true RTC_CLOUD_REGION=test-region
export AZURE_SUBSCRIPTION_ID=test-subscription AWS_ACCOUNT_ID=123456789012
export PATH="$tmp/bin:$PATH"
owner="$GITHUB_REPOSITORY/123/2"
export MOCK_OWNER="$owner" MOCK_EXISTS=false MOCK_CLUSTER_MISSING=true
export RTC_SQLSERVER_ACCEPT_EULA=""

fail() { echo "FAIL: $*" >&2; exit 1; }
reset_calls() { : >"$CALL_LOG"; : >"$GITHUB_OUTPUT"; : >"$GITHUB_ENV"; }
reject() {
    if bash "$tmp/scripts/managed-kubernetes-cluster.sh" "$@" >"$tmp/transcript" 2>&1; then
        fail "expected rejection: $*"
    fi
}
cat >"$tmp/bin/az" <<'EOF'
#!/bin/bash
echo "az $*" >>"$CALL_LOG"
case "$1 $2" in
    'account show') echo "${MOCK_SUBSCRIPTION:-test-subscription}" ;;
    'group exists') echo "$MOCK_EXISTS" ;;
    'group show') echo "$MOCK_OWNER" ;;
    'group delete') exit "${MOCK_DELETE_STATUS:-0}" ;;
    'aks create') exit "${MOCK_CREATE_STATUS:-0}" ;;
    *) exit 0 ;;
esac
EOF
cat >"$tmp/bin/aws" <<'EOF'
#!/bin/bash
echo "aws $*" >>"$CALL_LOG"
case "$1 $2" in
    'sts get-caller-identity') echo "${MOCK_ACCOUNT:-123456789012}" ;;
    'cloudformation describe-stacks')
        if [[ "${MOCK_DENIED:-false}" == true ]]; then echo AccessDenied >&2; exit 1; fi
        if [[ "$MOCK_EXISTS" == false ]]; then
            echo 'ValidationError: Stack with id eksctl-rtc-eks-123-2-cluster does not exist' >&2
            exit 1
        fi
        jq -n --arg owner "$MOCK_OWNER" '{Stacks:[{StackId:"owned-root-stack",Tags:[{Key:"rtc-owner",Value:$owner}]}]}'
        ;;
    'eks describe-cluster')
        if [[ "$MOCK_CLUSTER_MISSING" == true ]]; then echo ResourceNotFoundException >&2; exit 1; fi
        jq -n --arg owner "$MOCK_OWNER" '{cluster:{status:"ACTIVE",tags:{"rtc-owner":$owner},
            resourcesVpcConfig:{vpcId:"vpc-abc123"}}}'
        ;;
    'eks update-kubeconfig') ;;
    'elb describe-load-balancers') echo '{"LoadBalancerDescriptions":[]}' ;;
    'elbv2 describe-load-balancers') echo '{"LoadBalancers":[]}' ;;
    'ec2 describe-volumes') echo '{"Volumes":[]}' ;;
    'ec2 describe-security-groups') echo '{"SecurityGroups":[]}' ;;
    *) exit 99 ;;
esac
EOF
cat >"$tmp/bin/eksctl" <<'EOF'
#!/bin/bash
echo "eksctl $*" >>"$CALL_LOG"
[[ "$1" != create ]] || exit "${MOCK_CREATE_STATUS:-0}"
exit "${MOCK_DELETE_STATUS:-0}"
EOF
cat >"$tmp/bin/kubectl" <<'EOF'
#!/bin/bash
echo "kubectl $*" >>"$CALL_LOG"
case "$1 $2" in
    'get nodes')
        jq -n --arg provider "${MOCK_PROVIDER:-aws}" '
            {items:[range(2) | {spec:{providerID:($provider + ":///node")},
                status:{conditions:[{type:"Ready",status:"True"}]}}]}'
        ;;
    'get storageclasses')
        echo '{"items":[{"metadata":{"name":"default","annotations":{"storageclass.kubernetes.io/is-default-class":"true"}},"reclaimPolicy":"Delete"}]}'
        ;;
    'get services')
        echo '{"items":[{"metadata":{"name":"envoy","namespace":"radius-system"},"spec":{"type":"LoadBalancer"}}]}'
        ;;
    'get persistentvolumes')
        echo '{"items":[{"metadata":{"name":"test-disk"},"spec":{"claimRef":{"namespace":"radius-recipe-validation"}}},{"metadata":{"name":"dapr-disk"},"spec":{"claimRef":{"namespace":"dapr-system"}}}]}'
        ;;
    'get configmap')
        jq -n --arg owner "$MOCK_OWNER" '{data:{owner:$owner}}'
        ;;
    'apply -f') cat >"$STORAGE_MANIFEST" ;;
esac
if [[ "$1" == port-forward ]]; then exec sleep 120; fi
exit 0
EOF
for script in install-test-radius verify-ucp-readiness create-workspace; do
    # shellcheck disable=SC2016
    printf '#!/bin/bash\necho "%s" >>"$CALL_LOG"\n' "$script" >"$tmp/scripts/$script.sh"
done
chmod +x "$tmp/bin/"*

reset_calls
RTC_CLOUD_TESTS_APPROVED=false reject create aks
[[ ! -s "$CALL_LOG" ]] || fail "unapproved test touched the cloud"
RTC_CLOUD_TESTS_APPROVED=false reject delete eks
[[ ! -s "$CALL_LOG" ]] || fail "unapproved cleanup touched the cloud"
MOCK_SUBSCRIPTION=wrong reject create aks
! grep -q 'group create' "$CALL_LOG" || fail "wrong subscription created infrastructure"
reset_calls
MOCK_EXISTS=true reject create aks
[[ ! -s "$GITHUB_OUTPUT" ]] || fail "existing group became eligible for cleanup"
reset_calls
MOCK_ACCOUNT=000000000000 reject create eks
! grep -q cloudformation "$CALL_LOG" || fail "wrong AWS account touched stacks"
MOCK_DENIED=true reject delete eks
! grep -q 'eksctl delete' "$CALL_LOG" || fail "authorization failure became a missing cluster"
reset_calls
MOCK_EXISTS=true MOCK_OWNER=foreign reject delete aks
MOCK_EXISTS=true MOCK_OWNER=foreign reject delete eks
! grep -qE 'az group delete|eksctl delete' "$CALL_LOG" || fail "foreign resources were deleted"
MOCK_EXISTS=true MOCK_OWNER="" reject delete eks
MOCK_EXISTS=true MOCK_DELETE_STATUS=1 reject delete aks
MOCK_EXISTS=true MOCK_DELETE_STATUS=1 reject delete eks

reset_calls
MOCK_CREATE_STATUS=1 reject create aks
grep -Fxq cleanup=true "$GITHUB_OUTPUT" || fail "partial Azure create lost cleanup eligibility"
! grep -q install-test-radius "$CALL_LOG" || fail "failed create installed Radius"
MOCK_EXISTS=true bash "$tmp/scripts/managed-kubernetes-cluster.sh" delete aks
grep -Fq 'az group delete --name rtc-aks-123-2 --yes' "$CALL_LOG" || fail "owned Azure group not deleted"

reset_calls
MOCK_CREATE_STATUS=1 reject create eks
grep -Fxq cleanup=true "$GITHUB_OUTPUT" || fail "partial EKS create lost cleanup eligibility"
jq -e --arg owner "$owner" '
    .metadata.tags["rtc-owner"] == $owner and
    .managedNodeGroups[0].tags["rtc-owner"] == $owner and
    (.metadata | has("version") | not) and .iam.withOIDC and
    .addons[0].name == "aws-ebs-csi-driver" and
    (.addons[0].attachPolicyARNs | length) == 1
' "$tmp/rtc-eks-123-2.eksctl.json" >/dev/null || fail "EKS config lost storage, ownership, or default-version policy"
MOCK_EXISTS=true bash "$tmp/scripts/managed-kubernetes-cluster.sh" delete eks
grep -Fq 'eksctl delete cluster --name rtc-eks-123-2 --region test-region --wait' "$CALL_LOG" ||
    fail "partial EKS stack was not deleted"

reset_calls
MOCK_PROVIDER=kind reject create aks
! grep -q install-test-radius "$CALL_LOG" || fail "local cluster passed managed-cluster verification"
reset_calls
bash "$tmp/scripts/managed-kubernetes-cluster.sh" create eks
grep -Fq "KUBECONFIG=$tmp/rtc-eks-123-2.kubeconfig" "$GITHUB_ENV" || fail "cluster context not isolated"
grep -q 'ebs.csi.aws.com' "$STORAGE_MANIFEST" || fail "EKS did not install a CSI-backed default"
grep -q WaitForFirstConsumer "$STORAGE_MANIFEST" || fail "EKS storage lost topology-aware binding"
grep -q 'reclaimPolicy: Delete' "$STORAGE_MANIFEST" || fail "test volumes can outlive their claims"
grep -Fq "rtc-owner=$owner" "$STORAGE_MANIFEST" || fail "test disks lost the run ownership tag"
grep -Fq 'rtc-cluster=rtc-eks-123-2' "$STORAGE_MANIFEST" || fail "test disks lost their cluster tag"
grep -Fq 'rtc-test-volume=true' "$STORAGE_MANIFEST" || fail "test disks cannot be distinguished from node root disks"
grep -q create-workspace "$CALL_LOG" || fail "managed setup did not use existing environment bootstrap"
reset_calls
MOCK_EXISTS=true MOCK_CLUSTER_MISSING=false bash "$tmp/scripts/managed-kubernetes-cluster.sh" delete eks
grep -q 'kubectl delete namespace radius-recipe-validation' "$CALL_LOG" || fail "PVC cleanup must precede EKS deletion"
grep -q 'kubectl delete service envoy -n radius-system' "$CALL_LOG" || fail "load balancer cleanup was omitted"
grep -q 'kubectl wait --for=delete persistentvolume/test-disk' "$CALL_LOG" || fail "disk deletion must finish before EKS deletion"
grep -q 'kubectl wait --for=delete persistentvolume/dapr-disk' "$CALL_LOG" || fail "Dapr disks can outlive EKS deletion"
[[ "$(tail -n1 "$CALL_LOG")" == 'eksctl delete cluster --name rtc-eks-123-2 --region test-region --wait' ]] ||
    fail "EKS was deleted before Kubernetes cloud resources"

cat >"$tmp/bin/rad" <<'EOF'
#!/bin/bash
echo "rad $*" >>"$CALL_LOG"
EOF
cat >"$tmp/bin/helm" <<'EOF'
#!/bin/bash
echo "helm $*" >>"$CALL_LOG"
EOF
chmod +x "$tmp/bin/rad" "$tmp/bin/helm"
reset_calls
bash "$root/.github/scripts/install-test-radius.sh"
grep -Fxq 'rad install kubernetes --set rp.publicEndpointOverride=localhost:8081 --set dashboard.enabled=false' "$CALL_LOG" ||
    fail "shared installer changed the default Radius install"
grep -q 'helm upgrade --install dapr' "$CALL_LOG" || fail "shared installer lost Dapr"
grep -q radius-hpa-manager "$STORAGE_MANIFEST" || fail "shared installer lost HPA permissions"
reset_calls
AZURE_WORKLOAD_IDENTITY_ENABLED=true AZURE_CLIENT_ID=test-client bash "$root/.github/scripts/install-test-radius.sh"
grep -q -- '--set global.azureWorkloadIdentity.enabled=true' "$CALL_LOG" ||
    fail "shared installer lost the KinD Azure workload identity option"

# Exercise the real pack orchestration and entry selection, not cloud APIs.
cp "$root/.github/scripts/"*.sh "$tmp/scripts/"
fixture="$tmp/repo"
mkdir -p "$fixture/recipe-packs/kubernetes" "$fixture/.github/build"
cp "$root/.github/build/recipe-registry.yaml" "$fixture/.github/build/"
cat >"$fixture/recipe-packs/kubernetes/default.bicep" <<'EOF'
extension radius
resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'default'
  properties: {
    recipes: {
      'Radius.Data/widgets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/widgets:latest'
      }
      'Radius.Data/sqlServerDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/sqlserverdatabases:latest'
      }
      'Radius.Compute/containerImages': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containerimages:latest'
      }
    }
  }
}
EOF
mkdir -p "$fixture/recipe-packs/kubernetes-terraform"
cat >"$fixture/recipe-packs/kubernetes-terraform/terraform.bicep" <<'EOF'
extension radius
param containerImagesRegistry string
resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'kubernetes-terraform'
  properties: {
    recipes: {
      'Radius.Data/widgets': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/widgets/recipes/kubernetes/terraform?ref=0123456789012345678901234567890123456789'
      }
      'Radius.Data/sqlServerDatabases': {
        kind: 'terraform'
        source: 'git::https://github.com/radius-project/resource-types-contrib.git//Data/sqlServerDatabases/recipes/kubernetes/terraform?ref=0123456789012345678901234567890123456789'
      }
    }
  }
}
EOF
for type in Data/widgets Data/sqlServerDatabases Compute/containerImages AI/models; do
    mkdir -p "$fixture/$type/recipes/kubernetes/bicep" "$fixture/$type/recipes/kubernetes/terraform" "$fixture/$type/test"
    printf 'param context object\n' >"$fixture/$type/recipes/kubernetes/bicep/main.bicep"
    printf 'variable "context" {}\n' >"$fixture/$type/recipes/kubernetes/terraform/main.tf"
    printf 'param applicationName string\n' >"$fixture/$type/test/app.bicep"
    printf 'namespace: Radius.%s\ntypes: {}\n' "${type%%/*}" >"$fixture/$type/${type##*/}.yaml"
done
reset_calls
RTC_REPO_ROOT="$fixture" bash "$tmp/scripts/managed-kubernetes-preflight.sh" >"$tmp/selected-types"
! grep -q AI/models "$tmp/selected-types" || fail "preflight selected an unrelated type"
mv "$fixture/Data/widgets/recipes/kubernetes/terraform/main.tf" "$tmp/held-main.tf"
if RTC_REPO_ROOT="$fixture" bash "$tmp/scripts/managed-kubernetes-preflight.sh" >"$tmp/preflight-output" 2>&1; then
    fail "missing Terraform backend passed offline preflight"
fi
grep -q 'missing Kubernetes Terraform backend for Data/widgets' "$tmp/preflight-output" ||
    fail "missing backend error did not name the prerequisite"
if RTC_REPO_ROOT="$fixture" bash "$tmp/scripts/test-managed-kubernetes-packs.sh" >"$tmp/pack-output" 2>&1; then
    fail "pack runner accepted a missing Terraform backend"
fi
[[ ! -s "$CALL_LOG" ]] || fail "missing backend caused cloud or Kubernetes calls"
mv "$tmp/held-main.tf" "$fixture/Data/widgets/recipes/kubernetes/terraform/main.tf"
printf '\nparam unknownRequired string\n' >>"$fixture/recipe-packs/kubernetes-terraform/terraform.bicep"
if RTC_REPO_ROOT="$fixture" bash "$tmp/scripts/managed-kubernetes-preflight.sh" >"$tmp/preflight-output" 2>&1; then
    fail "unknown required pack parameter passed offline preflight"
fi
[[ ! -s "$CALL_LOG" ]] || fail "unknown pack parameter caused cloud or Kubernetes calls"
sed -i '/^param unknownRequired string$/d' "$fixture/recipe-packs/kubernetes-terraform/terraform.bicep"
mv "$fixture/Data/sqlServerDatabases/test/app.bicep" "$tmp/held-sql-app.bicep"
RTC_REPO_ROOT="$fixture" RTC_SQLSERVER_ACCEPT_EULA=N \
    bash "$tmp/scripts/managed-kubernetes-preflight.sh" >/dev/null
if RTC_REPO_ROOT="$fixture" RTC_SQLSERVER_ACCEPT_EULA=Y \
    bash "$tmp/scripts/managed-kubernetes-preflight.sh" >"$tmp/preflight-output" 2>&1; then
    fail "consented SQL test without an application passed offline preflight"
fi
grep -q 'missing test/app.bicep for Data/sqlServerDatabases' "$tmp/preflight-output" ||
    fail "missing SQL test application was not reported"
mv "$tmp/held-sql-app.bicep" "$fixture/Data/sqlServerDatabases/test/app.bicep"
for script in build-resource-type build-bicep-recipe build-terraform-recipe update-bicepconfig; do
    # shellcheck disable=SC2016
    printf '#!/bin/bash\necho "%s $*" >>"$CALL_LOG"\n' "$script" >"$tmp/scripts/$script.sh"
done
cat >"$tmp/bin/rad" <<'EOF'
#!/bin/bash
echo "rad $*" >>"$CALL_LOG"
if [[ "$1 $2" == 'resource-type list' ]]; then
    echo 'Radius.Data/widgets'
elif [[ "$1 $2" == 'env show' ]]; then
    echo '{"location":"global","tags":{"keep":"tag"},"properties":{"providers":{"kubernetes":{"namespace":"radius-recipe-validation"}},"recipePacks":[{"name":"existing"}],"recipeParameters":{"Radius.Data/widgets":{"keep":"value"}}}}'
elif [[ "$1 $2" == 'resource create' ]]; then
    [[ "$3 $4 $5" == 'Radius.Core/environments default -f' ]] || exit 1
    cp "$6" "$RUNNER_TEMP/consented-environment.json"
elif [[ "$1" == deploy ]]; then
    cp "$2" "$RUNNER_TEMP/captured-$(basename "$2")"
fi
EOF
cat >"$tmp/bin/curl" <<'EOF'
#!/bin/bash
exit 0
EOF
cat >"$tmp/scripts/test-recipe-pack-entry.sh" <<'EOF'
#!/bin/bash
echo "entry $1 kind=$RTC_RECIPE_PACK_TEST_KIND" >>"$CALL_LOG"
[[ "$RTC_RECIPE_PACK_TEST_KIND" != "${FAIL_ENTRY_KIND:-}" ]]
EOF
chmod +x "$tmp/bin/"* "$tmp/scripts/"*.sh
reset_calls
if (
    cd "$fixture"
    RTC_REPO_ROOT="$fixture" MOCK_OWNER=foreign bash "$tmp/scripts/test-managed-kubernetes-packs.sh"
) >"$tmp/pack-output" 2>&1; then
    fail "managed pack tests accepted an unowned Kubernetes context"
fi
! grep -q 'kubectl create namespace' "$CALL_LOG" || fail "unowned context was changed"
reset_calls
(
    cd "$fixture"
    RTC_REPO_ROOT="$fixture" bash "$tmp/scripts/test-managed-kubernetes-packs.sh"
) >"$tmp/pack-output" 2>&1 || { cat "$tmp/pack-output"; fail "managed pack orchestration failed"; }
grep -q 'entry Data/widgets kind=bicep' "$CALL_LOG" || fail "checked-in Bicep pack was not tested"
grep -q 'entry Data/widgets kind=terraform' "$CALL_LOG" || fail "Terraform equivalent was not tested"
grep -q 'rad deploy .*kubernetes-terraform.bicep.*--parameters containerImagesRegistry=localhost:5000' "$CALL_LOG" ||
    fail "checked-in Terraform pack did not receive its shared required test parameter"
grep -Fq 'ref=0123456789012345678901234567890123456789' "$tmp/captured-kubernetes-terraform.bicep" ||
    fail "checked-in Terraform source pin was rewritten"
! grep -q '^entry Data/sqlServerDatabases' "$CALL_LOG" || fail "SQL license terms were silently accepted"
! grep -q '^rad resource create' "$CALL_LOG" || fail "Environment consent was written without approval"
! grep -q '^entry Compute/containerImages' "$CALL_LOG" || fail "containerImages exclusion was bypassed"
! grep -q 'build-resource-type.*Data/widgets' "$CALL_LOG" || fail "registered resource type was rebuilt"
grep -q 'rad bicep publish-extension.*Data/widgets/widgets.yaml' "$CALL_LOG" ||
    fail "registered type lost its local extension"
! grep -q 'AI/models' "$CALL_LOG" || fail "unselected AI recipes were built or tested"
grep -q 'reciperegistry.radius-recipe-registry.svc.cluster.local:5000/' "$tmp/captured-kubernetes.bicep" ||
    fail "managed Bicep sources still depend on KinD networking"
! grep -q 'Radius.AI/models' "$tmp/captured-managedterraform.bicep" || fail "Terraform pack gained unselected entries"
reset_calls
if (
    cd "$fixture"
    RTC_REPO_ROOT="$fixture" FAIL_ENTRY_KIND=bicep bash "$tmp/scripts/test-managed-kubernetes-packs.sh"
) >"$tmp/pack-output" 2>&1; then
    fail "managed orchestration hid the Bicep failure"
fi
grep -q 'entry Data/widgets kind=terraform' "$CALL_LOG" || fail "Bicep failure prevented Terraform coverage"

for consent in N invalid Y; do
    reset_calls
    if (
        cd "$fixture"
        RTC_REPO_ROOT="$fixture" RTC_SQLSERVER_ACCEPT_EULA="$consent" \
            bash "$tmp/scripts/test-managed-kubernetes-packs.sh"
    ) >"$tmp/pack-output" 2>&1; then
        [[ "$consent" != invalid ]] || fail "invalid EULA value was accepted"
    else
        [[ "$consent" == invalid ]] || { cat "$tmp/pack-output"; fail "consent $consent failed"; }
    fi
    if [[ "$consent" == invalid ]]; then
        [[ ! -s "$CALL_LOG" ]] || fail "invalid EULA value mutated the cluster"
    elif [[ "$consent" == Y ]]; then
        grep -q '^entry Data/sqlServerDatabases kind=bicep' "$CALL_LOG" || fail "consented Bicep SQL test was skipped"
        grep -q '^entry Data/sqlServerDatabases kind=terraform' "$CALL_LOG" || fail "consented Terraform SQL test was skipped"
        grep -q "sqlServerAcceptEula: 'Y'" "$tmp/captured-managedterraform.bicep" || fail "generated SQL pack lost consent"
        jq -e '.location == "global" and .tags.keep == "tag" and (.properties |
            .recipeParameters["Radius.Data/sqlServerDatabases"].sqlServerAcceptEula == "Y" and
            .recipeParameters["Radius.Data/widgets"].keep == "value" and
            .providers.kubernetes.namespace == "radius-recipe-validation" and
            .recipePacks[0].name == "existing")' "$tmp/consented-environment.json" >/dev/null ||
            fail "consent replaced unrelated Environment configuration"
    else
        ! grep -q '^entry Data/sqlServerDatabases' "$CALL_LOG" || fail "N supplied SQL consent"
        ! grep -q '^rad resource create' "$CALL_LOG" || fail "N changed the Environment consent"
    fi
done

reset_calls
mv "$fixture/Data/widgets/recipes" "$tmp/released-recipes"
(
    cd "$fixture"
    RTC_REPO_ROOT="$fixture" RTC_MANAGED_SOURCE_MODE=published RTC_SQLSERVER_ACCEPT_EULA=Y \
        bash "$tmp/scripts/test-managed-kubernetes-packs.sh"
) >"$tmp/pack-output" 2>&1 || { cat "$tmp/pack-output"; fail "released pack testing failed"; }
! grep -Eq 'build-(bicep|terraform)-recipe|kubectl create namespace radius-recipe-registry|managedterraform' "$CALL_LOG" ||
    fail "release validation rebuilt or replaced published recipes"
grep -q 'entry Data/widgets kind=bicep' "$CALL_LOG" || fail "released pack entries were not exercised"
grep -q 'rad deploy .*terraform.bicep.*--parameters containerImagesRegistry=localhost:5000' "$CALL_LOG" ||
    fail "released Terraform pack did not receive its shared required test parameter"
grep -Fq 'ref=0123456789012345678901234567890123456789' "$tmp/captured-terraform.bicep" ||
    fail "release validation changed the authored Terraform source pin"
grep -q 'ghcr.io/radius-project/kube-recipes/widgets:latest' "$tmp/captured-default.bicep" ||
    fail "release validation changed the authored published source"

python3 - "$root" <<'PY'
from pathlib import Path
import json
import os
import re
import subprocess
import sys
import textwrap
import tempfile

root = Path(sys.argv[1])
workflow = (root / ".github/workflows/managed-kubernetes-recipe-pack-tests.yaml").read_text()
reuse = (root / ".github/workflows/test-managed-kubernetes-recipes.yaml").read_text()
assert "  pull_request_target:" in workflow
assert "  merge_group:" not in workflow
assert "matrix:" not in workflow + reuse
assert "environment: ${{ inputs.provider == 'aks' && 'azure' || 'aws' }}" in reuse
assert "needs: approval" in reuse
assert "needs: preflight" in reuse
preflight = reuse.split("  preflight:", 1)[1].split("\n  test:", 1)[0]
assert "run: bash .github/scripts/managed-kubernetes-preflight.sh" in preflight
assert "id-token:" not in preflight and "secrets." not in preflight
assert "always() && steps.cluster.outputs.cleanup == 'true'" in reuse
assert "persist-credentials: false" in reuse
config = preflight.split("      - name: Check provider configuration before cloud login", 1)[1]
script = textwrap.dedent(config.split("        run: |\n", 1)[1])
for provider, aks, eks, account, allowed in [
    ("aks", "", "us-west-2", "", False), ("eks", "westus3", "", "123456789012", False),
    ("eks", "", "us-west-2", "", False), ("other", "westus3", "us-west-2", "123456789012", False),
    ("aks", "westus3", "", "", True), ("eks", "", "us-west-2", "123456789012", True),
]:
    result = subprocess.run(["bash", "-c", script],
        env={**os.environ, "PROVIDER": provider, "AKS_REGION": aks, "EKS_REGION": eks,
            "ACCOUNT": account, "INVALID_MODE": "false"},
        capture_output=True)
    assert (result.returncode == 0) == allowed, (provider, aks, eks, account, result.stderr)

# Exercise the actual fail-closed gate expression for each event and outcome.
gate = preflight.split("    if: >-\n", 1)[1].split("    name:", 1)[0].strip()
repo = "radius-project/resource-types-contrib"
for event, head, approval, cancelled, allowed in [
    ("schedule", "", "skipped", False, True),
    ("workflow_dispatch", "", "skipped", False, True),
    ("merge_group", "", "skipped", False, True),
    ("pull_request_target", repo, "skipped", False, True),
    ("pull_request_target", "fork/repo", "skipped", False, False),
    ("pull_request_target", "fork/repo", "success", False, True),
    ("pull_request_target", "fork/repo", "failure", False, False),
    ("pull_request_target", "fork/repo", "cancelled", False, False),
    ("pull_request_target", repo, "success", True, False),
]:
    context = {
        "github.repository": repo, "github.event_name": event,
        "github.event.pull_request.head.repo.full_name": head,
        "needs.approval.result": approval,
    }
    expression = re.sub(r"(?:github|needs)\.[A-Za-z0-9_.]+",
        lambda match: repr(context[match[0]]), gate)
    expression = expression.replace("!cancelled()", str(not cancelled))
    expression = expression.replace("&&", " and ").replace("||", " or ")
    assert eval(" ".join(expression.split()), {"__builtins__": {}}) == allowed, (event, head, approval)

nightly = (root / ".github/workflows/nightly-recipe-pack-tests.yaml").read_text()
release = (root / ".github/workflows/release-candidate-recipe-pack-tests.yaml").read_text()
recovery = (root / ".github/workflows/cleanup-managed-kubernetes.yaml").read_text()
for caller in (workflow, nightly, release, recovery):
    assert caller.count("uses: ./.github/workflows/test-managed-kubernetes-recipes.yaml") == 2
    assert "provider: aks" in caller and "provider: eks" in caller
assert "release: true" in release and "version: ${{ inputs.version }}" in release
assert "schedule:" in nightly and "schedule:" in recovery
assert "cleanup-only: true" in recovery
assert "cancel-in-progress: false" in reuse
assert "ref: ${{ github.event.pull_request.head.sha || github.sha }}" in reuse
assert reuse.index("Reject stale pull request") < reuse.index("- name: Azure Login")
assert reuse.index("Select released sources\n") < reuse.index("- name: Install Radius CLI")
assert "RTC_SQLSERVER_ACCEPT_EULA: ${{ vars.RTC_SQLSERVER_ACCEPT_EULA }}" in reuse
assert "RTC_AKS_TESTS_ENABLED" not in reuse and "RTC_EKS_TESTS_ENABLED" not in reuse
filters = workflow.split("          files: |\n", 1)[1].split("      - name:", 1)[0]
assert "**/recipes/kubernetes/**" in filters and "recipe-packs/kubernetes*/**" in filters
assert "Dapr/*/test/**" in filters and "Dapr/*/*.yaml" in filters
assert ".github/" not in filters and "Makefile" not in filters and "bicepconfig.json" not in filters

protection_step = reuse.split("      - name: Verify external approval protection", 1)[1].split("\n      - name:", 1)[0]
protection_script = textwrap.dedent(protection_step.split("        run: |\n", 1)[1])
assert reuse.index("Verify external approval protection") < reuse.index("Checkout approved ref")
assert "github.event.pull_request.head.repo.full_name != github.repository" in protection_step
with tempfile.TemporaryDirectory() as directory:
    directory = Path(directory)
    gh = directory / "gh"
    gh.write_text('#!/bin/bash\n[[ "${LOOKUP_STATUS:-0}" == 0 ]] || exit "$LOOKUP_STATUS"\ncat "$PROTECTION_JSON"\n')
    gh.chmod(0o755)
    record = directory / "protection.json"
    for rules, status, allowed in [
        ([], "0", False),
        ([{"type": "wait_timer"}], "0", False),
        ([{"type": "required_reviewers", "reviewers": []}], "0", False),
        ([{"type": "required_reviewers", "reviewers": [{"reviewer": {"id": 1}}]}], "0", True),
        ([{"type": "required_reviewers", "reviewers": [{"reviewer": {"id": 1}}]}], "1", False),
    ]:
        record.write_text(json.dumps({"protection_rules": rules}))
        result = subprocess.run(["bash", "-c", protection_script],
            env={**os.environ, "PATH": f"{directory}:{os.environ['PATH']}", "PROTECTION_JSON": str(record),
                "APPROVAL_ENVIRONMENT": "aws", "LOOKUP_STATUS": status}, capture_output=True)
        assert (result.returncode == 0) == allowed, (rules, status)

stale_step = reuse.split("      - name: Reject stale pull request", 1)[1].split("\n      - name:", 1)[0]
stale_script = textwrap.dedent(stale_step.split("        run: |\n", 1)[1])
with tempfile.TemporaryDirectory() as directory:
    directory = Path(directory)
    gh = directory / "gh"
    gh.write_text('#!/bin/bash\ncat "$PR_JSON"\n')
    gh.chmod(0o755)
    record = directory / "pr.json"
    for state, sha, allowed in [("open", "approved", True), ("open", "new", False), ("closed", "approved", False)]:
        record.write_text(json.dumps({"state": state, "head": {"sha": sha}}))
        result = subprocess.run(["bash", "-c", stale_script],
            env={**os.environ, "PATH": f"{directory}:{os.environ['PATH']}", "PR_JSON": str(record),
                "PR": "123", "EXPECTED_SHA": "approved"},
            capture_output=True)
        assert (result.returncode == 0) == allowed, (state, sha)

release_ref = preflight.split("      - name: Require main for published release validation", 1)[1].split("\n      - name:", 1)[0]
script = textwrap.dedent(release_ref.split("        run: |\n", 1)[1])
for ref, allowed in [("refs/heads/main", True), ("refs/heads/feature", False)]:
    result = subprocess.run(["bash", "-c", script], env={**os.environ, "GITHUB_REF": ref}, capture_output=True)
    assert (result.returncode == 0) == allowed

aggregate = workflow.split("      - name: Require both providers for relevant changes", 1)[1]
script = textwrap.dedent(aggregate.split("        run: |\n", 1)[1])
for relevant, aks, eks, paths, allowed in [
    ("false", "skipped", "skipped", "success", True),
    ("true", "success", "success", "success", True),
    ("true", "success", "failure", "success", False),
    ("true", "skipped", "success", "success", False),
    ("true", "success", "cancelled", "success", False),
    ("", "skipped", "skipped", "failure", False),
]:
    result = subprocess.run(["bash", "-c", script],
        env={**os.environ, "RELEVANT": relevant, "AKS": aks, "EKS": eks, "PATHS": paths},
        capture_output=True)
    assert (result.returncode == 0) == allowed, (relevant, aks, eks, paths)
PY
echo "Managed Kubernetes ownership and workflow tests passed"
