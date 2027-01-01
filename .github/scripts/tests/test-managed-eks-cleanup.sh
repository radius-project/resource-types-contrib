#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin"
export PATH="$tmp/bin:$PATH" CALL_LOG="$tmp/calls" MOCK_STATE="$tmp/state"
export RUNNER_TEMP="$tmp" GITHUB_REPOSITORY=radius-project/resource-types-contrib
export GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=2 RTC_CLOUD_TESTS_APPROVED=true
export RTC_CLOUD_REGION=test-region AWS_ACCOUNT_ID=123456789012
name=rtc-eks-123-2
export EXPECTED_OWNER="$GITHUB_REPOSITORY/123/2"
export MOCK_CASE=success

fail() { echo "FAIL: $*" >&2; exit 1; }
reset_case() {
    : >"$CALL_LOG"
    mkdir -p "$MOCK_STATE"
    echo 0 >"$MOCK_STATE/clock"
    echo 0 >"$MOCK_STATE/sg-attempts"
    rm -f -- "$MOCK_STATE/lb-deleted" "$MOCK_STATE/disk-deleted" "$MOCK_STATE/nodes-deleted" \
        "$MOCK_STATE/kube-failed" "$MOCK_STATE/pv-listed" "$MOCK_STATE/cluster-deleted" \
        "$MOCK_STATE/sg-deleted" "$MOCK_STATE/ingress-revoked"
}
cat >"$tmp/bin/sleep" <<'EOF'
#!/bin/bash
echo "$(( $(cat "$MOCK_STATE/clock") + $1 ))" >"$MOCK_STATE/clock"
exit 0
EOF
cat >"$tmp/bin/date" <<'EOF'
#!/bin/bash
[[ "$*" == +%s ]] || exit 99
cat "$MOCK_STATE/clock"
EOF
cat >"$tmp/bin/timeout" <<'EOF'
#!/bin/bash
if [[ "$MOCK_CASE" == kube-timeout && "$*" == *"600s bash "*kubernetes ]]; then exit 124; fi
exec /usr/bin/timeout "$@"
EOF
cat >"$tmp/bin/kubectl" <<'EOF'
#!/bin/bash
echo "kubectl $*" >>"$CALL_LOG"
if [[ "$MOCK_CASE" == api-down ]]; then exit 1; fi
case "$1 $2" in
    'get services')
        echo '{"items":[{"metadata":{"namespace":"radius-system","name":"envoy"},"spec":{"type":"LoadBalancer"}}]}'
        ;;
    'get persistentvolumes')
        if [[ -f "$MOCK_STATE/pv-listed" ]]; then
            echo '{"items":[{"metadata":{"name":"late-disk"},"spec":{"claimRef":{"namespace":"radius-recipe-validation"}}}]}'
        else
            touch "$MOCK_STATE/pv-listed"
            echo '{"items":[]}'
        fi
        ;;
    'delete service')
        if [[ "$MOCK_CASE" == service-stuck ]]; then exit 1; fi
        if [[ "$MOCK_CASE" == transient && ! -f "$MOCK_STATE/kube-failed" ]]; then
            touch "$MOCK_STATE/kube-failed"
            exit 1
        fi
        ;;
    'delete namespace') [[ "$MOCK_CASE" != namespace-stuck ]] || exit 1 ;;
    'wait --for=delete') [[ "$MOCK_CASE" != pv-stuck ]] || exit 1 ;;
esac
exit 0
EOF
cat >"$tmp/bin/aws" <<'EOF'
#!/bin/bash
echo "aws $*" >>"$CALL_LOG"
owner="$EXPECTED_OWNER"
[[ "$MOCK_CASE" != foreign-stack ]] || owner=foreign
case "$1 $2" in
    'sts get-caller-identity') echo 123456789012 ;;
    'cloudformation describe-stacks')
        jq -n --arg owner "$owner" '{Stacks:[{StackId:"owned-root-stack",Tags:[{Key:"rtc-owner",Value:$owner}]}]}' ;;
    'eks describe-cluster')
        jq -n --arg owner "$EXPECTED_OWNER" '{cluster:{status:"ACTIVE",tags:{"rtc-owner":$owner},
            resourcesVpcConfig:{vpcId:"vpc-abc123"}}}' ;;
    'eks update-kubeconfig') [[ "$MOCK_CASE" != kubeconfig-failed ]] || exit 1 ;;
    'elb describe-load-balancers')
        if [[ "$MOCK_CASE" == classic || "$MOCK_CASE" == api-down ]] &&
            [[ ! -f "$MOCK_STATE/lb-deleted" ]]; then
            echo '{"LoadBalancerDescriptions":[{"LoadBalancerName":"owned-classic","VPCId":"vpc-abc123"}]}'
        else
            echo '{"LoadBalancerDescriptions":[]}'
        fi ;;
    'elbv2 describe-load-balancers')
        if [[ "$MOCK_CASE" == lb-inventory-denied ]]; then echo AccessDenied >&2; exit 1; fi
        if [[ "$MOCK_CASE" != classic && ! -f "$MOCK_STATE/lb-deleted" ]]; then
            echo '{"LoadBalancers":[{"LoadBalancerArn":"arn:aws:elasticloadbalancing:test:123456789012:loadbalancer/net/test/id","VpcId":"vpc-abc123"},{"LoadBalancerArn":"foreign-vpc-lb","VpcId":"vpc-foreign"}]}'
        else
            echo '{"LoadBalancers":[{"LoadBalancerArn":"foreign-vpc-lb","VpcId":"vpc-foreign"}]}'
        fi ;;
    'elb describe-tags'|'elbv2 describe-tags')
        value=owned
        [[ "$MOCK_CASE" != foreign-lb ]] || value=shared
        jq -n --arg value "$value" '{TagDescriptions:[{Tags:[
            {Key:"kubernetes.io/cluster/rtc-eks-123-2",Value:$value}]}]}' ;;
    'elb delete-load-balancer'|'elbv2 delete-load-balancer')
        [[ "$MOCK_CASE" != lb-delete-failed ]] || exit 1
        [[ "$MOCK_CASE" == lb-still-present ]] || touch "$MOCK_STATE/lb-deleted" ;;
    'ec2 describe-security-groups')
        [[ "$MOCK_CASE" != sg-inventory-denied ]] || exit 1
        ownership=owned
        [[ "$MOCK_CASE" != foreign-sg ]] || ownership=shared
        target_stack=owned-root-stack
        [[ "$MOCK_CASE" != foreign-ingress ]] || target_stack=foreign-stack
        target_tags="$(jq -nc --arg stack "$target_stack" \
            '[{Key:"aws:cloudformation:stack-id",Value:$stack}]')"
        if [[ "$MOCK_CASE" == cluster-tagged ||
            "$MOCK_CASE" == shared-cluster-tagged ]]; then
            value=owned
            [[ "$MOCK_CASE" != shared-cluster-tagged ]] || value=shared
            target_tags="$(jq -nc --arg value "$value" \
                '[{Key:"kubernetes.io/cluster/rtc-eks-123-2",Value:$value}]')"
        fi
        jq -n --arg ownership "$ownership" \
            --argjson target_tags "$target_tags" \
            --arg deleted "$(test -f "$MOCK_STATE/sg-deleted" && echo yes || echo no)" \
            --arg revoked "$(test -f "$MOCK_STATE/ingress-revoked" && echo yes || echo no)" '{
            SecurityGroups: ([
                {GroupId:"sg-node",GroupName:"node",VpcId:"vpc-abc123",
                 Tags:$target_tags,
                 IpPermissions: (if $revoked == "yes" then [] else [
                    {IpProtocol:"tcp",FromPort:30000,ToPort:32767,
                     IpRanges:[{CidrIp:"10.0.0.0/8"}],
                     UserIdGroupPairs:[{GroupId:"sg-elb"},{GroupId:"sg-unrelated"}]}] end)},
                {GroupId:"sg-foreign-vpc",GroupName:"k8s-elb-other",VpcId:"vpc-foreign",
                 Tags:[{Key:"kubernetes.io/cluster/rtc-eks-123-2",Value:"owned"}]}
            ] + if $deleted == "yes" then [] else [
                {GroupId:"sg-elb",GroupName:"k8s-elb-owned",VpcId:"vpc-abc123",
                 Tags:[{Key:"kubernetes.io/cluster/rtc-eks-123-2",Value:$ownership}]}
            ] end)}' ;;
    'ec2 revoke-security-group-ingress')
        [[ "$MOCK_CASE" != ingress-revoke-failed ]] || exit 1
        [[ "$*" != *sg-unrelated* && "$*" != *CidrIp* ]] || exit 99
        touch "$MOCK_STATE/ingress-revoked"
        if [[ "$MOCK_CASE" == rule-gone ]]; then
            echo 'An error occurred (InvalidPermission.NotFound): rule was removed' >&2
            exit 255
        elif [[ "$MOCK_CASE" == target-gone ]]; then
            echo 'An error occurred (InvalidGroup.NotFound): group was removed' >&2
            exit 255
        fi ;;
    'ec2 delete-security-group')
        [[ "$MOCK_CASE" != sg-delete-failed ]] || exit 1
        [[ -f "$MOCK_STATE/ingress-revoked" ]] || exit 1
        attempts="$(( $(cat "$MOCK_STATE/sg-attempts") + 1 ))"
        echo "$attempts" >"$MOCK_STATE/sg-attempts"
        if [[ "$MOCK_CASE" == dependency-stuck ]] ||
            { [[ "$MOCK_CASE" == dependency-delayed ]] && (( attempts <= 5 )); }; then
            echo 'An error occurred (DependencyViolation): ELB still detaching' >&2
            exit 255
        fi
        if [[ "$MOCK_CASE" == group-gone || "$MOCK_CASE" == target-gone ]]; then
            touch "$MOCK_STATE/sg-deleted"
            echo 'An error occurred (InvalidGroup.NotFound): group was removed' >&2
            exit 255
        fi
        [[ "$MOCK_CASE" == sg-still-present ]] || touch "$MOCK_STATE/sg-deleted" ;;
    'ec2 describe-volumes')
        [[ "$MOCK_CASE" != disk-inventory-denied ]] || { echo AccessDenied >&2; exit 1; }
        if [[ -f "$MOCK_STATE/disk-deleted" ]]; then echo '{"Volumes":[]}'; exit 0; fi
        state=available
        [[ -f "$MOCK_STATE/nodes-deleted" ]] || state=in-use
        [[ "$MOCK_CASE" != available-disk ]] || state=available
        owner="$EXPECTED_OWNER"
        [[ "$MOCK_CASE" != foreign-disk ]] || owner=foreign
        if [[ "$MOCK_CASE" == changed-disk && "$*" == *--volume-ids* ]]; then owner=foreign; fi
        jq -n --arg state "$state" --arg owner "$owner" '{Volumes:[{
            VolumeId:"vol-abc123",State:$state,Tags:[
                {Key:"rtc-owner",Value:$owner},
                {Key:"rtc-cluster",Value:"rtc-eks-123-2"},
                {Key:"rtc-test-volume",Value:"true"}]}]}' ;;
    'eks describe-nodegroup')
        owner="$EXPECTED_OWNER"
        [[ "$MOCK_CASE" != foreign-workers ]] || owner=foreign
        jq -n --arg owner "$owner" '{nodegroup:{clusterName:"rtc-eks-123-2",
            nodegroupName:"recipes",tags:{"rtc-owner":$owner}}}' ;;
    'eks delete-nodegroup')
        [[ "$MOCK_CASE" != worker-delete-failed ]] || exit 1 ;;
    'eks wait')
        [[ "$MOCK_CASE" != worker-wait-failed ]] || exit 1
        touch "$MOCK_STATE/nodes-deleted" ;;
    'ec2 wait')
        [[ "$MOCK_CASE" != disk-still-attached ]] || exit 1 ;;
    'ec2 delete-volume') touch "$MOCK_STATE/disk-deleted" ;;
    *) echo "Unexpected AWS call: $*" >&2; exit 99 ;;
esac
EOF
cat >"$tmp/bin/eksctl" <<'EOF'
#!/bin/bash
echo "eksctl $*" >>"$CALL_LOG"
if [[ "$MOCK_CASE" == cluster-delete-failed ]]; then
    exit 1
fi
if [[ "$MOCK_CASE" == api-down && " $* " != *" --force "* ]]; then
    echo "Kubernetes API unavailable; refusing normal eksctl deletion" >&2
    exit 1
fi
[[ -f "$MOCK_STATE/sg-deleted" ]] || {
    echo "VPC deletion blocked by orphan ELB security group" >&2
    exit 1
}
touch "$MOCK_STATE/cluster-deleted"
EOF
chmod +x "$tmp/bin/"*

run_cleanup() { bash "$root/.github/scripts/managed-kubernetes-cluster.sh" delete eks; }
for failure in service-stuck namespace-stuck pv-stuck api-down kubeconfig-failed kube-timeout; do
    reset_case
    if MOCK_CASE="$failure" run_cleanup >"$tmp/output" 2>&1; then
        fail "$failure did not preserve the failed Kubernetes cleanup status"
    fi
    grep -q '^eksctl delete cluster' "$CALL_LOG" || { cat "$tmp/output"; fail "$failure abandoned cluster cleanup"; }
    [[ -f "$MOCK_STATE/cluster-deleted" ]] || fail "$failure did not complete eksctl teardown"
    grep -q '^eksctl delete cluster .*--force$' "$CALL_LOG" || fail "$failure omitted checked recovery force mode"
    grep -q '^aws ec2 delete-volume --volume-id vol-abc123' "$CALL_LOG" || fail "$failure omitted owned disk recovery"
    grep -q '^aws ec2 revoke-security-group-ingress --group-id sg-node ' "$CALL_LOG" ||
        fail "$failure omitted the node ingress reference"
    grep -q '^aws ec2 delete-security-group --group-id sg-elb$' "$CALL_LOG" ||
        fail "$failure omitted the orphan ELB group"
    ! grep -q 'delete-security-group.*sg-foreign-vpc' "$CALL_LOG" ||
        fail "$failure deleted a group outside the owned VPC"
    ! grep -q foreign-vpc-lb "$CALL_LOG" || fail "$failure touched another VPC"
    if [[ "$failure" == pv-stuck ]]; then
        [[ "$(grep -c 'kubectl wait --for=delete persistentvolume/late-disk' "$CALL_LOG")" == 3 ]] ||
            fail "PV retries or the post-namespace inventory are missing"
    fi
done
reset_case
MOCK_CASE=transient run_cleanup >"$tmp/output" 2>&1 || { cat "$tmp/output"; fail "transient cleanup failure was not retried"; }
! grep -q -- '--force' "$CALL_LOG" || fail "successful Kubernetes cleanup forced cluster deletion"
[[ "$(grep -c 'kubectl delete service envoy' "$CALL_LOG")" == 2 ]] || fail "transient Service deletion did not retry"
for failure in foreign-stack foreign-lb foreign-disk changed-disk foreign-workers \
    disk-still-attached lb-inventory-denied disk-inventory-denied lb-delete-failed lb-still-present \
    worker-delete-failed worker-wait-failed foreign-sg foreign-ingress \
    sg-inventory-denied ingress-revoke-failed sg-delete-failed sg-still-present \
    dependency-stuck shared-cluster-tagged; do
    reset_case
    if MOCK_CASE="$failure" run_cleanup >"$tmp/output" 2>&1; then fail "$failure was accepted"; fi
    ! grep -q '^eksctl delete cluster' "$CALL_LOG" || fail "$failure blindly deleted the cluster"
    ! grep -q '^aws ec2 delete-volume' "$CALL_LOG" || fail "$failure deleted an unsafe disk"
    if [[ "$failure" == foreign-sg || "$failure" == foreign-ingress ||
        "$failure" == shared-cluster-tagged ]]; then
        ! grep -q '^aws ec2 revoke-security-group-ingress' "$CALL_LOG" ||
            fail "$failure changed an unsafe ingress rule"
        ! grep -q '^aws ec2 delete-security-group' "$CALL_LOG" ||
            fail "$failure deleted an unsafe security group"
    fi
    if [[ "$failure" == dependency-stuck ]]; then
        [[ "$(cat "$MOCK_STATE/clock")" == 300 ]] ||
            fail "dependency retries did not stop at five minutes"
        [[ "$(cat "$MOCK_STATE/sg-attempts")" == 30 ]] ||
            fail "dependency retries did not continue through the allowed time"
    fi
    if [[ "$failure" == ingress-revoke-failed ]]; then
        [[ "$(grep -c '^aws ec2 revoke-security-group-ingress ' "$CALL_LOG")" == 1 ]] ||
            fail "unexpected ingress error was retried"
    elif [[ "$failure" == sg-delete-failed ]]; then
        [[ "$(grep -c '^aws ec2 delete-security-group ' "$CALL_LOG")" == 1 ]] ||
            fail "unexpected deletion error was retried"
    fi
done
for success in classic available-disk dependency-delayed rule-gone group-gone \
    target-gone cluster-tagged; do
    reset_case
    MOCK_CASE="$success" run_cleanup >"$tmp/output" 2>&1 || { cat "$tmp/output"; fail "$success recovery failed"; }
    [[ "$(tail -n1 "$CALL_LOG")" == "eksctl delete cluster --name $name --region test-region --wait" ]] ||
        fail "cluster deletion did not follow confirmed AWS cleanup"
    if [[ "$success" == available-disk ]]; then
        ! grep -q '^aws eks delete-nodegroup' "$CALL_LOG" || fail "available disk caused needless worker deletion"
    elif [[ "$success" == classic ]]; then
        grep -q '^aws elb delete-load-balancer --load-balancer-name owned-classic' "$CALL_LOG" ||
            fail "classic load balancer recovery was not exercised"
    fi
    if [[ "$success" == dependency-delayed ]]; then
        [[ "$(cat "$MOCK_STATE/sg-attempts")" == 6 ]] ||
            fail "security group deletion did not survive five dependency failures"
    fi
done
reset_case
if MOCK_CASE=cluster-delete-failed run_cleanup >"$tmp/output" 2>&1; then fail "cluster deletion failure was hidden"; fi
echo "Managed EKS cleanup recovery tests passed"
