#!/bin/bash

# Offline tests for ACA test cleanup: test-aca-e2e.sh --cleanup deletes only a
# group carrying the run's tag, the nightly sweep deletes only old rrttest-*-aca
# groups owned by their run, and the driver stops when it cannot tell whether
# its kind cluster already exists. Azure, kind and Docker are mocked.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly REPO_ROOT
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

# Mock az. Groups live in $AZ_STATE as "<name> <rtcAcaRun tag>" lines; deleting
# a group removes its line. `group list` prints $AZ_LIST as already queried.
cat >"$tmp/bin/az" <<'MOCK'
#!/bin/bash
set -euo pipefail
echo "az $*" >>"$AZ_LOG"
name=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    [[ "${args[i]}" == --name ]] && name="${args[i + 1]}"
done
case "$1 $2" in
    "group list") cat "$AZ_LIST" ;;
    "group exists") if grep -q "^$name " "$AZ_STATE"; then echo true; else echo false; fi ;;
    "group show") awk -v n="$name" '$1 == n {print $2}' "$AZ_STATE" ;;
    "group delete")
        jq -s '.[0] + .[1]' "$AZ_DELETED" "$AZ_PENDING" >"$AZ_DELETED.new"
        mv "$AZ_DELETED.new" "$AZ_DELETED"
        echo '[]' >"$AZ_PENDING"
        grep -v "^$name " "$AZ_STATE" >"$AZ_STATE.new" || true
        mv "$AZ_STATE.new" "$AZ_STATE"
        ;;
    "keyvault list") cat "$AZ_VAULTS" ;;
    "keyvault list-deleted") cat "$AZ_DELETED" ;;
    "resource show") echo 'aca-test-redis.westus3.redis.azure.net' ;;
    "account get-access-token") echo test-token ;;
    "keyvault purge")
        [[ "${AZ_FAIL_PURGE:-false}" != true ]] || exit 1
        jq --arg name "$name" 'map(select(.name != $name))' "$AZ_DELETED" >"$AZ_DELETED.new"
        mv "$AZ_DELETED.new" "$AZ_DELETED"
        ;;
    *) echo "unexpected az $*" >&2; exit 1 ;;
esac
MOCK
chmod +x "$tmp/bin/az"
export PATH="$tmp/bin:$PATH" AZ_LOG="$tmp/az.log" AZ_STATE="$tmp/groups" AZ_LIST="$tmp/list.json"
export AZURE_SUBSCRIPTION_ID=00000000-0000-0000-0000-000000000001
export AZ_DELETED="$tmp/deleted" AZ_PENDING="$tmp/pending" AZ_VAULTS="$tmp/vaults"
echo '[]' >"$AZ_DELETED"
echo '[]' >"$AZ_PENDING"
echo '[]' >"$AZ_VAULTS"

fail() { echo "FAIL: $*" >&2; exit 1; }

# --cleanup deletes a group tagged with this run and confirms it is gone.
printf 'rrttest-1-1-aca run-1\n' >"$AZ_STATE"
: >"$AZ_LOG"
echo '[{"name":"kv-live","tags":{"rtcAcaRun":"run-1"}}]' >"$AZ_VAULTS"
vault_prefix="/subscriptions/$AZURE_SUBSCRIPTION_ID/resourceGroups/rrttest-1-1-aca/providers/Microsoft.KeyVault/vaults/"
jq -n --arg id "${vault_prefix}kv-live" \
    '[{name:"kv-live", properties:{vaultId:$id,location:"westus3",tags:{rtcAcaRun:"run-1"}}}]' >"$AZ_PENDING"
jq -n --arg id "$vault_prefix" '[
    {name:"kv-deleted", properties:{vaultId:($id+"kv-deleted"),location:"westus3",tags:{rtcAcaRun:"run-1"}}},
    {name:"kv-foreign", properties:{vaultId:($id+"kv-foreign"),location:"westus3",tags:{rtcAcaRun:"other"}}},
    {name:"kv-other-rg", properties:{vaultId:(($id | sub("rrttest-1-1-aca"; "another-rg"))+"kv-other-rg"),location:"westus3",tags:{rtcAcaRun:"run-1"}}}
]' >"$AZ_DELETED"
AZURE_RESOURCE_GROUP=rrttest-1-1-aca RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup >/dev/null
grep -q 'group delete --name rrttest-1-1-aca' "$AZ_LOG" || fail "--cleanup did not delete the run's group"
[[ ! -s "$AZ_STATE" ]] || fail "the run's group still exists"
grep -q 'keyvault purge --name kv-live --location westus3' "$AZ_LOG" || fail "cleanup did not purge the vault from group deletion"
grep -q 'keyvault purge --name kv-deleted --location westus3' "$AZ_LOG" || fail "cleanup did not purge the vault Radius previously deleted"
! grep -Eq 'keyvault purge --name (kv-foreign|kv-other-rg)' "$AZ_LOG" || fail "cleanup purged an unrelated vault"
echo '[]' >"$AZ_VAULTS"

cat >"$tmp/bin/redis-cli" <<'MOCK'
#!/bin/bash
set -euo pipefail
[[ "$REDISCLI_AUTH" == test-token && "$1" == --tls ]] || exit 1
printf '%s %s\n' "${@: -2}" >>"$REDIS_LOG"
if [[ "${@: -2:1}" == EXISTS && "${REDIS_KEEP_KEY:-false}" == true ]]; then
    echo 1
else
    echo 0
fi
MOCK
chmod +x "$tmp/bin/redis-cli"
export REDIS_LOG="$tmp/redis.log"
export RTC_ACA_REDIS_ID=/subscriptions/test/resourceGroups/test-rg/providers/Microsoft.Cache/redisEnterprise/aca-test-redis
export RTC_ACA_REDIS_RUNNER_OBJECT_ID=00000000-0000-0000-0000-000000000002
RTC_ACA_CHECK_DAPR=true AZURE_RESOURCE_GROUP=rrttest-1-1-aca RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup >/dev/null
diff -u <(printf '%s\n' 'DEL dapr-state-client||rrttest-1-1-aca-state' \
    'EXISTS dapr-state-client||rrttest-1-1-aca-state' 'DEL rrttest-1-1-aca-config' \
    'EXISTS rrttest-1-1-aca-config') "$REDIS_LOG" ||
    fail "cleanup must remove and verify only the run's two Dapr keys"
if RTC_ACA_CHECK_DAPR=true AZURE_RESOURCE_GROUP=rrttest-1-1-aca RTC_ACA_RUN_OWNER=run-1 \
    REDIS_KEEP_KEY=true bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup \
    >"$tmp/out" 2>"$tmp/err"; then
    fail "cleanup must fail if a Dapr key remains"
fi
grep -q 'shared Redis test key .* was not removed' "$tmp/err" ||
    fail "missing Redis verification error"

# An existing group owned by another run is not permission to delete Redis keys.
printf 'rrttest-1-1-aca other-run\n' >"$AZ_STATE"
: >"$REDIS_LOG"
if RTC_ACA_CHECK_DAPR=true AZURE_RESOURCE_GROUP=rrttest-1-1-aca RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup >"$tmp/out" 2>"$tmp/err"; then
    fail "cleanup must fail for a Dapr test group that belongs to another run"
fi
[[ ! -s "$REDIS_LOG" ]] || fail "cleanup accessed Redis for an unowned group"

# --cleanup refuses a group tagged by another run, and fails.
printf 'shared-rg someone-else\n' >"$AZ_STATE"
: >"$AZ_LOG"
if AZURE_RESOURCE_GROUP=shared-rg RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup 2>"$tmp/err"; then
    fail "--cleanup must fail for a group it does not own"
fi
grep -q 'refusing to delete shared-rg' "$tmp/err" || fail "missing refusal message"
! grep -q 'group delete' "$AZ_LOG" || fail "--cleanup deleted a group it does not own"

# --cleanup succeeds when the group is already gone.
: >"$AZ_STATE"
jq -n --arg id "${vault_prefix}kv-retry" \
    '[{name:"kv-retry", properties:{vaultId:$id,location:"westus3",tags:{rtcAcaRun:"run-1"}}}]' >"$AZ_DELETED"
: >"$REDIS_LOG"
if RTC_ACA_CHECK_DAPR=true AZURE_RESOURCE_GROUP=RRTTEST-1-1-ACA RTC_ACA_RUN_OWNER=run-1 AZ_FAIL_PURGE=true \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup >/dev/null 2>&1; then
    fail "--cleanup must not report success when a vault purge fails"
fi
grep -Fxq 'EXISTS rrttest-1-1-aca-config' "$REDIS_LOG" ||
    fail "failed vault purge must not skip cleanup of the run's Redis keys"
AZURE_RESOURCE_GROUP=rrttest-1-1-aca RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup >/dev/null ||
    fail "--cleanup must succeed for an absent group"
jq -e 'length == 0' "$AZ_DELETED" >/dev/null || fail "fallback cleanup left an owned soft-deleted vault"

# The sweep deletes only old groups whose ownership tag matches their name.
now="$(date +%s)"
old=$((now - 7 * 3600))
young=$((now - 3600))
printf 'rrttest-1-1-aca 1-1\nrrttest-2-1-aca 2-1\nrrttest-3-1-aca 3-1\nrrttest-4-1-aca x\nrrttest--aca x\n' >"$AZ_STATE"
jq -n --arg old "$old" --arg young "$young" '[
    {name: "rrttest-1-1-aca", created: $old, owner: "1-1"},
    {name: "rrttest-2-1-aca", created: $young, owner: "2-1"},
    {name: "rrttest-3-1-aca", created: null, owner: "3-1"},
    {name: "rrttest-4-1-aca", created: $old, owner: null},
    {name: "rrttest--aca", created: $old, owner: null}]' >"$AZ_LIST"
: >"$AZ_LOG"
bash "$REPO_ROOT/.github/scripts/sweep-aca-test-groups.sh" >"$tmp/out" 2>"$tmp/err"
grep -q 'group delete --name rrttest-1-1-aca' "$AZ_LOG" || fail "the sweep did not delete the old group"
[[ "$(grep -c 'group delete' "$AZ_LOG")" == 1 ]] || fail "the sweep deleted more than the old group"
grep -q 'keeping rrttest-3-1-aca; it has no valid creationTime' "$tmp/err" || fail "the sweep did not report the untimed group"
grep -q 'keeping rrttest-4-1-aca; its rtcAcaRun tag' "$tmp/err" || fail "the sweep did not report the unowned group"
grep -q 'keeping rrttest--aca; its rtcAcaRun tag' "$tmp/err" || fail "an empty owner must not match an empty name segment"
grep -q 'Deleted 1 leftover' "$tmp/out" || fail "the sweep did not report its count"

# An interrupted cleanup can leave an old vault after the group is gone.
jq -n --arg sub "$AZURE_SUBSCRIPTION_ID" --argjson old "$old" --argjson young "$young" '
    def vault($name; $group; $owner; $deleted):
        {name:$name, properties:{vaultId:"/subscriptions/\($sub)/resourceGroups/\($group)/providers/Microsoft.KeyVault/vaults/\($name)",
            location:"westus3", deletionDate:$deleted, tags:{rtcAcaRun:$owner}}};
    ($old | todateiso8601 | sub("Z$"; ".123+00:00")) as $old_date
    | [
        vault("kv-orphan"; "rrttest-5-1-aca"; "5-1"; $old_date),
        vault("kv-recent"; "rrttest-6-1-aca"; "6-1"; ($young | todateiso8601)),
        vault("kv-untimed"; "rrttest-7-1-aca"; "7-1"; "invalid"),
        vault("kv-wrong-owner"; "rrttest-8-1-aca"; "9-1"; $old_date),
        vault("kv-active-group"; "rrttest-2-1-aca"; "2-1"; $old_date)
    ]' >"$AZ_DELETED"
echo '[]' >"$AZ_LIST"
: >"$AZ_LOG"
bash "$REPO_ROOT/.github/scripts/sweep-aca-test-groups.sh" >"$tmp/out" 2>"$tmp/err"
grep -q 'keyvault purge --name kv-orphan --location westus3' "$AZ_LOG" || fail "the sweep did not purge the old orphan"
[[ "$(grep -c 'keyvault purge' "$AZ_LOG")" == 1 ]] || fail "the sweep purged an unrelated vault"
! grep -q 'group delete' "$AZ_LOG" || fail "the orphan sweep must not delete groups"

# The sweep fails, rather than reporting nothing to delete, on an unreadable list.
echo 'not json' >"$AZ_LIST"
if bash "$REPO_ROOT/.github/scripts/sweep-aca-test-groups.sh" >/dev/null 2>&1; then
    fail "the sweep must fail when the group list is not JSON"
fi

# The driver stops before creating anything when it cannot list kind clusters,
# so its cleanup never deletes a cluster it did not create.
# shellcheck disable=SC2016 # The mocks expand $* and $AZ_LOG when they run.
for tool in curl docker helm kubectl node openssl rad; do
    printf '#!/bin/bash\necho "%s $*" >>"$AZ_LOG"\n' "$tool" >"$tmp/bin/$tool"
    chmod +x "$tmp/bin/$tool"
done
# shellcheck disable=SC2016
printf '#!/bin/bash\necho "kind $*" >>"$AZ_LOG"\n[[ "$1" != get ]] || exit 1\n' >"$tmp/bin/kind"
chmod +x "$tmp/bin/kind"
: >"$AZ_LOG"
if AZURE_TENANT_ID=t AZURE_CLIENT_ID=c AZURE_LOCATION=westus3 TEST_AZURE_OIDC_JSON='{}' \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" >/dev/null 2>&1; then
    fail "the driver must fail when kind cannot list clusters"
fi
! grep -Eq 'kind delete|docker rm|az group' "$AZ_LOG" || fail "the driver acted after failed discovery: $(cat "$AZ_LOG")"

echo "ACA cleanup tests passed"
