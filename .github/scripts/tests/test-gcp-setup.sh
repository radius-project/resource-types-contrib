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

# Tests recipe-packs/gcp-kubernetes/setup/gcp-setup.sh against stub gcloud and
# kubectl commands: what it creates, updates, and undeletes for each state of
# the pool and provider, the grants, and that --dry-run calls no gcloud.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly SETUP="${REPO_ROOT}/recipe-packs/gcp-kubernetes/setup/gcp-setup.sh"
WORK_DIR="$(mktemp -d)"
readonly WORK_DIR
trap 'rm -rf "${WORK_DIR}"' EXIT
readonly CALLS="${WORK_DIR}/calls.log"
readonly POOL_NAME="projects/999/locations/global/workloadIdentityPools/radius"

mkdir -p "${WORK_DIR}/bin"
cat >"${WORK_DIR}/bin/gcloud" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ "${GCLOUD_FORBIDDEN:-}" != true ]] || { echo "gcloud must not run" >&2; exit 1; }
echo "gcloud $*" >>"${CALLS}"
case "$*" in
    "projects describe "*) echo 999 ;;
    "iam workload-identity-pools list "*)
        [[ -z "${POOL_STATE}" ]] && echo '[]' ||
            echo "[{\"name\":\"projects/999/locations/global/workloadIdentityPools/radius-old\",\"state\":\"ACTIVE\"},{\"name\":\"projects/999/locations/global/workloadIdentityPools/radius\",\"state\":\"${POOL_STATE}\"}]"
        ;;
    "iam workload-identity-pools providers list "*)
        [[ -z "${PROVIDER_STATE}" ]] && echo '[]' ||
            echo "[{\"name\":\"projects/999/locations/global/workloadIdentityPools/radius/providers/kubernetes\",\"state\":\"${PROVIDER_STATE}\"}]"
        ;;
    *-oidc*)
        for arg in "$@"; do
            [[ "${arg}" != --jwk-json-path=* ]] || echo "jwks $(cat "${arg#*=}")" >>"${CALLS}"
        done
        ;;
esac
EOF
cat >"${WORK_DIR}/bin/kubectl" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ "$1 $2" == "--context kind-test" ]] || { echo "kubectl needs the context" >&2; exit 1; }
case "$5" in
    /.well-known/openid-configuration) echo '{"issuer":"https://kubernetes.default.svc.cluster.local"}' ;;
    /openid/v1/jwks) echo '{"keys":[{"kid":"current"}]}' ;;
    *) exit 1 ;;
esac
EOF
chmod +x "${WORK_DIR}/bin/gcloud" "${WORK_DIR}/bin/kubectl"
export PATH="${WORK_DIR}/bin:${PATH}" CALLS

fail() {
    echo "FAIL: $*" >&2
    if [[ -f "${CALLS}" ]]; then
        cat "${CALLS}" >&2
    fi
    exit 1
}

# Runs the setup for a pool state and provider state, and keeps its calls.
setup() {
    rm -f "${CALLS}"
    POOL_STATE="$1" PROVIDER_STATE="$2" bash "${SETUP}" \
        --project contoso-dev --bucket-prefix contoso-radius \
        --namespace apps-a --namespace apps-b --context kind-test \
        >"${WORK_DIR}/out.txt"
}

expect_call() {
    grep -qF -- "$1" "${CALLS}" || fail "expected a call with: $1"
}

expect_no_call() {
    if grep -qF -- "$1" "${CALLS}"; then
        fail "unexpected call with: $1"
    fi
}

# Nothing exists: create the pool and provider with the cluster's issuer and
# keys, and grant both namespaces and UCP.
setup "" ""
expect_call "gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com"
expect_call "gcloud iam workload-identity-pools create radius --project=contoso-dev --location=global"
expect_call "gcloud iam workload-identity-pools providers create-oidc kubernetes --project=contoso-dev --location=global --workload-identity-pool=radius --issuer-uri=https://kubernetes.default.svc.cluster.local"
expect_call "attribute.namespace=assertion['kubernetes.io']['namespace']"
expect_call 'jwks {"keys":[{"kid":"current"}]}'
for namespace in apps-a apps-b; do
    member="--member=principalSet://iam.googleapis.com/${POOL_NAME}/attribute.namespace/${namespace}"
    expect_call "${member} --role=roles/storage.objectUser --condition=expression=resource.name.startsWith(\"projects/_/buckets/contoso-radius-\"),title=Radius buckets contoso-radius"
    expect_call "${member} --role=roles/pubsub.publisher --condition=None"
    expect_call "${member} --role=roles/pubsub.subscriber --condition=None"
done
ucp="--member=principal://iam.googleapis.com/${POOL_NAME}/subject/system:serviceaccount:radius-system:ucp"
expect_call "${ucp} --role=roles/storage.admin --condition=None"
expect_call "${ucp} --role=roles/pubsub.editor --condition=None"
expect_no_call "update-oidc"
expect_no_call "undelete"
grep -qF "workloadIdentityProvider=${POOL_NAME}/providers/kubernetes" "${WORK_DIR}/out.txt" ||
    fail "the setup must print the workloadIdentityProvider pack parameter"

# Both exist: create nothing, and upload the cluster's current keys.
setup ACTIVE ACTIVE
expect_no_call "workload-identity-pools create "
expect_no_call "create-oidc"
expect_call "gcloud iam workload-identity-pools providers update-oidc kubernetes"
expect_call 'jwks {"keys":[{"kid":"current"}]}'

# Deleted ones keep their IDs for 30 days, so restore them.
setup DELETED DELETED
expect_call "gcloud iam workload-identity-pools undelete radius"
expect_call "gcloud iam workload-identity-pools providers undelete kubernetes"
expect_call "gcloud iam workload-identity-pools providers update-oidc kubernetes"
expect_no_call "workload-identity-pools create "

# --dry-run reads the cluster but never runs gcloud.
GCLOUD_FORBIDDEN=true bash "${SETUP}" --project contoso-dev \
    --bucket-prefix contoso-radius --namespace apps-a --context kind-test \
    --dry-run >"${WORK_DIR}/dry-run.txt" || fail "--dry-run must not run gcloud"
grep -q "^gcloud iam workload-identity-pools providers create-oidc kubernetes " "${WORK_DIR}/dry-run.txt" ||
    fail "--dry-run must print the gcloud commands"
grep -qF "projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/radius" "${WORK_DIR}/dry-run.txt" ||
    fail "--dry-run without --project-number must print a placeholder"

# Bad input fails before any call.
for args in "--bucket-prefix contoso-radius --namespace a" \
    "--project p --namespace a" \
    "--project p --bucket-prefix contoso-radius" \
    "--project p --bucket-prefix Contoso --namespace a" \
    "--project p --bucket-prefix google-x --namespace a"; do
    rm -f "${CALLS}"
    # shellcheck disable=SC2086 # Each entry is a list of arguments.
    if bash "${SETUP}" ${args} --context kind-test >/dev/null 2>&1; then
        fail "the setup must reject: ${args}"
    fi
    [[ ! -f "${CALLS}" ]] || fail "the setup must not call gcloud for: ${args}"
done

echo "GCP setup tests passed"
