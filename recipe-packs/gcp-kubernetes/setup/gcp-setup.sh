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
# One-time Google Cloud setup for the gcp-kubernetes Recipe Pack.
#
# On a cluster without a metadata server, such as kind, it creates a workload
# identity pool and an OIDC provider that trusts the cluster's service account
# tokens, and grants:
#   - pods in each Environment namespace: object access to buckets whose names
#     start with the bucket prefix, and Pub/Sub publish and subscribe on the
#     project;
#   - UCP's service account: management of buckets and Pub/Sub in the project.
#
# With --gke, it uses the GKE cluster's built-in pool, PROJECT.svc.id.goog,
# instead. It checks that the cluster has Workload Identity Federation for GKE
# and grants the pods in each namespace the same app access.
#
# Safe to run again: it creates what is missing, uploads the cluster's current
# signing keys (a recreated kind cluster has new ones), and adds grants that
# already exist without change. --remove deletes the namespaces' app grants
# that a setup with the same options adds, and keeps the pool, the provider,
# and UCP's grants, which other Environments share. --dry-run reads nothing
# from Google Cloud and prints the gcloud commands that change it.
#
# Requires gcloud and jq, and kubectl without --gke. See
# recipe-packs/gcp-kubernetes/README.md.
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
readonly NAMESPACE_PATTERN='^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$'

PROJECT=""
PROJECT_NUMBER=""
BUCKET_PREFIX=""
NAMESPACES=()
POOL="radius"
PROVIDER="kubernetes"
CONTEXT=""
UCP_NAMESPACE="radius-system"
UCP_SERVICE_ACCOUNT="ucp"
GKE=false
GKE_CLUSTER=""
GKE_LOCATION=""
REMOVE=false
DRY_RUN=false
WORK_DIR=""
POLICY=""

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
  --gke                     The cluster is GKE: use its built-in pool
  --cluster NAME            GKE cluster name (required with --gke)
  --location LOCATION       GKE cluster region or zone (required with --gke)
  --pool ID                 Workload identity pool ID (default: radius)
  --provider ID             Pool provider ID for this cluster
                            (default: kubernetes)
  --context NAME            kubectl context of the cluster (default: current)
  --ucp-namespace NS        Namespace of Radius (default: radius-system)
  --ucp-service-account SA  UCP's service account (default: ucp)
  --remove                  Delete the namespaces' app grants instead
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
    [[ "${PROJECT}" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] ||
        fail "--project must be a Google Cloud project ID"
    [[ -z "${PROJECT_NUMBER}" || "${PROJECT_NUMBER}" =~ ^[1-9][0-9]{5,18}$ ]] ||
        fail "--project-number must be a Google Cloud project number"
    [[ -n "${BUCKET_PREFIX}" ]] || fail "--bucket-prefix is required"
    ((${#NAMESPACES[@]} > 0)) || fail "--namespace is required"
    # The Recipe adds a hyphen and 13 characters, and bucket names have at
    # most 63. The prefix also goes into an IAM condition, so it can't hold
    # quotes.
    [[ "${BUCKET_PREFIX}" =~ ^[a-z0-9][a-z0-9-]{0,48}$ &&
        "${BUCKET_PREFIX}" != goog* && "${BUCKET_PREFIX}" != *google* ]] ||
        fail "--bucket-prefix must be 1 to 49 lowercase letters, digits, and" \
            "hyphens that don't start with goog or contain google"
    local namespace
    for namespace in "${NAMESPACES[@]}"; do
        [[ "${namespace}" =~ ${NAMESPACE_PATTERN} ]] ||
            fail "--namespace ${namespace} is not a Kubernetes namespace name"
    done
    if [[ "${GKE}" == true ]]; then
        [[ "${GKE_CLUSTER}" =~ ^[a-z]([-a-z0-9]{0,38}[a-z0-9])?$ ]] ||
            fail "--gke needs --cluster with the GKE cluster name"
        [[ "${GKE_LOCATION}" =~ ^[a-z]+-[a-z]+[0-9]{1,2}(-[a-z])?$ ]] ||
            fail "--gke needs --location with the cluster's region or zone"
    fi
    command -v jq >/dev/null || fail "jq is required"
    if [[ "${GKE}" != true && "${REMOVE}" != true ]]; then
        command -v kubectl >/dev/null || fail "kubectl is required"
    fi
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

# GKE gives pods Google credentials only when the cluster uses the project's
# pool and, on Standard clusters, every node pool runs the GKE metadata server.
check_gke_cluster() {
    local where=(--location="${GKE_LOCATION}" --project="${PROJECT}")
    local pool="${PROJECT}.svc.id.goog"
    if [[ "${DRY_RUN}" == true ]]; then
        echo "# Check that cluster ${GKE_CLUSTER} uses workload pool ${pool}" \
            "and, on Standard, GKE_METADATA on every node pool."
        return
    fi
    local cluster actual missing
    cluster="$(gcloud container clusters describe "${GKE_CLUSTER}" \
        "${where[@]}" --format=json)"
    actual="$(jq -r '.workloadIdentityConfig.workloadPool // ""' \
        <<<"${cluster}")"
    [[ "${actual}" == "${pool}" ]] ||
        fail "cluster ${GKE_CLUSTER} doesn't use workload pool ${pool}." \
            "Run: gcloud container clusters update ${GKE_CLUSTER}" \
            "${where[*]} --workload-pool=${pool}"
    [[ "$(jq -r '.autopilot.enabled // false' <<<"${cluster}")" != true ]] ||
        return 0
    missing="$(jq -r '.nodePools[]? |
        select(.config.workloadMetadataConfig.mode != "GKE_METADATA") |
        .name' <<<"${cluster}")"
    [[ -z "${missing}" ]] ||
        fail "node pools of ${GKE_CLUSTER} don't run the GKE metadata" \
            "server: ${missing//$'\n'/, }. For each, run: gcloud container" \
            "node-pools update POOL --cluster=${GKE_CLUSTER} ${where[*]}" \
            "--workload-metadata=GKE_METADATA"
}

# Prints the app grants for one namespace, one per line, as
# member<TAB>role<TAB>condition expression<TAB>condition title. The GKE grants
# match gkeAppBindings in the Radius Canvas extension, so either one can
# remove what the other added.
app_bindings() {
    local pool_name="$1" namespace="$2" member expression title
    if [[ "${GKE}" == true ]]; then
        member="principalSet://iam.googleapis.com/${pool_name}/namespace/${namespace}"
        expression="resource.name.startsWith(\"projects/_/buckets/${BUCKET_PREFIX}\")"
        title="radius-${BUCKET_PREFIX}"
    else
        member="principalSet://iam.googleapis.com/${pool_name}/attribute.namespace/${namespace}"
        expression="resource.name.startsWith(\"projects/_/buckets/${BUCKET_PREFIX}-\")"
        title="Radius buckets ${BUCKET_PREFIX}"
    fi
    printf '%s\t%s\t%s\t%s\n' \
        "${member}" roles/storage.objectUser "${expression}" "${title}" \
        "${member}" roles/pubsub.publisher "" "" \
        "${member}" roles/pubsub.subscriber "" ""
}

# The gcloud --condition value for an expression and title.
condition_flag() {
    if [[ -z "$1" ]]; then
        echo "--condition=None"
    else
        echo "--condition=expression=$1,title=$2"
    fi
}

grant() {
    run gcloud projects add-iam-policy-binding "${PROJECT}" \
        --member="$1" --role="$2" "$(condition_flag "$3" "$4")" \
        --format=none
}

# gcloud fails to remove a binding that isn't there, so remove only the ones
# the project's policy has.
revoke() {
    local member="$1" role="$2" expression="$3" title="$4"
    if [[ "${DRY_RUN}" != true ]] && ! jq -e --arg member "${member}" \
        --arg role "${role}" --arg expression "${expression}" '
        any(.bindings[]?; .role == $role and
            (.members | index($member)) != null and
            (.condition.expression // "") == $expression)
    ' <<<"${POLICY}" >/dev/null; then
        echo "No ${role} grant for ${member}"
        return
    fi
    run gcloud projects remove-iam-policy-binding "${PROJECT}" \
        --member="${member}" --role="${role}" \
        "$(condition_flag "${expression}" "${title}")" --format=none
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
    local pool_id="${POOL}"
    [[ "${GKE}" != true ]] || pool_id="${PROJECT}.svc.id.goog"
    local pool_name="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${pool_id}"

    local namespace member role expression title
    if [[ "${REMOVE}" == true ]]; then
        [[ "${DRY_RUN}" == true ]] ||
            POLICY="$(gcloud projects get-iam-policy "${PROJECT}" \
                --format=json)"
        for namespace in "${NAMESPACES[@]}"; do
            while IFS=$'\t' read -r member role expression title; do
                revoke "${member}" "${role}" "${expression}" "${title}"
            done < <(app_bindings "${pool_name}" "${namespace}")
        done
        return
    fi

    if [[ "${GKE}" == true ]]; then
        check_gke_cluster
    else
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
    fi

    # shellcheck disable=SC2086 # APIS is a list of service names.
    run gcloud services enable ${APIS} --project="${PROJECT}"
    if [[ "${GKE}" != true ]]; then
        ensure_pool
        ensure_provider "${issuer}" "${jwks}"
    fi

    for namespace in "${NAMESPACES[@]}"; do
        while IFS=$'\t' read -r member role expression title; do
            grant "${member}" "${role}" "${expression}" "${title}"
        done < <(app_bindings "${pool_name}" "${namespace}")
    done

    if [[ "${GKE}" == true ]]; then
        cat <<EOF

Recipe Pack parameters:
  workloadIdentityProvider=""
  objectStorageBucketNamePrefix=${BUCKET_PREFIX}
EOF
        return
    fi

    local ucp="principal://iam.googleapis.com/${pool_name}/subject/system:serviceaccount:${UCP_NAMESPACE}:${UCP_SERVICE_ACCOUNT}"
    grant "${ucp}" roles/storage.admin "" ""
    grant "${ucp}" roles/pubsub.editor "" ""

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
        --gke) GKE=true; shift ;;
        --cluster) GKE_CLUSTER="$2"; shift 2 ;;
        --location) GKE_LOCATION="$2"; shift 2 ;;
        --pool) POOL="$2"; shift 2 ;;
        --provider) PROVIDER="$2"; shift 2 ;;
        --context) CONTEXT="$2"; shift 2 ;;
        --ucp-namespace) UCP_NAMESPACE="$2"; shift 2 ;;
        --ucp-service-account) UCP_SERVICE_ACCOUNT="$2"; shift 2 ;;
        --remove) REMOVE=true; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; fail "unknown option $1" ;;
    esac
done

main
