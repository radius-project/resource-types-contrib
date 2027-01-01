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

# =============================================================================
# Deploys one Resource Type's test/app.bicep against an environment whose
# active checked-in Recipe Pack contains the Resource Type.
#
# The script does not register or unregister an individual recipe. The active
# pack must resolve the Resource Type.
#
# Usage: ./test-recipe-pack-entry.sh <resource-type-dir> <workspace-name> <environment-name> [test-mode] [recipe-kind]
# Example: ./test-recipe-pack-entry.sh Data/mySqlDatabases default default connection-only
# =============================================================================

set -euo pipefail

RESOURCE_TYPE_PATH="${1:-}"
WORKSPACE_NAME="${2:-}"
ENVIRONMENT_NAME="${3:-}"
TEST_MODE="${4:-connection-only}"
RECIPE_KIND="${5:-${RTC_RECIPE_PACK_TEST_KIND:-bicep}}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib-recipe-test.sh
source "$SCRIPT_DIR/lib-recipe-test.sh"

if [[ -z "$RESOURCE_TYPE_PATH" || -z "$WORKSPACE_NAME" || -z "$ENVIRONMENT_NAME" ]]; then
    echo "Usage: $0 <resource-type-dir> <workspace-name> <environment-name> [test-mode] [recipe-kind]" >&2
    echo "Example: $0 Data/mySqlDatabases default default connection-only" >&2
    exit 1
fi

if [[ ! -d "$RESOURCE_TYPE_PATH" ]]; then
    echo "Error: Resource Type directory not found: $RESOURCE_TYPE_PATH" >&2
    exit 1
fi

RESOURCE_TYPE_PATH="$(realpath --relative-to="$(pwd)" "$RESOURCE_TYPE_PATH" 2>/dev/null || echo "$RESOURCE_TYPE_PATH")"
RESOURCE_TYPE_PATH="${RESOURCE_TYPE_PATH#./}"

if [[ "$RESOURCE_TYPE_PATH" == Data/sqlServerDatabases && "${RTC_TEST_PLATFORM:-}" == kubernetes ]]; then
    # shellcheck source=.github/scripts/lib-sqlserver-eula.sh
    source "$SCRIPT_DIR/lib-sqlserver-eula.sh"
    SQLSERVER_EULA="$(rtc_read_sqlserver_eula)"
    [[ "$SQLSERVER_EULA" == Y ]] || exit 77
fi

if [[ "$TEST_MODE" == verify-kubernetes-credentials ]]; then
    if [[ "${RTC_TEST_PLATFORM:-}" != kubernetes ||
          ( "$RESOURCE_TYPE_PATH" != Data/mongoDatabases && "$RESOURCE_TYPE_PATH" != Storage/objectStorage ) ]]; then
        echo "Error: Kubernetes credential tests require a supported Kubernetes Recipe Pack entry." >&2
        exit 1
    fi
    helper="$RESOURCE_TYPE_PATH/test/test-kubernetes.sh"
    if [[ ! -f "$helper" ]]; then
        echo "Error: Kubernetes credential test helper not found: $helper" >&2
        exit 1
    fi
    exec bash "$helper" "$WORKSPACE_NAME" "$ENVIRONMENT_NAME"
fi

TEST_FILE="$RESOURCE_TYPE_PATH/test/app.bicep"
if [[ "$RESOURCE_TYPE_PATH" == "Data/postgreSqlDatabases" &&
    -n "${RTC_POSTGRES_TEST_HARNESS+x}" ]]; then
    if [[ -z "${RTC_POSTGRES_TEST_HARNESS:-}" || ! -f "$RTC_POSTGRES_TEST_HARNESS" ]]; then
        echo "Error: PostgreSQL test harness is missing or invalid." >&2
        exit 1
    fi
    TEST_FILE="$RTC_POSTGRES_TEST_HARNESS"
fi
if [[ ! -f "$TEST_FILE" ]]; then
    echo "==> No test file found at $TEST_FILE, skipping deployment test"
    exit 0
fi

CATEGORY=$(basename "$(dirname "$RESOURCE_TYPE_PATH")")
RESOURCE_NAME=$(basename "$RESOURCE_TYPE_PATH")
RESOURCE_TYPE="Radius.$CATEGORY/$RESOURCE_NAME"

echo "==> Testing Recipe Pack entry for $RESOURCE_TYPE"
echo "==> Workspace: $WORKSPACE_NAME"
echo "==> Environment: $ENVIRONMENT_NAME"

rtc_ensure_workspace_context "$WORKSPACE_NAME"
if ! RESOLVED=$(rtc_resolve_environment_path "$ENVIRONMENT_NAME" "$WORKSPACE_NAME"); then
    exit 1
fi
IFS=$'\t' read -r ENVIRONMENT_PATH KUBERNETES_NAMESPACE <<<"$RESOLVED"
echo "==> Environment path: $ENVIRONMENT_PATH"

if [[ -n "${AZURE_RESOURCE_GROUP:-}" ]]; then
    export RTC_AZURE_LOCK_GUARD=1
fi

if [[ "$RESOURCE_TYPE" == "Radius.Data/mongoDatabases" && "$TEST_MODE" == "verify-mongodb-credentials" ]]; then
    if [[ ! -f "$RESOURCE_TYPE_PATH/test/test-kubernetes.sh" ]]; then
        echo "Error: MongoDB credential lifecycle is not available; merge the matching Recipe test sources first." >&2
        exit 1
    fi
    exec bash "$RESOURCE_TYPE_PATH/test/test-kubernetes.sh" \
        "$WORKSPACE_NAME" "$ENVIRONMENT_NAME" "$RECIPE_KIND"
elif [[ "$RESOURCE_TYPE" == "Radius.Data/postgreSqlDatabases" && "$TEST_MODE" == "verify-postgresql-transport" ]]; then
    if [[ ! -f "$RESOURCE_TYPE_PATH/test/test-kubernetes.sh" ]]; then
        echo "Error: Requested PostgreSQL transport lifecycle is not available in these pinned sources." >&2
        exit 1
    fi
    exec "$RESOURCE_TYPE_PATH/test/test-kubernetes.sh" \
        "$WORKSPACE_NAME" "$ENVIRONMENT_NAME" "$RECIPE_KIND"
elif [[ "$RESOURCE_TYPE" == "Radius.Storage/objectStorage" && "${RTC_TEST_PLATFORM:-}" == kubernetes ]]; then
    exec bash "$RESOURCE_TYPE_PATH/test/test-kubernetes.sh" "$WORKSPACE_NAME" "$ENVIRONMENT_NAME" \
        "$RECIPE_KIND"
elif [[ "$RESOURCE_TYPE" == "Radius.Data/mySqlDatabases" && "$TEST_MODE" == "verify-transport" ]]; then
    for tls_policy in required optional; do
        echo "==> Testing MySQL transport policy: $tls_policy"
        rtc_deploy_and_assert_test_app "$TEST_FILE" "$RESOURCE_TYPE" "recipepacktest-$tls_policy" \
            "$ENVIRONMENT_PATH" "$WORKSPACE_NAME" "$KUBERNETES_NAMESPACE" \
            --parameters "tls=$tls_policy" --parameters "@$RESOURCE_TYPE_PATH/test/verify-transport.parameters.json" || exit 1
    done
elif [[ "$RESOURCE_TYPE" == "Radius.Data/mySqlDatabases" && "$TEST_MODE" != "connection-only" ]]; then
    echo "Error: unsupported MySQL test mode '$TEST_MODE'. Use connection-only or verify-transport." >&2
    exit 1
elif [[ "$RESOURCE_TYPE" == "Radius.Data/postgreSqlDatabases" && "${RTC_TEST_PLATFORM:-}" == azure ]]; then
    rtc_test_azure_postgresql_app "$TEST_FILE" "$ENVIRONMENT_PATH" "$WORKSPACE_NAME" "$KUBERNETES_NAMESPACE" || exit 1
elif [[ "$RESOURCE_TYPE" == "Radius.Data/redisCaches" && "${RTC_TEST_PLATFORM:-}" == azure ]]; then
    rtc_deploy_and_assert_test_app "$TEST_FILE" "$RESOURCE_TYPE" "recipepacktest" \
        "$ENVIRONMENT_PATH" "$WORKSPACE_NAME" "$KUBERNETES_NAMESPACE" \
        --parameters cachePlatform=azure || exit 1
else
    rtc_deploy_and_assert_test_app "$TEST_FILE" "$RESOURCE_TYPE" "recipepacktest" \
        "$ENVIRONMENT_PATH" "$WORKSPACE_NAME" "$KUBERNETES_NAMESPACE" || exit 1
fi
echo "==> Test completed successfully"
