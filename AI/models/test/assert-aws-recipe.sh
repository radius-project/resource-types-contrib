#!/bin/bash

set -euo pipefail

# CI deploys no AWS Recipes, so evaluate the Amazon Bedrock Recipe with `bicep
# snapshot` and check what a deploy would return.
TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/models-aws-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$TEST_DIR/../recipes/aws/bicep/aws-bedrock-models.bicep" "$WORK_DIR/recipe.bicep"
TEMPLATE=$("$BICEP" build --stdout "$WORK_DIR/recipe.bicep")

fail() {
    echo "$1" >&2
    exit 1
}

# Prints the Recipe's result for a model ID, or fails with Bicep's error.
result() {
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.bicep'
param context = {
  application: null
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test' }
  aws: { account: '123456789012', region: 'us-west-2' }
  runtime: { kubernetes: { namespace: 'ns' } }
  resource: {
    id: '/planes/radius/local/resourceGroups/test/providers/Radius.AI/models/model'
    name: 'model'
    properties: { model: 'gpt-5-mini', modelVersion: '2025-08-07' }
  }
}
param bedrockModelId = '$1'
EOF
    rm -f "$WORK_DIR/recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite >"$WORK_DIR/snapshot.log" 2>&1 || return 1
    jq -e '.predictedResources == []' "$WORK_DIR/recipe.snapshot.json" >/dev/null ||
        { echo "The Bedrock Recipe must create no resources" >&2; return 1; }
    jq -c '.outputs.result' "$WORK_DIR/recipe.snapshot.json"
}

INVOKE='["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]'
PROFILE_PREFIX='arn:aws:bedrock:us-west-2:123456789012:inference-profile'

# Apps call Bedrock with their IAM role, so the Recipe returns no key. model
# replaces the developer's value, which isn't a Bedrock ID by default.
check_result() {
    local id="$1" statements="$2" out
    out="$(result "$id")" || fail "The Bedrock Recipe failed for $id: $(cat "$WORK_DIR/snapshot.log")"
    jq -e --arg id "$id" --argjson statements "$statements" '
      (has("secrets") | not) and
      (.values | keys | sort) == ["awsIamPolicy", "endpoint", "model", "region"] and
      .values.model == $id and
      .values.endpoint == "https://bedrock-runtime.us-west-2.amazonaws.com" and
      .values.region == "us-west-2" and
      (.values.awsIamPolicy | type == "string") and
      (.values.awsIamPolicy | fromjson | .Version == "2012-10-17" and .Statement == $statements)
    ' <<<"$out" >/dev/null || fail "The Bedrock Recipe returned the wrong values for $id: $out"
}

# A foundation model in the Environment's Region.
check_result amazon.nova-micro-v1:0 "[
  {\"Effect\": \"Allow\", \"Action\": $INVOKE, \"Resource\": \"arn:aws:bedrock:us-west-2::foundation-model/amazon.nova-micro-v1:0\"}
]"

# Through an inference profile, the model may be called in other Regions,
# but only through that profile. A global profile's model ARN has no Region.
for id in global.amazon.nova-2-lite-v1:0 us.anthropic.claude-haiku-4-5-20251001-v1:0 us-gov.amazon.nova-lite-v1:0; do
    check_result "$id" "[
      {\"Effect\": \"Allow\", \"Action\": $INVOKE, \"Resource\": \"$PROFILE_PREFIX/$id\"},
      {\"Effect\": \"Allow\", \"Action\": $INVOKE, \"Resource\": \"arn:aws:bedrock:*::foundation-model/${id#*.}\",
       \"Condition\": {\"StringEquals\": {\"bedrock:InferenceProfileArn\": \"$PROFILE_PREFIX/$id\"}}}
    ]"
done

# A wildcard or an ARN would widen the grant beyond one model, so the Recipe
# rejects anything that isn't a model or profile ID.
for id in '' 'amazon.*' 'amazon.nova?' 'arn:aws:bedrock:us-west-2::foundation-model/amazon.nova-micro-v1:0' 'amazon nova'; do
    if result "$id" >/dev/null 2>&1; then
        fail "The Bedrock Recipe must reject the model ID '$id'"
    fi
    grep -q 'Set modelsBedrockModelId on the aws-eks Recipe Pack' "$WORK_DIR/snapshot.log" ||
        fail "The Bedrock Recipe must say how to fix the model ID '$id': $(cat "$WORK_DIR/snapshot.log")"
done

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.AI/models" "$TEMPLATE"

# Prints the bedrockModelId that the pack passes to the Recipe for an
# optional modelsBedrockModelId value.
cp "$PACK_PATH" "$WORK_DIR/pack.bicep"
cat >"$WORK_DIR/bicepconfig.json" <<'JSON'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge"
  }
}
JSON
pack_model_id() {
    local params param value
    params="$(jq -r '.parameters | to_entries[] | select(.value | has("defaultValue") | not) | .key' <<<"$PACK_TEMPLATE")" || return 1
    echo "using './pack.bicep'" >"$WORK_DIR/pack.bicepparam"
    while IFS= read -r param; do
        [[ -z "$param" ]] && continue
        value="$(rtc_recipe_pack_param_value "$param")" || return 1
        echo "param $param = '$value'" >>"$WORK_DIR/pack.bicepparam"
    done <<<"$params"
    [[ -z "${1:-}" ]] || echo "param modelsBedrockModelId = '$1'" >>"$WORK_DIR/pack.bicepparam"
    rm -f "$WORK_DIR/pack.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/pack.bicepparam" --mode Overwrite >/dev/null 2>&1 || return 1
    jq -r '[.predictedResources[] | select(.type | startswith("Radius.Core/recipePacks@"))
      | .properties.properties.recipes."Radius.AI/models".parameters.bedrockModelId] | .[0]' \
        "$WORK_DIR/pack.snapshot.json"
}

# Existing pack deployments set no value and get a model that any commercial
# Region can call without a Marketplace subscription.
id="$(pack_model_id)" || fail "The aws-eks pack failed to evaluate"
[[ "$id" == global.amazon.nova-2-lite-v1:0 ]] ||
    fail "The aws-eks pack must pass global.amazon.nova-2-lite-v1:0 to the Bedrock Recipe by default, not $id"
id="$(pack_model_id eu.amazon.nova-micro-v1:0)" || fail "The aws-eks pack failed to evaluate"
[[ "$id" == eu.amazon.nova-micro-v1:0 ]] ||
    fail "The aws-eks pack must pass modelsBedrockModelId to the Bedrock Recipe as bedrockModelId, not $id"

echo "AWS Bedrock models Recipe and pack parameter contract test passed"
