#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
mkdir "$fixture/bin"
export BLOB_CALLS="$fixture/calls" BLOB_POD="$fixture/pod.json"
cat >"$fixture/bin/kubectl" <<'SH'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >>"$BLOB_CALLS"
case "$1" in
    get)
        if [[ "${BLOB_INVALID:-0}" == 1 ]]; then echo '{"items":[]}'; exit; fi
        cat <<'JSON'
{"items":[{"spec":{"template":{"spec":{"containers":[{"name":"demo","env":[
{"name":"STORAGE_CONNECTIONSTRING","valueFrom":{"secretKeyRef":{"name":"radius-output","key":"connectionString"}}},
{"name":"STORAGE_ACCOUNTKEY","valueFrom":{"secretKeyRef":{"name":"radius-output","key":"accountKey"}}}
]}]}}}}]}
JSON
        ;;
    create) cat >"$BLOB_POD"; exit "${BLOB_CREATE_STATUS:-0}" ;;
    wait) exit "${BLOB_WAIT_STATUS:-0}" ;;
    delete) exit "${BLOB_DELETE_STATUS:-0}" ;;
    *) exit 1 ;;
esac
SH
chmod +x "$fixture/bin/kubectl"
export PATH="$fixture/bin:$PATH"
helper="$root/Storage/objectStorage/test/verify-consumer.sh"
bash "$helper" isolated testapp
python3 - "$BLOB_POD" <<'PY'
import json, sys
with open(sys.argv[1]) as source:
    pod = json.load(source)
assert pod["metadata"]["namespace"] == "isolated"
assert pod["spec"]["activeDeadlineSeconds"] == 60
assert pod["spec"]["restartPolicy"] == "Never"
env = pod["spec"]["containers"][0]["env"]
assert all(e["valueFrom"]["secretKeyRef"]["name"] == "radius-output" for e in env)
assert [e["valueFrom"]["secretKeyRef"]["key"] for e in env] == ["connectionString", "accountKey"]
assert all("value" not in e for e in env)
script = pod["spec"]["containers"][0]["command"][2]
assert "$(" not in script and "$$" not in script
PY
grep -q '^delete pod blob-check-' "$BLOB_CALLS"
: >"$BLOB_CALLS"
if BLOB_WAIT_STATUS=1 bash "$helper" isolated testapp; then
    echo "Error: Failed Blob access was hidden." >&2; exit 1
fi
grep -q '^delete pod blob-check-' "$BLOB_CALLS"
: >"$BLOB_CALLS"
if BLOB_CREATE_STATUS=1 bash "$helper" isolated testapp; then exit 1; fi
if grep -q '^delete ' "$BLOB_CALLS"; then
    echo "Error: Failed create deleted an unowned Pod." >&2; exit 1
fi
: >"$BLOB_CALLS"
if BLOB_INVALID=1 bash "$helper" isolated testapp; then exit 1; fi
if grep -q '^wait ' "$BLOB_CALLS" || grep -q '^delete ' "$BLOB_CALLS"; then exit 1; fi
if BLOB_DELETE_STATUS=1 bash "$helper" isolated testapp; then
    echo "Error: Cleanup failure was hidden." >&2; exit 1
fi

# The shared dispatcher must run the assertion before application cleanup, for
# either Kubernetes recipe language, without adding an Azure requirement.
source "$root/.github/scripts/lib-recipe-test.sh"
: >"$BLOB_CALLS"
RTC_TEST_PLATFORM=kubernetes rtc_assert_recipe_result Radius.Storage/objectStorage testapp workspace isolated
grep -q '^wait pod/blob-check-' "$BLOB_CALLS"
: >"$BLOB_CALLS"
RTC_TEST_PLATFORM=azure rtc_assert_recipe_result Radius.Storage/objectStorage testapp workspace isolated
[[ ! -s "$BLOB_CALLS" ]]
rtc_deploy_with_retry() { printf 'deploy\n' >>"$BLOB_CALLS"; }
rtc_cleanup_kubernetes_resources() { printf 'cleanup\n' >>"$BLOB_CALLS"; }
rtc_collect_test_diagnostics() { printf 'diagnostics\n' >>"$BLOB_CALLS"; }
rad() { printf 'rad %s\n' "$*" >>"$BLOB_CALLS"; }
for wait_status in 0 1; do
    : >"$BLOB_CALLS"
    status=0
    RTC_TEST_PLATFORM=kubernetes BLOB_WAIT_STATUS="$wait_status" \
        rtc_deploy_and_assert_test_app_once "$root/Storage/objectStorage/test/app.bicep" \
            Radius.Storage/objectStorage blobtest /test/environment workspace isolated || status=$?
    [[ "$status" == "$wait_status" ]]
    python3 - "$BLOB_CALLS" <<'PY'
import sys
with open(sys.argv[1]) as source:
    calls = source.read()
assert calls.index("deploy\n") < calls.index("wait pod/blob-check-")
assert calls.index("wait pod/blob-check-") < calls.index("delete pod blob-check-")
assert calls.index("delete pod blob-check-") < calls.index("rad app delete ")
assert calls.rstrip().endswith("cleanup")
PY
done
echo "Blob consumer assertion tests passed"
