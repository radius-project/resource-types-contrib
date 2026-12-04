#!/bin/bash
set -euo pipefail

# This test creates/deletes applications and groups, never an Environment or namespace.
[[ "${OBJECT_STORAGE_RUSTFS_DEDICATED_TEST:-}" == 1 ]] || {
  echo 'Set OBJECT_STORAGE_RUSTFS_DEDICATED_TEST=1 only for a dedicated RustFS test Environment' >&2
  exit 1
}
RECIPE_PATH="${1:?recipe path required}"
KIND="${2:?recipe kind required}"
ENVIRONMENT="${3:?environment ID required}"
WORKSPACE="${4:?workspace required}"
NAMESPACE="${5:?existing namespace required}"
[[ "$RECIPE_PATH" == */kubernetes-rustfs/* && ( "$KIND" == bicep || "$KIND" == terraform ) ]] || exit 1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOKEN="s3-$(openssl rand -hex 6)"
SOURCE_SECRET=store-s3-credentials
SOURCE_OWNED=false
GROUPS_CREATED=()
SERVICES=()
MANAGED_SECRETS=()
PODS=()

cleanup() {
  local status=$? failed=0 group service pod owner leftovers
  trap - EXIT
  for pod in "${PODS[@]}"; do
    kubectl delete pod "$pod" -n "$NAMESPACE" --ignore-not-found --wait=true >/dev/null || failed=1
  done
  for group in "${GROUPS_CREATED[@]}"; do
    rad app delete "$TOKEN" --group "$group" --workspace "$WORKSPACE" --yes >/dev/null || failed=1
    rad group delete "$group" --workspace "$WORKSPACE" --yes >/dev/null || failed=1
  done
  for service in "${SERVICES[@]}"; do
    leftovers=$(kubectl get secret,pvc,deployment,service "$service" -n "$NAMESPACE" --ignore-not-found -o name) || {
      failed=1
      continue
    }
    if [[ -n "$leftovers" ]]; then
      echo "Owned RustFS resources remain after deletion: $service" >&2
      failed=1
    fi
  done
  if [[ "$SOURCE_OWNED" == true ]]; then
    owner=$(kubectl get secret "$SOURCE_SECRET" -n "$NAMESPACE" -o 'jsonpath={.metadata.labels.rtc-test-owner}') || failed=1
    if [[ "$owner" == "$TOKEN" ]]; then
      # Its continued presence proves Radius did not delete the external source.
      kubectl delete secret "$SOURCE_SECRET" -n "$NAMESPACE" >/dev/null || failed=1
    else
      echo 'Source Secret missing or ownership changed; refusing deletion' >&2
      failed=1
    fi
  fi
  (( failed == 0 )) || status=1
  exit "$status"
}
trap cleanup EXIT

kubectl get namespace "$NAMESPACE" >/dev/null
if [[ "$KIND" == bicep ]]; then
  # create, not apply: never overwrite an operator's existing Secret.
  node - "$SOURCE_SECRET" "$NAMESPACE" "$TOKEN" <<'JS' | kubectl create -f - >/dev/null
const crypto = require('node:crypto');
const [name, namespace, owner] = process.argv.slice(2);
const key = bytes => Buffer.from(crypto.randomBytes(bytes).toString('hex')).toString('base64');
console.log(JSON.stringify({apiVersion: 'v1', kind: 'Secret',
  metadata: {name, namespace, labels: {'rtc-test-owner': owner}},
  data: {accessKeyId: key(12), secretAccessKey: key(24)}}));
JS
  SOURCE_OWNED=true
fi

deploy() {
  rad deploy "$HERE/../app.bicep" --workspace "$WORKSPACE" --group "$1" \
    --application "$TOKEN" --environment "$ENVIRONMENT" \
    --parameters "environment=$ENVIRONMENT" --parameters "applicationName=$TOKEN" \
    --parameters "consumerName=$1-client" \
    --parameters objectStorageProtocol=s3 >/dev/null
}
service_for_group() {
  local result
  result=$(rad resource show Radius.Storage/objectStorage store --group "$1" --workspace "$WORKSPACE" -o json)
  jq -e '.properties.protocol == "s3" and .properties.forcePathStyle == true and
    .properties.region == "us-east-1" and .properties.accountName == null and
    .properties.secrets.connectionString == null and .properties.secrets.accountKey == null' <<< "$result" >/dev/null
  jq -er '.properties.endpoint | capture("^http://(?<name>[a-z0-9-]+)\\.[a-z0-9-]+\\.svc\\.cluster\\.local:9000$").name' <<< "$result"
}
verify() {
  local service="$1" phase="$2" managed="$3" pod
  pod="$TOKEN-$2-$(openssl rand -hex 3)"
  PODS+=("$pod")
  jq -n --arg name "$pod" --arg ns "$NAMESPACE" --arg service "$service" --arg phase "$phase" --arg managed "$managed" \
    --rawfile script "$HERE/verify-s3.sh" '{
      apiVersion: "v1", kind: "Pod", metadata: {name: $name, namespace: $ns},
      spec: {restartPolicy: "Never", automountServiceAccountToken: false, containers: [{
        name: "verify", image: "rustfs/rustfs:1.0.0@sha256:8cc9801755448b71a786705ce76692c77e14936cccd87cf2fc31842e58f4d1ff",
        command: ["sh", "-c", ($script | gsub("\\$"; "$$"))],
        env: [
          {name: "RUSTFS_ACCESS_KEY", valueFrom: {secretKeyRef: {name: $service, key: "accessKeyId"}}},
          {name: "RUSTFS_SECRET_KEY", valueFrom: {secretKeyRef: {name: $managed, key: "secretAccessKey"}}},
          {name: "STORAGE_ENDPOINT", value: ("http://" + $service + "." + $ns + ".svc.cluster.local:9000")},
          {name: "VERIFY_PHASE", value: $phase}
        ]
      }]}
    }' | kubectl create -f - >/dev/null
  for ((i=0; i<90; i++)); do
    state=$(kubectl get pod "$pod" -n "$NAMESPACE" -o 'jsonpath={.status.phase}')
    case "$state" in
      Succeeded) kubectl logs "$pod" -n "$NAMESPACE"; return 0 ;;
      Failed) kubectl logs "$pod" -n "$NAMESPACE" >&2; return 1 ;;
    esac
    sleep 2
  done
  echo 'S3 verifier Pod timed out' >&2
  return 1
}

for index in 1 2; do
  group="$TOKEN-$index"
  rad group create "$group" --workspace "$WORKSPACE" >/dev/null
  GROUPS_CREATED+=("$group")
  deploy "$group"
  service=$(service_for_group "$group")
  SERVICES+=("$service")
  managed=$(rad resource show Radius.Storage/objectStorage store --group "$group" --workspace "$WORKSPACE" -o json |
    jq -er '.properties.secrets.name')
  MANAGED_SECRETS+=("$managed")
  kubectl rollout status "deployment/$service" -n "$NAMESPACE" --timeout=300s
  kubectl wait deployment -n "$NAMESPACE" -l "radapp.io/resource=$group-client" --for=condition=Available --timeout=180s
  kubectl get deployment -n "$NAMESPACE" -l "radapp.io/resource=$group-client" -o json |
    jq -e --arg managed "$managed" '[.items[].spec.template.spec.containers[].env[] |
      select(.name == "STORAGE_SECRETACCESSKEY" and .valueFrom.secretKeyRef.name == $managed and
      .valueFrom.secretKeyRef.key == "secretAccessKey")] | length == 1' >/dev/null
done
[[ "${SERVICES[0]}" != "${SERVICES[1]}" ]] || { echo 'Same-name resources collided' >&2; exit 1; }
for index in 0 1; do
  service="${SERVICES[$index]}"
  kubectl get secret,pvc,deployment,service "$service" -n "$NAMESPACE" >/dev/null
  verify "$service" create "${MANAGED_SECRETS[$index]}"
done
for index in 0 1; do
  service="${SERVICES[$index]}"
  before=$(kubectl get secret "$service" -n "$NAMESPACE" -o json | jq -cS .data | openssl dgst -sha256)
  deploy "${GROUPS_CREATED[$index]}"
  after=$(kubectl get secret "$service" -n "$NAMESPACE" -o json | jq -cS .data | openssl dgst -sha256)
  [[ "$before" == "$after" ]] || { echo 'Credentials changed on redeploy' >&2; exit 1; }
  verify "$service" redeploy "${MANAGED_SECRETS[$index]}"
  kubectl rollout restart "deployment/$service" -n "$NAMESPACE" >/dev/null
  kubectl rollout status "deployment/$service" -n "$NAMESPACE" --timeout=300s
  verify "$service" cleanup "${MANAGED_SECRETS[$index]}"
done
echo 'RustFS redeployment, persistence and same-name isolation checks passed'
