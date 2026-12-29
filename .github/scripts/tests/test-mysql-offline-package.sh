#!/bin/bash

# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
# Unless required by applicable law or agreed to in writing, software distributed
# under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
# CONDITIONS OF ANY KIND, either express or implied. See the License for the
# specific language governing permissions and limitations under the License.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rtc-mysql-package-XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

module=Data/mySqlDatabases/recipes/kubernetes/terraform
mkdir -p "$TEST_ROOT/repo/$module" "$TEST_ROOT/repo/Data/mySqlDatabases/test" "$TEST_ROOT/bin"
cp "$REPO_ROOT/$module/"*.tf "$TEST_ROOT/repo/$module/"
cp -r "$REPO_ROOT/$module/tests" "$TEST_ROOT/repo/$module/tests"
cp "$REPO_ROOT/Data/mySqlDatabases/test/terraform-credentials.test.js" \
    "$TEST_ROOT/repo/Data/mySqlDatabases/test/"

# Validate first, then run the real archive builder with Kubernetes calls stubbed.
MYSQL_RUNTIME_TEST=0 node --test "$TEST_ROOT/repo/Data/mySqlDatabases/test/terraform-credentials.test.js"
[[ ! -e "$TEST_ROOT/repo/$module/.terraform" ]] || {
    echo "Error: Offline validation contaminated the published module." >&2
    exit 1
}

export MYSQL_PACKAGE_CAPTURE="$TEST_ROOT/mysql.zip"
cat >"$TEST_ROOT/bin/kubectl" <<'EOF'
#!/bin/bash
set -euo pipefail
if [[ "$*" == "get configmap "* ]]; then exit 1; fi
if [[ "$*" == "create configmap "* ]]; then
    for arg in "$@"; do
        if [[ "$arg" == --from-file=* ]]; then
            cp "${arg#*=*=}" "$MYSQL_PACKAGE_CAPTURE"
        fi
    done
fi
EOF
chmod +x "$TEST_ROOT/bin/kubectl"
(
    cd "$TEST_ROOT/repo"
    PATH="$TEST_ROOT/bin:$PATH" bash "$REPO_ROOT/.github/scripts/build-terraform-recipe.sh" "$module" >"$TEST_ROOT/build.log"
)
grep -q 'Recipe Published Successfully' "$TEST_ROOT/build.log"
python3 - "$MYSQL_PACKAGE_CAPTURE" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    names = archive.namelist()
    assert "main.tf" in names and "var.tf" in names, names
    assert not any(".terraform" in name.split("/") for name in names), names
    assert not any("terraform-provider-" in name for name in names), names
    assert sum(entry.file_size for entry in archive.infolist()) < 1024 * 1024
print("MySQL validate-then-build archive test passed (Kubernetes publication stubbed)")
PY
