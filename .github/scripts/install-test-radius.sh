#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

args=(--set rp.publicEndpointOverride=localhost:8081 --set dashboard.enabled=false)
if [[ "${AZURE_WORKLOAD_IDENTITY_ENABLED:-false}" == true ]]; then
    [[ -n "${AZURE_CLIENT_ID:-}" ]] || {
        echo "Error: AZURE_CLIENT_ID is required for Azure Workload Identity." >&2
        exit 1
    }
    args+=(--set global.azureWorkloadIdentity.enabled=true)
fi
# Contour supplies the Gateway API and the radius/radius-system Gateway.
rad install kubernetes "${args[@]}"

helm repo add dapr https://dapr.github.io/helm-charts --force-update
helm repo update
helm upgrade --install dapr dapr/dapr \
    --namespace dapr-system --create-namespace --wait \
    --set global.ha.enabled=false

kubectl apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: radius-hpa-manager
rules:
- apiGroups: ["autoscaling"]
  resources: ["horizontalpodautoscalers"]
  verbs: ["get", "list", "watch", "create", "update", "patch", "delete"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: radius-hpa-manager
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: radius-hpa-manager
subjects:
- kind: ServiceAccount
  name: dynamic-rp
  namespace: radius-system
EOF
kubectl rollout restart deployment dynamic-rp -n radius-system
kubectl rollout status deployment dynamic-rp -n radius-system --timeout=120s
