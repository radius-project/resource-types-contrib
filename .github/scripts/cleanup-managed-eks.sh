#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

phase="${1:-}"
name="rtc-eks-${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}"
owner="${GITHUB_REPOSITORY:?}/$GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT"
[[ "$phase" == kubernetes || "$phase" == cloud ]] &&
    [[ "$GITHUB_REPOSITORY" == radius-project/resource-types-contrib &&
       "$GITHUB_RUN_ID" =~ ^[0-9]+$ && "$GITHUB_RUN_ATTEMPT" =~ ^[0-9]+$ &&
       "${RTC_CLOUD_TESTS_APPROVED:-}" == true && "${AWS_ACCOUNT_ID:-}" =~ ^[0-9]{12}$ ]] || {
    echo "Error: EKS recovery requires an approved repository run and a cleanup phase." >&2
    exit 1
}
export AWS_DEFAULT_REGION="${RTC_CLOUD_REGION:?}"
export KUBECONFIG="${RUNNER_TEMP:?}/$name.kubeconfig"

retry() {
    local attempt
    for attempt in 1 2 3; do
        if timeout --kill-after=5s 180s "$@"; then return 0; fi
        echo "Warning: EKS cleanup attempt $attempt/3 failed: $*" >&2
        if [[ "$attempt" != 3 ]]; then sleep 5; fi
    done
    return 1
}

# Verify again inside each bounded phase; an earlier check is not permission
# to delete resources whose ownership cannot be read now.
account="$(retry aws sts get-caller-identity --query Account --output text)"
[[ "$account" == "$AWS_ACCOUNT_ID" ]] || {
    echo "Error: EKS recovery selected the wrong AWS account." >&2; exit 1;
}
stack="$(retry aws cloudformation describe-stacks --stack-name "eksctl-$name-cluster" --output json)"
jq -e --arg owner "$owner" '[.Stacks[0].Tags[]? | select(.Key == "rtc-owner") | .Value] == [$owner]' \
    <<<"$stack" >/dev/null || { echo "Error: EKS recovery cannot prove stack ownership." >&2; exit 1; }
cluster="$(retry aws eks describe-cluster --name "$name" --output json)"
jq -e --arg owner "$owner" '.cluster.tags["rtc-owner"] == $owner' <<<"$cluster" >/dev/null || {
    echo "Error: EKS recovery cannot prove cluster ownership." >&2; exit 1;
}

if [[ "$phase" == kubernetes ]]; then
    retry aws eks update-kubeconfig --name "$name" --kubeconfig "$KUBECONFIG"
    status=0
    volumes='{"items":[]}'
    services='{"items":[]}'
    if listed_volumes="$(retry kubectl get persistentvolumes --request-timeout=30s -o json)"; then
        volumes="$listed_volumes"
    else
        status=1
    fi
    if services="$(retry kubectl get services --all-namespaces --request-timeout=30s -o json)"; then
        service_list="$(jq -er '[.items[] | select(.spec.type == "LoadBalancer") |
            [.metadata.namespace,.metadata.name] | @tsv] | join("\n")' <<<"$services")" || exit 1
        while IFS=$'\t' read -r namespace service; do
            [[ -n "$namespace" ]] || continue
            retry kubectl delete service "$service" -n "$namespace" --ignore-not-found --timeout=90s || status=1
        done <<<"$service_list"
    else
        status=1
    fi
    namespaces='["radius-recipe-validation","radius-system","dapr-system","radius-test-tf-module-server","radius-recipe-registry"]'
    retry kubectl delete namespace radius-recipe-validation radius-system dapr-system \
        radius-test-tf-module-server radius-recipe-registry --ignore-not-found --timeout=150s || status=1
    # Include disks allocated during namespace deletion, not just the first list.
    if remaining="$(retry kubectl get persistentvolumes --request-timeout=30s -o json)"; then
        volume_list="$(jq -enr --argjson before "$volumes" --argjson after "$remaining" --argjson namespaces "$namespaces" '
            [$before.items[], $after.items[] |
                select(.spec.claimRef.namespace as $ns | $namespaces | index($ns)) |
                .metadata.name] | unique | join("\n")')" || exit 1
        while IFS= read -r volume; do
            [[ -n "$volume" ]] || continue
            retry kubectl wait --for=delete "persistentvolume/$volume" --timeout=90s || status=1
        done <<<"$volume_list"
    else
        status=1
    fi
    exit "$status"
fi

vpc="$(jq -er '.cluster.resourcesVpcConfig.vpcId | select(test("^vpc-[a-f0-9]+$"))' <<<"$cluster")"

# This run creates its own VPC. Refuse teardown if any load balancer in it
# lacks the exact cluster ownership tag. Never infer ownership from a name.
for api in elb elbv2; do
    inventory="$(retry aws "$api" describe-load-balancers --output json)"
    if [[ "$api" == elb ]]; then
        balancers="$(jq -er --arg vpc "$vpc" '[.LoadBalancerDescriptions[] | select(.VPCId == $vpc) |
            .LoadBalancerName] | join("\n")' <<<"$inventory")"
        selector=--load-balancer-names
        delete_selector=--load-balancer-name
    else
        balancers="$(jq -er --arg vpc "$vpc" '[.LoadBalancers[] | select(.VpcId == $vpc) |
            .LoadBalancerArn] | join("\n")' <<<"$inventory")"
        selector=--resource-arns
        delete_selector=--load-balancer-arn
    fi
    while IFS= read -r balancer; do
        [[ -n "$balancer" ]] || continue
        tags="$(retry aws "$api" describe-tags "$selector" "$balancer" --output json)"
        jq -e --arg key "kubernetes.io/cluster/$name" '
            [.TagDescriptions[0].Tags[]? | select(.Key == $key) | .Value] == ["owned"]
        ' <<<"$tags" >/dev/null || {
            echo "Error: refusing EKS teardown: unowned load balancer $balancer in $vpc." >&2
            exit 1
        }
        retry aws "$api" delete-load-balancer "$delete_selector" "$balancer"
    done <<<"$balancers"
done
for ((attempt=1; attempt<=20; attempt++)); do
    classic="$(retry aws elb describe-load-balancers --output json)"
    modern="$(retry aws elbv2 describe-load-balancers --output json)"
    if jq -en --arg vpc "$vpc" --argjson classic "$classic" --argjson modern "$modern" '
        all($classic.LoadBalancerDescriptions[]; .VPCId != $vpc) and
        all($modern.LoadBalancers[]; .VpcId != $vpc)' >/dev/null; then break; fi
    [[ "$attempt" != 20 ]] || { echo "Error: load balancers remain in $vpc; preserving EKS controllers." >&2; exit 1; }
    sleep 10
done

groups="$(retry aws ec2 describe-security-groups --filters \
    "Name=vpc-id,Values=$vpc" --output json)"
orphan_groups="$(jq -er --arg vpc "$vpc" --arg key "kubernetes.io/cluster/$name" '
    [.SecurityGroups[] | select(.VpcId == $vpc) |
        select(.GroupName | test("^k8s-elb-[^-]{1,32}$")) |
        select(any(.Tags[]?; .Key == $key))] |
    if all(.[]; [.Tags[]? | select(.Key == $key) | .Value] == ["owned"])
    then . else error("unowned ELB security group") end
' <<<"$groups")"
orphan_ids="$(jq -r '.[].GroupId' <<<"$orphan_groups")"
stack_id="$(jq -er '.Stacks[0].StackId' <<<"$stack")"
# Revoke only references to orphan ELB groups, never other ingress permissions.
# Cluster or verified root-stack ownership is required for every target group.
references="$(jq -ec --argjson orphans "$orphan_groups" --arg vpc "$vpc" \
    --arg key "kubernetes.io/cluster/$name" --arg owner "$owner" --arg stack "$stack_id" '
    [.SecurityGroups[] as $group | $group.IpPermissions[]? as $permission |
        [$permission.UserIdGroupPairs[]? |
            select(.GroupId as $id | any($orphans[]; .GroupId == $id)) |
            {GroupId}] as $pairs | select($pairs | length > 0) |
        if $group.VpcId == $vpc and (
            ([$group.Tags[]? | select(.Key == $key) | .Value] == ["owned"]) or
            ([$group.Tags[]? | select(.Key == "rtc-owner") | .Value] == [$owner]) or
            ([$group.Tags[]? | select(.Key == "aws:cloudformation:stack-id") | .Value] == [$stack]))
        then {group: $group.GroupId, permission: (
            $permission | {IpProtocol, FromPort, ToPort} |
            with_entries(select(.value != null)) | .UserIdGroupPairs = $pairs)}
        else error("unowned security group references an orphan ELB group") end]
' <<<"$groups")"
cleanup_security_group() {
    local action="$1" deadline remaining delay errors status
    shift
    deadline=$(( $(date +%s) + 300 ))
    errors="$(mktemp)"
    while remaining=$(( deadline - $(date +%s) )); (( remaining > 0 )); do
        if timeout --kill-after=5s "${remaining}s" aws ec2 "$action" "$@" \
            2>"$errors"; then
            rm -f -- "$errors"
            return 0
        else
            status=$?
        fi
        cat "$errors" >&2
        if grep -Fq '(InvalidGroup.NotFound)' "$errors" ||
            { [[ "$action" == revoke-security-group-ingress ]] &&
                grep -Fq '(InvalidPermission.NotFound)' "$errors"; }; then
            rm -f -- "$errors"
            return 0
        fi
        if [[ "$action" != delete-security-group ]] ||
            ! grep -Fq '(DependencyViolation)' "$errors"; then
            rm -f -- "$errors"
            return "$status"
        fi
        remaining=$(( deadline - $(date +%s) ))
        (( remaining > 0 )) || break
        delay=10
        (( remaining >= delay )) || delay="$remaining"
        sleep "$delay"
    done
    rm -f -- "$errors"
    echo "Error: $action exceeded its five-minute cleanup limit." >&2
    return 1
}

while IFS= read -r reference; do
    [[ -n "$reference" ]] || continue
    target="$(jq -r '.group' <<<"$reference")"
    permission="$(jq -c '[.permission]' <<<"$reference")"
    cleanup_security_group revoke-security-group-ingress --group-id "$target" \
        --ip-permissions "$permission"
done < <(jq -c '.[]' <<<"$references")
while IFS= read -r group; do
    [[ -n "$group" ]] || continue
    cleanup_security_group delete-security-group --group-id "$group"
done <<<"$orphan_ids"
remaining_groups="$(retry aws ec2 describe-security-groups --filters \
    "Name=vpc-id,Values=$vpc" --output json)"
jq -e --argjson orphans "$orphan_groups" '
    all(.SecurityGroups[]; .GroupId as $id |
        all($orphans[]; .GroupId != $id))
' <<<"$remaining_groups" >/dev/null || {
    echo "Error: orphan ELB security groups remain; refusing EKS teardown." >&2
    exit 1
}

list_disks() {
    retry aws ec2 describe-volumes --filters \
        "Name=tag:rtc-cluster,Values=$name" \
        "Name=tag:rtc-test-volume,Values=true" --output json
}
disks="$(list_disks)"
jq -e --arg owner "$owner" 'all(.Volumes[];
    [.Tags[]? | select(.Key == "rtc-owner") | .Value] == [$owner])' <<<"$disks" >/dev/null || {
    echo "Error: refusing EKS teardown: test disk ownership does not match this run." >&2; exit 1;
}
if jq -e 'any(.Volumes[]; .State == "in-use")' <<<"$disks" >/dev/null; then
    # Only the owned worker group can be removed to release attached test disks.
    # Do not force-detach disks or delete kube-system before normal CSI cleanup.
    group="$(retry aws eks describe-nodegroup --cluster-name "$name" --nodegroup-name recipes --output json)"
    jq -e --arg name "$name" --arg owner "$owner" '
        .nodegroup.clusterName == $name and .nodegroup.nodegroupName == "recipes" and
        .nodegroup.tags["rtc-owner"] == $owner' <<<"$group" >/dev/null || {
        echo "Error: refusing to release disks from an unowned EKS worker group." >&2; exit 1;
    }
    # Use the AWS API: an eksctl drain would need the failed Kubernetes API.
    # eksctl removes the remaining nodegroup stack during root teardown.
    retry aws eks delete-nodegroup --cluster-name "$name" --nodegroup-name recipes
    timeout --kill-after=15s 660s aws eks wait nodegroup-deleted \
        --cluster-name "$name" --nodegroup-name recipes
fi
disk_ids="$(jq -r '.Volumes[].VolumeId' <<<"$disks")"
while IFS= read -r disk; do
    [[ -n "$disk" ]] || continue
    retry aws ec2 wait volume-available --volume-ids "$disk"
    # Refresh the tags after releasing attachments and before each deletion.
    current="$(retry aws ec2 describe-volumes --volume-ids "$disk" --output json)"
    jq -e --arg owner "$owner" --arg name "$name" '
        .Volumes | length == 1 and all(.[];
            .State == "available" and
            ([.Tags[]? | select(.Key == "rtc-owner") | .Value] == [$owner]) and
            ([.Tags[]? | select(.Key == "rtc-cluster") | .Value] == [$name]) and
            ([.Tags[]? | select(.Key == "rtc-test-volume") | .Value] == ["true"]))
    ' <<<"$current" >/dev/null || {
        echo "Error: refusing to delete disk $disk: it is attached or its ownership changed." >&2; exit 1;
    }
    retry aws ec2 delete-volume --volume-id "$disk"
    retry aws ec2 wait volume-deleted --volume-ids "$disk"
done <<<"$disk_ids"
disks="$(list_disks)"
jq -e '.Volumes | length == 0' <<<"$disks" >/dev/null || {
    echo "Error: test disks remain after recovery; refusing EKS teardown." >&2; exit 1;
}
