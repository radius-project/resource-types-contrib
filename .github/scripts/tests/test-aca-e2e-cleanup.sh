#!/bin/bash

# Offline tests for ACA test-group cleanup: test-aca-e2e.sh --cleanup deletes
# only a group carrying the run's tag, and the nightly sweep deletes only
# rrttest-*-aca groups older than the cutoff. Azure CLI calls are mocked.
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
    "group delete") grep -v "^$name " "$AZ_STATE" >"$AZ_STATE.new" || true; mv "$AZ_STATE.new" "$AZ_STATE" ;;
    *) echo "unexpected az $*" >&2; exit 1 ;;
esac
MOCK
chmod +x "$tmp/bin/az"
export PATH="$tmp/bin:$PATH" AZ_LOG="$tmp/az.log" AZ_STATE="$tmp/groups" AZ_LIST="$tmp/list.json"
export AZURE_SUBSCRIPTION_ID=00000000-0000-0000-0000-000000000001

fail() { echo "FAIL: $*" >&2; exit 1; }

# --cleanup deletes a group tagged with this run and confirms it is gone.
printf 'rrttest-1-1-aca run-1\n' >"$AZ_STATE"
: >"$AZ_LOG"
AZURE_RESOURCE_GROUP=rrttest-1-1-aca RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup >/dev/null
grep -q 'group delete --name rrttest-1-1-aca' "$AZ_LOG" || fail "--cleanup did not delete the run's group"
[[ ! -s "$AZ_STATE" ]] || fail "the run's group still exists"

# --cleanup refuses a group tagged by another run, and fails.
printf 'ns-shared someone-else\n' >"$AZ_STATE"
: >"$AZ_LOG"
if AZURE_RESOURCE_GROUP=ns-shared RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup 2>"$tmp/err"; then
    fail "--cleanup must fail for a group it does not own"
fi
grep -q 'refusing to delete ns-shared' "$tmp/err" || fail "missing refusal message"
! grep -q 'group delete' "$AZ_LOG" || fail "--cleanup deleted a group it does not own"

# --cleanup succeeds when the group is already gone.
: >"$AZ_STATE"
AZURE_RESOURCE_GROUP=rrttest-1-1-aca RTC_ACA_RUN_OWNER=run-1 \
    bash "$REPO_ROOT/.github/scripts/test-aca-e2e.sh" --cleanup >/dev/null ||
    fail "--cleanup must succeed for an absent group"

# The sweep deletes only groups older than the cutoff with a valid tag.
now="$(date +%s)"
old=$((now - 7 * 3600))
young=$((now - 3600))
printf 'rrttest-old-aca x\nrrttest-young-aca x\nrrttest-untagged-aca x\n' >"$AZ_STATE"
jq -n --arg old "$old" --arg young "$young" '[
    {name: "rrttest-old-aca", created: $old},
    {name: "rrttest-young-aca", created: $young},
    {name: "rrttest-untagged-aca", created: null}]' >"$AZ_LIST"
: >"$AZ_LOG"
bash "$REPO_ROOT/.github/scripts/sweep-aca-test-groups.sh" >"$tmp/out" 2>"$tmp/err"
grep -q 'group delete --name rrttest-old-aca' "$AZ_LOG" || fail "the sweep did not delete the old group"
[[ "$(grep -c 'group delete' "$AZ_LOG")" == 1 ]] || fail "the sweep deleted more than the old group"
grep -q 'keeping rrttest-untagged-aca' "$tmp/err" || fail "the sweep did not report the untagged group"
grep -q 'Deleted 1 leftover' "$tmp/out" || fail "the sweep did not report its count"

echo "ACA cleanup tests passed"
