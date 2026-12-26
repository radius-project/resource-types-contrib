#!/bin/bash

# ------------------------------------------------------------
# Copyright 2026 The Radius Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ------------------------------------------------------------

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
readonly SCRIPT="${REPO_ROOT}/.github/scripts/install-radius-cli.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rtc-install-rad-tests-XXXXXX")"
trap 'rm -rf "${TEST_ROOT}"' EXIT

readonly BASE_PATH="/usr/bin:/bin"
export INSTALL_ARGS="${TEST_ROOT}/install-args"
export INSTALL_BIN="${TEST_ROOT}/bin"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

run_install() {
    local url="$1"
    shift
    rm -rf "${INSTALL_BIN}" "${INSTALL_ARGS}"
    mkdir -p "${INSTALL_BIN}"
    RAD_INSTALL_SCRIPT_URL="${url}" PATH="${INSTALL_BIN}:${BASE_PATH}" \
        "${SCRIPT}" "$@" >"${TEST_ROOT}/out" 2>&1
}

expect_failure() {
    local name="$1" url="$2" message="$3" installer_runs="$4"
    if run_install "${url}" edge; then
        fail "${name}: install succeeded"
    fi
    grep -F -- "${message}" "${TEST_ROOT}/out" >/dev/null ||
        fail "${name}: missing '${message}' in: $(cat "${TEST_ROOT}/out")"
    if [[ "${installer_runs}" == "no" && -e "${INSTALL_ARGS}" ]]; then
        fail "${name}: installer ran"
    fi
}

cat >"${TEST_ROOT}/good.sh" <<'EOF'
printf '%s\n' "$#:$*" >"$INSTALL_ARGS"
printf '#!/bin/bash\n' >"$INSTALL_BIN/rad"
chmod +x "$INSTALL_BIN/rad"
EOF
cat >"${TEST_ROOT}/no-rad.sh" <<'EOF'
printf '%s\n' "$#:$*" >"$INSTALL_ARGS"
EOF
: >"${TEST_ROOT}/empty.sh"

expect_failure "missing installer" "file://${TEST_ROOT}/missing.sh" \
    "could not download the Radius installer" no
expect_failure "empty installer" "file://${TEST_ROOT}/empty.sh" \
    "Radius installer from file://${TEST_ROOT}/empty.sh is empty" no
expect_failure "no rad" "file://${TEST_ROOT}/no-rad.sh" \
    "rad is not on PATH" yes

run_install "file://${TEST_ROOT}/good.sh" edge ||
    fail "versioned install: $(cat "${TEST_ROOT}/out")"
[[ "$(cat "${INSTALL_ARGS}")" == "1:edge" ]] ||
    fail "versioned install: args $(cat "${INSTALL_ARGS}")"

run_install "file://${TEST_ROOT}/good.sh" ||
    fail "default install: $(cat "${TEST_ROOT}/out")"
[[ "$(cat "${INSTALL_ARGS}")" == "0:" ]] ||
    fail "default install: args $(cat "${INSTALL_ARGS}")"

echo "Radius CLI install tests passed"
