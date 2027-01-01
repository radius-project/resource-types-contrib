#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

provider="${1:-}"
[[ "$provider" == aks || "$provider" == eks ]] &&
    [[ "${GITHUB_REPOSITORY:-}" == radius-project/resource-types-contrib &&
       "${RTC_CLOUD_TESTS_APPROVED:-}" == true ]] || {
    echo "Error: expired cluster cleanup requires the approved repository and provider." >&2
    exit 1
}
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ "$provider" == aks ]]; then
    account="$(az account show --query id -o tsv)"
    [[ -n "${AZURE_SUBSCRIPTION_ID:-}" && "$account" == "$AZURE_SUBSCRIPTION_ID" ]] || {
        echo "Error: expired AKS cleanup selected the wrong subscription." >&2; exit 1;
    }
    inventory="$(az group list --output json)"
    candidates="$(jq -er '[.[] | select(.name | startswith("rtc-aks-")) |
        [.name, (.tags["rtc-owner"] // "")] | @tsv] | join("\n")' <<<"$inventory")"
else
    account="$(aws sts get-caller-identity --query Account --output text)"
    [[ "${AWS_ACCOUNT_ID:-}" =~ ^[0-9]{12}$ && "$account" == "$AWS_ACCOUNT_ID" ]] || {
        echo "Error: expired EKS cleanup selected the wrong account." >&2; exit 1;
    }
    inventory="$(aws cloudformation describe-stacks --region "${RTC_CLOUD_REGION:?}" --output json)"
    candidates="$(jq -er '[.Stacks[] | select(.StackName | test("^eksctl-rtc-eks-[0-9]+-[0-9]+-cluster$")) |
        [(.StackName | ltrimstr("eksctl-") | rtrimstr("-cluster")),
         ([.Tags[]? | select(.Key == "rtc-owner") | .Value] | if length == 1 then .[0] else "" end)] |
        @tsv] | join("\n")' <<<"$inventory")"
fi

now="$(date +%s)"
status=0
while IFS=$'\t' read -r name owner; do
    [[ -n "$name" ]] || continue
    [[ "$name" =~ ^rtc-$provider-([0-9]+)-([0-9]+)$ ]] || continue
    run="${BASH_REMATCH[1]}"
    attempt="${BASH_REMATCH[2]}"
    if [[ "$owner" != "$GITHUB_REPOSITORY/$run/$attempt" ]]; then
        echo "Error: preserving $name: its ownership tag does not match." >&2
        status=1
        continue
    fi
    if ! record="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$run/attempts/$attempt")"; then
        echo "Error: preserving $name: the GitHub run cannot be verified." >&2
        status=1
        continue
    fi
    if ! jq -e --argjson run "$run" --argjson attempt "$attempt" \
        --arg repo "$GITHUB_REPOSITORY" '
        .id == $run and .run_attempt == $attempt and .repository.full_name == $repo and
        (.path == ".github/workflows/managed-kubernetes-recipe-pack-tests.yaml" or
         .path == ".github/workflows/nightly-recipe-pack-tests.yaml" or
         .path == ".github/workflows/release-candidate-recipe-pack-tests.yaml")
    ' <<<"$record" >/dev/null; then
        echo "Error: preserving $name: its run identity or workflow is not recognized." >&2
        status=1
        continue
    fi
    [[ "$(jq -er '.status' <<<"$record")" == completed ]] || continue
    updated="$(jq -er '.updated_at' <<<"$record")"
    if ! finished="$(date -d "$updated" +%s)"; then
        echo "Error: preserving $name: invalid run completion time." >&2
        status=1
        continue
    fi
    # Never recover a run until it has been completed for at least 12 hours.
    (( now - finished >= 43200 )) || continue
    echo "Recovering expired run-owned cluster $name"
    if ! GITHUB_RUN_ID="$run" GITHUB_RUN_ATTEMPT="$attempt" \
        timeout --kill-after=15s 3600s bash "$script_dir/managed-kubernetes-cluster.sh" delete "$provider"; then
        echo "Error: recovery of $name failed; inspect the retained resources." >&2
        status=1
    fi
done <<<"$candidates"
exit "$status"
