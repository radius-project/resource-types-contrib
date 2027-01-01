#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/scripts"
cp "$root/.github/scripts/cleanup-expired-managed-kubernetes.sh" "$tmp/scripts/"
export PATH="$tmp/bin:$PATH" CALL_LOG="$tmp/calls" MOCK_CASE=expired
export GITHUB_REPOSITORY=radius-project/resource-types-contrib RTC_CLOUD_TESTS_APPROVED=true
export AWS_ACCOUNT_ID=123456789012 AZURE_SUBSCRIPTION_ID=test-subscription RTC_CLOUD_REGION=us-west-2
export OLD_TIME RECENT_TIME
OLD_TIME="$(date -u -d '13 hours ago' +%FT%TZ)"
RECENT_TIME="$(date -u -d '1 hour ago' +%FT%TZ)"
cat >"$tmp/bin/az" <<'EOF'
#!/bin/bash
case "$1 $2" in
    'account show') echo "${MOCK_SUBSCRIPTION:-test-subscription}" ;;
    'group list')
        [[ "$MOCK_CASE" != inventory-denied ]] || exit 1
        jq -n --arg owner "${MOCK_OWNER-radius-project/resource-types-contrib/123/2}" \
            '[{name:"rtc-aks-123-2",tags:{"rtc-owner":$owner}},{name:"shared",tags:{}}]' ;;
    *) exit 99 ;;
esac
EOF
cat >"$tmp/bin/aws" <<'EOF'
#!/bin/bash
case "$1 $2" in
    'sts get-caller-identity') echo "${MOCK_ACCOUNT:-123456789012}" ;;
    'cloudformation describe-stacks')
        [[ "$MOCK_CASE" != inventory-denied ]] || exit 1
        jq -n --arg owner "${MOCK_OWNER-radius-project/resource-types-contrib/123/2}" \
            '{Stacks:[{StackName:"eksctl-rtc-eks-123-2-cluster",Tags:[{Key:"rtc-owner",Value:$owner}]},
                {StackName:"eksctl-rtc-eks-123-2-nodegroup-recipes",Tags:[]}]}' ;;
    *) exit 99 ;;
esac
EOF
cat >"$tmp/bin/gh" <<'EOF'
#!/bin/bash
[[ "$*" == "api repos/radius-project/resource-types-contrib/actions/runs/123/attempts/2" ]] || exit 99
[[ "$MOCK_CASE" != run-denied ]] || exit 1
state=completed
[[ "$MOCK_CASE" != active ]] || state=in_progress
time="$OLD_TIME"
[[ "$MOCK_CASE" != recent ]] || time="$RECENT_TIME"
path=.github/workflows/managed-kubernetes-recipe-pack-tests.yaml
[[ "$MOCK_CASE" != foreign-workflow ]] || path=.github/workflows/other.yaml
id=123
[[ "$MOCK_CASE" != wrong-run ]] || id=456
jq -n --arg status "$state" --arg time "$time" --arg path "$path" --argjson id "$id" \
    '{id:$id,run_attempt:2,repository:{full_name:"radius-project/resource-types-contrib"},
        status:$status,updated_at:$time,path:$path}'
EOF
cat >"$tmp/scripts/managed-kubernetes-cluster.sh" <<'EOF'
#!/bin/bash
echo "$* run=$GITHUB_RUN_ID attempt=$GITHUB_RUN_ATTEMPT" >>"$CALL_LOG"
[[ "$MOCK_CASE" != cleanup-failed ]]
EOF
chmod +x "$tmp/bin/"*
fail() { echo "FAIL: $*" >&2; exit 1; }
for provider in aks eks; do
    for scenario in expired recent active foreign-workflow wrong-run run-denied inventory-denied cleanup-failed; do
        : >"$CALL_LOG"
        if MOCK_CASE="$scenario" bash "$tmp/scripts/cleanup-expired-managed-kubernetes.sh" "$provider" \
            >"$tmp/output" 2>&1; then
            case "$scenario" in expired|recent|active) ;; *) fail "$provider $scenario passed" ;; esac
        else
            case "$scenario" in expired|recent|active) cat "$tmp/output"; fail "$provider $scenario failed" ;; esac
        fi
        if [[ "$scenario" == expired || "$scenario" == cleanup-failed ]]; then
            grep -Fxq "delete $provider run=123 attempt=2" "$CALL_LOG" || fail "expired run lost its deletion identity"
        else
            [[ ! -s "$CALL_LOG" ]] || fail "$provider $scenario deleted a protected cluster"
        fi
    done
    for mismatch in foreign ''; do
        : >"$CALL_LOG"
        if MOCK_OWNER="$mismatch" bash "$tmp/scripts/cleanup-expired-managed-kubernetes.sh" "$provider" \
            >"$tmp/output" 2>&1; then
            fail "foreign or missing owner passed"
        fi
        [[ ! -s "$CALL_LOG" ]] || fail "foreign or missing owner caused deletion"
    done
    : >"$CALL_LOG"
    if MOCK_ACCOUNT=000000000000 MOCK_SUBSCRIPTION=wrong \
        bash "$tmp/scripts/cleanup-expired-managed-kubernetes.sh" "$provider" >"$tmp/output" 2>&1; then
        fail "wrong cloud account passed"
    fi
    [[ ! -s "$CALL_LOG" ]] || fail "wrong account caused deletion"
done
echo "Expired managed Kubernetes recovery tests passed"
