#!/bin/bash
set -euo pipefail

namespace="${1:?Kubernetes namespace is required}"
application="${2:?Application name is required}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pod_name="blob-check-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
created=false
cleanup() {
    local status=$?
    trap - EXIT
    if [[ "$created" == true ]]; then
        if ! kubectl delete pod "$pod_name" -n "$namespace" --wait=false --request-timeout=10s; then
            echo "Error: Could not remove Blob consumer verification Pod." >&2
            status=1
        fi
    fi
    exit "$status"
}
trap cleanup EXIT

# Copy the consumer's Secret references, not credentials read by the test runner.
deployment="$(kubectl get deployments -n "$namespace" \
    -l "radapp.io/application=$application,radapp.io/resource=democtr" \
    --request-timeout=30s -o json)"
printf '%s' "$deployment" | python3 -c '
import json, sys
namespace, name, script_path = sys.argv[1:]
items = json.load(sys.stdin)["items"]
if len(items) != 1:
    raise SystemExit("Expected exactly one Blob consumer Deployment")
containers = items[0]["spec"]["template"]["spec"]["containers"]
consumers = [c for c in containers if c["name"] == "demo"]
if len(consumers) != 1:
    raise SystemExit("Expected exactly one demo consumer")
env = []
for key in ["STORAGE_CONNECTIONSTRING", "STORAGE_ACCOUNTKEY"]:
    entries = [e for e in consumers[0].get("env", []) if e["name"] == key]
    if len(entries) != 1 or "value" in entries[0]:
        raise SystemExit("Missing consumer Secret reference")
    ref = entries[0].get("valueFrom", {}).get("secretKeyRef", {})
    if not ref.get("name") or not ref.get("key") or ref.get("optional", False):
        raise SystemExit("Invalid consumer Secret reference")
    env.append({"name": key, "valueFrom": {"secretKeyRef": ref}})
with open(script_path, encoding="utf-8") as source:
    script = source.read()
print(json.dumps({
    "apiVersion": "v1", "kind": "Pod",
    "metadata": {"name": name, "namespace": namespace},
    "spec": {"restartPolicy": "Never", "activeDeadlineSeconds": 60,
             "automountServiceAccountToken": False,
             "containers": [{"name": "verify", "image": "node:22.14.0-alpine",
                             "command": ["node", "-e", script], "env": env}]}
}))
' "$namespace" "$pod_name" "$script_dir/verify-blob.js" |
    kubectl create -n "$namespace" --request-timeout=30s -f -
created=true
if ! kubectl wait "pod/$pod_name" -n "$namespace" \
    --for=jsonpath='{.status.phase}'=Succeeded --timeout=90s --request-timeout=100s; then
    echo "Error: Blob consumer credentials did not pass authenticated write/read/delete." >&2
    exit 1
fi
