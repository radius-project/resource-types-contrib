#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

action="${1:-}"
provider="${2:-}"
[[ "$action" == create || "$action" == delete ]] &&
    [[ "$provider" == aks || "$provider" == eks ]] || {
    echo "Usage: $0 <create|delete> <aks|eks>" >&2
    exit 1
}
[[ "${GITHUB_RUN_ID:-}" =~ ^[0-9]+$ && "${GITHUB_RUN_ATTEMPT:-}" =~ ^[0-9]+$ &&
    "${GITHUB_REPOSITORY:-}" == radius-project/resource-types-contrib ]] || {
    echo "Error: managed cluster actions require this repository's GitHub run identity." >&2
    exit 1
}
[[ "${RTC_CLOUD_TESTS_APPROVED:-}" == true && -n "${RTC_CLOUD_REGION:-}" ]] || {
    echo "Error: cloud tests require explicit environment approval and a region." >&2
    exit 1
}
name="rtc-$provider-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
owner="$GITHUB_REPOSITORY/$GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT"
export KUBECONFIG="${RUNNER_TEMP:?}/$name.kubeconfig"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "$provider" == aks ]]; then
    [[ -n "${AZURE_SUBSCRIPTION_ID:-}" ]] || { echo "Error: Azure subscription is required." >&2; exit 1; }
    subscription="$(az account show --query id -o tsv)"
    [[ "$subscription" == "$AZURE_SUBSCRIPTION_ID" ]] || {
        echo "Error: Azure login selected the wrong subscription." >&2; exit 1;
    }
    if [[ "$action" == create ]]; then
        exists="$(az group exists --name "$name")"
        [[ "$exists" == false ]] || { echo "Error: refusing to reuse resource group $name." >&2; exit 1; }
        # Record eligibility before create so a partial create still reaches cleanup.
        echo "cleanup=true" >>"${GITHUB_OUTPUT:?}"
        az group create --name "$name" --location "$RTC_CLOUD_REGION" --tags "rtc-owner=$owner" --output none
        az aks create --resource-group "$name" --name "$name" --location "$RTC_CLOUD_REGION" \
            --node-count 2 --node-vm-size Standard_D4s_v5 --enable-managed-identity \
            --generate-ssh-keys --tags "rtc-owner=$owner" --output none
        az aks get-credentials --resource-group "$name" --name "$name" --admin --file "$KUBECONFIG"
    else
        exists="$(az group exists --name "$name")"
        [[ "$exists" != false ]] || exit 0
        actual="$(az group show --name "$name" --query 'tags."rtc-owner"' -o tsv)"
        [[ "$actual" == "$owner" ]] || { echo "Error: refusing to delete unowned group $name." >&2; exit 1; }
        # Includes the AKS-managed node group, disks, and load balancers.
        az group delete --name "$name" --yes
    fi
else
    [[ "${AWS_ACCOUNT_ID:-}" =~ ^[0-9]{12}$ ]] || { echo "Error: AWS_ACCOUNT_ID is required." >&2; exit 1; }
    account="$(aws sts get-caller-identity --query Account --output text)"
    [[ "$account" == "$AWS_ACCOUNT_ID" ]] || { echo "Error: AWS login selected the wrong account." >&2; exit 1; }
    stack="eksctl-$name-cluster"
    error_file="$(mktemp)"
    trap 'rm -f -- "$error_file"' EXIT
    if stack_json="$(aws cloudformation describe-stacks --stack-name "$stack" \
        --region "$RTC_CLOUD_REGION" --output json 2>"$error_file")"; then
        exists=true
    elif grep -Fq "Stack with id $stack does not exist" "$error_file"; then
        exists=false
    else
        cat "$error_file" >&2
        exit 1
    fi
    if [[ "$action" == create ]]; then
        [[ "$exists" == false ]] || { echo "Error: refusing to reuse stack $stack." >&2; exit 1; }
        echo "cleanup=true" >>"${GITHUB_OUTPUT:?}"
        config="${RUNNER_TEMP}/$name.eksctl.json"
        jq -n --arg name "$name" --arg region "$RTC_CLOUD_REGION" --arg owner "$owner" '{
            apiVersion:"eksctl.io/v1alpha5",kind:"ClusterConfig",
            metadata:{name:$name,region:$region,tags:{"rtc-owner":$owner}},
            iam:{withOIDC:true},
            managedNodeGroups:[{name:"recipes",instanceType:"m5.xlarge",desiredCapacity:2,
                minSize:2,maxSize:2,volumeSize:80}],
            addons:[{name:"aws-ebs-csi-driver",
                attachPolicyARNs:["arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"]}]
        }' >"$config"
        eksctl create cluster --config-file "$config" --kubeconfig "$KUBECONFIG"
    else
        [[ "$exists" == true ]] || exit 0
        actual="$(jq -r '.Stacks[0].Tags // [] |
            map(select(.Key == "rtc-owner") | .Value) |
            if length == 1 then .[0] else "" end' <<<"$stack_json")"
        [[ "$actual" == "$owner" ]] || { echo "Error: refusing to delete unowned stack $stack." >&2; exit 1; }
        # A failed create may have a stack without an EKS control plane.
        if cluster_json="$(aws eks describe-cluster --name "$name" --region "$RTC_CLOUD_REGION" \
            --output json 2>"$error_file")"; then
            cluster_owner="$(jq -r '.cluster.tags["rtc-owner"] // ""' <<<"$cluster_json")"
            [[ "$cluster_owner" == "$owner" ]] || {
                echo "Error: refusing Kubernetes cleanup on an unowned EKS cluster." >&2; exit 1;
            }
            if [[ "$(jq -r '.cluster.status' <<<"$cluster_json")" == ACTIVE ]]; then
                aws eks update-kubeconfig --name "$name" --region "$RTC_CLOUD_REGION" --kubeconfig "$KUBECONFIG"
                # Delete cloud-backed Kubernetes resources while their controllers still run.
                volumes="$(kubectl get persistentvolumes -o json)"
                services="$(kubectl get services --all-namespaces -o json)"
                while IFS=$'\t' read -r namespace service; do
                    [[ -n "$namespace" ]] || continue
                    kubectl delete service "$service" -n "$namespace" --timeout=300s
                done < <(jq -r '.items[] | select(.spec.type == "LoadBalancer") |
                    [.metadata.namespace,.metadata.name] | @tsv' <<<"$services")
                # Radius and Dapr can allocate disks too. Keep kube-system (CSI)
                # running until all disks belonging to this installation are gone.
                namespaces='["radius-recipe-validation","radius-system","dapr-system","radius-test-tf-module-server","radius-recipe-registry"]'
                kubectl delete namespace radius-recipe-validation radius-system dapr-system \
                    radius-test-tf-module-server radius-recipe-registry --ignore-not-found --timeout=600s
                while IFS= read -r volume; do
                    [[ -n "$volume" ]] || continue
                    kubectl wait --for=delete "persistentvolume/$volume" --timeout=300s
                done < <(jq -r --argjson namespaces "$namespaces" '.items[] |
                    select(.spec.claimRef.namespace as $ns | $namespaces | index($ns)) |
                    .metadata.name' <<<"$volumes")
            fi
        elif ! grep -Fq ResourceNotFoundException "$error_file"; then
            cat "$error_file" >&2
            exit 1
        fi
        eksctl delete cluster --name "$name" --region "$RTC_CLOUD_REGION" --wait
    fi
fi

if [[ "$action" == create ]]; then
    echo "KUBECONFIG=$KUBECONFIG" >>"${GITHUB_ENV:?}"
    # Verify a real managed node pool, not a local context with cloud credentials.
    nodes="$(kubectl get nodes -o json)"
    jq -e --arg prefix "$([[ "$provider" == aks ]] && echo azure:// || echo aws://)" '
        (.items | length) >= 2 and all(.items[];
            (.spec.providerID | startswith($prefix)) and
            any(.status.conditions[]; .type == "Ready" and .status == "True"))
    ' <<<"$nodes" >/dev/null || {
        echo "Error: expected at least two Ready nodes from the selected managed provider." >&2
        exit 1
    }
    if [[ "$provider" == eks ]]; then
        # EKS does not guarantee a default StorageClass. Every recipe can use this
        # CSI-backed default, including StatefulSets that do not expose a class.
        classes="$(kubectl get storageclasses -o json)"
        while IFS= read -r class; do
            [[ -n "$class" ]] || continue
            kubectl annotate storageclass "$class" storageclass.kubernetes.io/is-default-class-
        done < <(jq -r '.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true") |
            .metadata.name' <<<"$classes")
        kubectl apply -f - <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: rtc-gp3
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: ebs.csi.aws.com
parameters:
  type: gp3
  encrypted: "true"
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
EOF
        kubectl rollout status deployment/ebs-csi-controller -n kube-system --timeout=300s
    fi
    classes="$(kubectl get storageclasses -o json)"
    jq -e '[.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"] == "true")] |
        length == 1 and all(.[]; .reclaimPolicy == "Delete")' <<<"$classes" >/dev/null || {
        echo "Error: expected exactly one default StorageClass with Delete reclaim policy." >&2
        exit 1
    }
    kubectl create configmap rtc-managed-cluster-owner --namespace kube-system --from-literal="owner=$owner"
    AZURE_WORKLOAD_IDENTITY_ENABLED=false bash "$script_dir/install-test-radius.sh"
    bash "$script_dir/verify-ucp-readiness.sh"
    bash "$script_dir/create-workspace.sh"
fi
