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

# Download the Radius installer to a file, run it, and check that `rad` is
# on PATH. A failed or empty download stops the script instead of piping
# nothing into bash and reporting success.
#
# Usage: install-radius-cli.sh [version]

set -euo pipefail

readonly RAD_VERSION="${1:-}"
readonly RAD_INSTALL_SCRIPT_URL="${RAD_INSTALL_SCRIPT_URL:-https://raw.githubusercontent.com/radius-project/radius/main/deploy/install.sh}"

INSTALLER=""
cleanup() {
    if [[ -n "${INSTALLER}" ]]; then
        rm -f "${INSTALLER}"
    fi
}
trap cleanup EXIT

INSTALLER="$(mktemp "${TMPDIR:-/tmp}/radius-install-XXXXXX.sh")"

if ! curl --fail --silent --show-error --location \
    --retry 3 --retry-delay 5 \
    --output "${INSTALLER}" "${RAD_INSTALL_SCRIPT_URL}"; then
    echo "Error: could not download the Radius installer from" \
        "${RAD_INSTALL_SCRIPT_URL}" >&2
    exit 1
fi

if [[ ! -s "${INSTALLER}" ]]; then
    echo "Error: the Radius installer from ${RAD_INSTALL_SCRIPT_URL}" \
        "is empty" >&2
    exit 1
fi

if [[ -n "${RAD_VERSION}" ]]; then
    /bin/bash "${INSTALLER}" "${RAD_VERSION}"
else
    /bin/bash "${INSTALLER}"
fi

if ! command -v rad >/dev/null; then
    echo "Error: the Radius installer finished, but rad is not on PATH" >&2
    exit 1
fi
