#!/bin/bash

# ------------------------------------------------------------
# Copyright 2025 The Radius Authors.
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
# Deploy a Recipe Pack using Bicep template
#
# Usage: ./deploy-recipe-pack.sh <bicep-file> [resource-group]
# Example: ./deploy-recipe-pack.sh recipe-pack.bicep
# =============================================================================

set -euo pipefail

BICEP_FILE="${1:-}"
RESOURCE_GROUP="${2:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$SCRIPT_DIR/lib-recipe-packs.sh"

echo "Creating bicepconfig.json with published extensions..."
# Ensure bicepconfig.json has the base extensions and all published resource-type extensions.
# update-bicepconfig.sh migrates legacy base references, enables OCI support, and merges
# in any *-extension.tgz files while preserving other configuration.
"$SCRIPT_DIR/update-bicepconfig.sh"

if [[ -z "$BICEP_FILE" ]]; then
    echo "Error: Bicep file is required"
    echo "Usage: $0 <bicep-file> [resource-group]"
    exit 1
fi

if [[ ! -f "$BICEP_FILE" ]]; then
    echo "Error: Bicep file not found: $BICEP_FILE"
    exit 1
fi

echo "==> Recipe Pack Bicep file content:"
cat "$BICEP_FILE"

DEPLOY_ARGS=("deploy" "$BICEP_FILE")
# Generated ACA packs require the run's environment ID. Other required
# parameters are left to the caller; CI fixture values must not leak here.
if rtc_recipe_pack_required_params "$BICEP_FILE" | grep -Fxq acaEnvironmentId; then
    aca_environment_id="$(rtc_recipe_pack_param_value acaEnvironmentId)"
    DEPLOY_ARGS+=(--parameters "acaEnvironmentId=${aca_environment_id}")
fi

if [[ -n "$RESOURCE_GROUP" ]]; then
    DEPLOY_ARGS+=("--group" "$RESOURCE_GROUP")
fi

#workaround until we allow recipe packs to be deployed without an environment
DEPLOY_ARGS+=("-e" "/planes/radius/local/resourcegroups/default/providers/Radius.Core/environments/default")

echo "==> Running: rad ${DEPLOY_ARGS[*]}"
rad "${DEPLOY_ARGS[@]}"

echo "==> Recipe pack deployed successfully"



