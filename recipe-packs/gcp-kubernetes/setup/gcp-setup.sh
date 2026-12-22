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
# One-time Google Cloud setup for the gcp-kubernetes Recipe Pack on a cluster
# without a metadata server, such as kind. It creates a workload identity pool
# and an OIDC provider that trusts the cluster's service account tokens, and
# grants:
#   - pods in each Environment namespace: object access to buckets whose names
#     start with the bucket prefix, and Pub/Sub publish and subscribe on the
#     project;
#   - UCP's service account: management of buckets and Pub/Sub in the project.
#
# Safe to run again: it creates what is missing, uploads the cluster's current
# signing keys (a recreated kind cluster has new ones), and adds grants that
# already exist without change. --dry-run reads the cluster but nothing from
# Google Cloud, and prints the gcloud commands instead of running them.
#
# Requires gcloud, kubectl, and jq. See recipe-packs/gcp-kubernetes/README.md.
# =============================================================================

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly APIS="iam.googleapis.com iamcredentials.googleapis.com
    sts.googleapis.com cloudresourcemanager.googleapis.com
    storage.googleapis.com pubsub.googleapis.com"
readonly ATTRIBUTE_MAPPING="google.subject=assertion.sub,\
attribute.namespace=assertion['kubernetes.io']['namespace'],\
attribute.service_account_name=assertion['kubernetes.io']['serviceaccount']['name']"

PROJECT=""
PROJECT_NUMBER=""
BUCKET_PREFIX=""
NAMESPACES=()
POOL="radius"
PROVIDER="kubernetes"
CONTEXT=""
UCP_NAMESPACE="radius-system"
UCP_SERVICE_ACCOUNT="ucp"
DRY_RUN=false
WORK_DIR=""

cleanup() {
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        rm -rf "${WORK_DIR}"
    fi
}
trap cleanup EXIT

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} --project ID --bucket-prefix PREFIX --namespace NS
       [--namespace NS ...] [OPTIONS]

  --project ID              Google Cloud project ID (required)
  --bucket-prefix PREFIX    objectStorageBucketNamePrefix of the pack (required)
  --namespace NS            Kubernetes namespace of a Radius Environment whose
                            apps get access (required, repeatable)
  --project-number N        Project number. Read from gcloud when not set.
  --pool ID                 Workload identity pool ID (default: radius)
  --provider ID             Pool provider ID for this cluster
                            (default: kubernetes)
  --context NAME            kubectl context of the cluster (default: current)
  --ucp-namespace NS        Namespace of Radius (default: radius-system)
  --ucp-service-account SA  UCP's service account (default: ucp)
  --dry-run                 Print the gcloud commands without running them
  -h, --help                Show this help
EOF
}

fail() {
    echo "Error: $*" >&2
    exit 1
}

# Runs a command that changes Google Cloud, or prints it with --dry-run.
run() {
    if [[ "${DRY_RUN}" == true ]]; then
        printf '%q ' "$@"
        printf '\n'
    else
        "$@"
    fi
}

kube() {
    if [[ -n "${CONTEXT}" ]]; then
        kubectl --context "${CONTEXT}" "$@"
    else
        kubectl "$@"
    fi
}

validate() {
    [[ -n "${PROJECT}" ]] || fail "--project is required"
    [[ -n "${BUCKET_PREFIX}" ]] || fail "--bucket-prefix is required"
    ((${#NAMESPACES[@]} > 0)) || fail "--namespace is required"
    # The Recipe adds a hyphen and 13 characters, and bucket names have at
    # most 63.
    [[ "${BUCKET_PREFIX}" =~ ^[a-z0-9][a-z0-9-]{0,48}$ &&
        "${BUCKET_PREFIX}" != goog* && "${BUCKET_PREFIX}" != *google* ]] ||
        fail "--bucket-prefix must be 1 to 49 lowercase letters, digits, and" \
            "hyphens that don't start with goog or contain google"
    local tool
    for tool in kubectl jq; do
        command -v "${tool}" >/dev/null || fail "${tool} is required"
    done
    if [[ "${DRY_RUN}" != true ]]; then
        command -v gcloud >/dev/null || fail "gcloud is required"
    fi
}

# Prints the state of a pool or provider (ACTIVE or DELETED), or nothing when
# it doesn't exist. Deleted ones keep their ID for 30 days.
state_of() {
    local kind="$1" id="$2"
    local -a list=(gcloud iam workload-identity-pools list)
    if [[ "${kind}" == providers ]]; then
        list=(gcloud iam workload-identity-pools providers list
            --workload-identity-pool="${POOL}")
    fi
    "${list[@]}" --project="${PROJECT}" --location=global --show-deleted \
        --format=json |
        jq -r --arg suffix "/${kind}/${id}" \
            '.[] | select(.name | endswith($suffix)) | .state'
}

ensure_pool() {
    local state=""
    [[ "${DRY_RUN}" == true ]] ||
        state="$(state_of workloadIdentityPools "${POOL}")"
    case "${state}" in
        ACTIVE) echo "Pool ${POOL} exists" ;;
        DELETED)
            run gcloud iam workload-identity-pools undelete "${POOL}" \
                --project="${PROJECT}" --location=global
            ;;
        *)
            run gcloud iam workload-identity-pools create "${POOL}" \
                --project="${PROJECT}" --location=global \
                --display-name="Radius" \
                --description="Kubernetes clusters that run Radius"
            ;;
    esac
}

# The provider trusts tokens the cluster signs, checked against the uploaded
# keys, so the cluster doesn't need a public issuer.
ensure_provider() {
    local issuer="$1" jwks="$2" state="" verb=create-oidc
    [[ "${DRY_RUN}" == true ]] ||
        state="$(state_of providers "${PROVIDER}")"
    if [[ "${state}" == DELETED ]]; then
        run gcloud iam workload-identity-pools providers undelete \
            "${PROVIDER}" --project="${PROJECT}" --location=global \
            --workload-identity-pool="${POOL}"
    fi
    [[ -z "${state}" ]] || verb=update-oidc
    run gcloud iam workload-identity-pools providers "${verb}" "${PROVIDER}" \
        --project="${PROJECT}" --location=global \
        --workload-identity-pool="${POOL}" \
        --issuer-uri="${issuer}" --jwk-json-path="${jwks}" \
        --attribute-mapping="${ATTRIBUTE_MAPPING}"
}

grant() {
    local member="$1" role="$2" condition="${3:-None}"
    run gcloud projects add-iam-policy-binding "${PROJECT}" \
        --member="${member}" --role="${role}" --condition="${condition}" \
        --format=none
}

main() {
    validate

    if [[ -z "${PROJECT_NUMBER}" ]]; then
        if [[ "${DRY_RUN}" == true ]]; then
            PROJECT_NUMBER="PROJECT_NUMBER"
        else
            PROJECT_NUMBER="$(gcloud projects describe "${PROJECT}" \
                --format='value(projectNumber)')"
        fi
    fi
    local pool_name="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}"
    local principal="principal://iam.googleapis.com/${pool_name}/subject"
    local principal_set="principalSet://iam.googleapis.com/${pool_name}"

    WORK_DIR="$(mktemp -d)"
    local jwks="${WORK_DIR}/cluster-jwks.json" issuer
    issuer="$(kube get --raw /.well-known/openid-configuration |
        jq -er .issuer)"
    kube get --raw /openid/v1/jwks >"${jwks}"
    if [[ "${DRY_RUN}" == true ]]; then
        jwks="cluster-jwks.json"
        echo "# Save the cluster's signing keys first:"
        echo "kubectl ${CONTEXT:+--context ${CONTEXT} }get --raw" \
            "/openid/v1/jwks > ${jwks}"
    fi

    # shellcheck disable=SC2086 # APIS is a list of service names.
    run gcloud services enable ${APIS} --project="${PROJECT}"
    ensure_pool
    ensure_provider "${issuer}" "${jwks}"

    local namespace
    for namespace in "${NAMESPACES[@]}"; do
        local apps="${principal_set}/attribute.namespace/${namespace}"
        grant "${apps}" roles/storage.objectUser \
            "expression=resource.name.startsWith(\"projects/_/buckets/${BUCKET_PREFIX}-\"),title=Radius buckets ${BUCKET_PREFIX}"
        grant "${apps}" roles/pubsub.publisher
        grant "${apps}" roles/pubsub.subscriber
    done

    local ucp="${principal}/system:serviceaccount:${UCP_NAMESPACE}:${UCP_SERVICE_ACCOUNT}"
    grant "${ucp}" roles/storage.admin
    grant "${ucp}" roles/pubsub.editor

    local provider_name="${pool_name}/providers/${PROVIDER}"
    cat <<EOF

Recipe Pack parameters:
  workloadIdentityProvider=${provider_name}
  objectStorageBucketNamePrefix=${BUCKET_PREFIX}

UCP federates with the same provider: give its pod a projected token with
audience https://iam.googleapis.com/${provider_name}
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --project) PROJECT="$2"; shift 2 ;;
        --project-number) PROJECT_NUMBER="$2"; shift 2 ;;
        --bucket-prefix) BUCKET_PREFIX="$2"; shift 2 ;;
        --namespace) NAMESPACES+=("$2"); shift 2 ;;
        --pool) POOL="$2"; shift 2 ;;
        --provider) PROVIDER="$2"; shift 2 ;;
        --context) CONTEXT="$2"; shift 2 ;;
        --ucp-namespace) UCP_NAMESPACE="$2"; shift 2 ;;
        --ucp-service-account) UCP_SERVICE_ACCOUNT="$2"; shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; fail "unknown option $1" ;;
    esac
done

main
