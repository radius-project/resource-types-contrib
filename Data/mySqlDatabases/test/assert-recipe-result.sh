#!/bin/bash

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
RECIPE_PATH="$TEST_DIR/../recipes/kubernetes/bicep/kubernetes-mysql.bicep"
RESULT=$("$BICEP" build --stdout "$RECIPE_PATH" | jq '.outputs.result.value')

jq -e '
  (has("secrets") | not) and
  (.values | keys | sort) == ["database", "host", "port"] and
  (.resources | length) == 3 and
  any(.resources[]; contains("/providers/core/Secret/")) and
  any(.resources[]; contains("/providers/core/Service/")) and
  any(.resources[]; contains("/providers/apps/Deployment/")) and
  ([.. | objects | keys[]] | index("username") == null) and
  ([.. | objects | keys[]] | index("password") == null) and
  ([.. | objects | keys[]] | index("connectionString") == null)
' <<<"$RESULT" >/dev/null

echo "MySQL Recipe result contract test passed"

# The AWS Recipe uses `extension aws`, which Bicep resolves through a
# bicepconfig.json next to the file or in a parent directory, so compile a copy
# in a scratch directory.
AWS_RECIPE=Data/mySqlDatabases/recipes/aws/bicep/aws-rds-mysql.bicep
AWS_PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mysql-aws-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
# shellcheck source=.github/scripts/lib-rds-ca-test.sh
source "$REPO_ROOT/.github/scripts/lib-rds-ca-test.sh"
AWS_RECIPE_COPY="$(rtc_stage_data_recipe "$REPO_ROOT" "$AWS_RECIPE" "$WORK_DIR")"
cat >"$WORK_DIR/bicepconfig.json" <<'EOF'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "aws": "br:ghcr.io/radius-project/bicep-types-aws:edge",
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge"
  }
}
EOF
AWS_TEMPLATE=$("$BICEP" build --stdout "$AWS_RECIPE_COPY")
# bicep snapshot evaluates resources, not outputs, so evaluate the compiled
# template with one more resource whose properties are the Recipe result.
jq --argjson result "$(jq '.outputs.result.value' <<<"$AWS_TEMPLATE")" '
  .resources.resultProbe = (.resources.instance | .properties = {alias: "result", properties: $result} | del(.dependsOn))
' <<<"$AWS_TEMPLATE" >"$WORK_DIR/recipe.json"

# Same connection values as the Kubernetes Recipe, and no credentials. No
# resources: the CA Secret has no owner.
jq -e '
  .outputs.result.value |
  (has("secrets") | not) and
  (has("resources") | not) and
  (.values | keys | sort) == ["database", "host", "port"] and
  ([.. | objects | keys[]] | index("username") == null) and
  ([.. | objects | keys[]] | index("password") == null)
' <<<"$AWS_TEMPLATE" >/dev/null

# `bicep snapshot` needs a value for every required parameter, so give each
# one that the samples below don't set a placeholder that its decorators
# allow. Otherwise a new Recipe parameter would stop the snapshot before the
# pack check runs.
PLACEHOLDER_PARAMS="$(jq -r --arg q "'" '
  def bicep_literal:
    if type == "string" then
      $q + (gsub("\\\\"; "\\\\") | gsub($q; "\\" + $q) | gsub("\\$\\{"; "\\${")
        | gsub("\n"; "\\n") | gsub("\r"; "\\r") | gsub("\t"; "\\t")) + $q
    elif type == "object" then "{ " + (to_entries | map((.key | bicep_literal) + ": " + (.value | bicep_literal)) | join(", ")) + " }"
    elif type == "array" then "[" + (map(bicep_literal) | join(", ")) + "]"
    else tojson end;
  def unsupported: error("Add a sample value for the Recipe parameter \(.) to assert-recipe-result.sh");
  .parameters | del(.context, .eksClusterName, .subnetIds) | to_entries[]
  | select((.value | has("defaultValue") | not) and .value.nullable != true)
  | .key as $name | .value as $param | ($param.type // "" | ascii_downcase) as $type
  | if $type == "array" then
      # For an array, allowedValues lists the allowed elements.
      if ($param.minLength // 0) == 0 then []
      elif $param.allowedValues then [range($param.minLength) | $param.allowedValues[0]]
      else $name | unsupported end
    elif $param.allowedValues then $param.allowedValues[0]
    elif $type == "string" or $type == "securestring" then "x" * ([$param.minLength // 1, 1] | max)
    elif $type == "int" then $param.minValue // ([$param.maxValue // 1, 1] | min)
    elif $type == "bool" then false
    elif ($type == "object" or $type == "secureobject") and ($param | has("properties") or has("discriminator") | not) then {}
    else $name | unsupported
    end
  | "param \($name) = \(bicep_literal)"
' <<<"$AWS_TEMPLATE")"

# The Environment's AWS Region. Set it before a call to test another one.
REGION=us-east-2

# Check names by evaluating the Recipe for sample inputs, so the checks hold
# however the Bicep is written. Prints the resources that a deploy would
# send, keyed by resource type, and the Recipe result as "result". An
# optional fifth argument sets allocatedStorage.
aws_resources() {
    local cluster="$1" namespace="$2" resource_id="$3" version="$4" storage="${5:-}"
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.json'
param context = {
  application: null
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test', name: 'test' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  aws: { region: '$REGION' }
  resource: {
    id: '$resource_id'
    name: 'db'
    properties: { username: 'admin1', password: 'Passw0rd123', version: '$version' }
  }
}
param eksClusterName = '$cluster'
param subnetIds = 'subnet-0abc,subnet-0def'
$PLACEHOLDER_PARAMS
EOF
    [[ -z "$storage" ]] || echo "param allocatedStorage = $storage" >>"$WORK_DIR/recipe.bicepparam"
    # Command substitutions don't inherit set -e, so return on failure instead
    # of reading the previous sample's snapshot.
    rm -f "$WORK_DIR/recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite >/dev/null || return 1
    jq -c '.predictedResources | map({key: (if .properties.alias == "result" then "result" else .type | sub("@.*$"; "") end), value: .properties}) | from_entries' \
        "$WORK_DIR/recipe.snapshot.json"
}

# Prints the DB instance name after checking that the subnet group and the
# parameter group are named after it and that the DB instance uses both. The
# parameter group name ends with the version without the dot.
aws_name() {
    local resources name pg
    resources="$(aws_resources "$@")" || return 1
    name="$(jq -r '."AWS.RDS/DBInstance".properties.DBInstanceIdentifier' <<<"$resources")" || return 1
    pg="$name-${4//./}"
    if ! jq -e --arg name "$name" --arg pg "$pg" '
      (."AWS.RDS/DBInstance" | .alias == $name and .properties.DBSubnetGroupName == $name and .properties.DBParameterGroupName == $pg) and
      (."AWS.RDS/DBSubnetGroup" | .alias == $name and .properties.DBSubnetGroupName == $name) and
      (."AWS.RDS/DBParameterGroup" | .alias == $pg and .properties.DBParameterGroupName == $pg)
    ' <<<"$resources" >/dev/null; then
        echo "AWS MySQL Recipe must name the subnet group $name and the parameter group $pg, and the DB instance must use both" >&2
        return 1
    fi
    echo "$name"
}

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Data/mySqlDatabases/db
name="$(aws_name cluster-a ns-a "$ID" 8.4)"

# A different name makes the next deploy create a new DB instance and leave
# the old one, so existing names must not change.
[[ "$name" == mysql-7vm536dxwdw5m ]] ||
    { echo "AWS MySQL Recipe names changed to $name, which would replace existing databases" >&2; exit 1; }

# Radius resource IDs repeat across installations, so names must also hash the
# cluster and the Environment's Kubernetes namespace. Cluster names and
# namespaces can contain `-`, so moving one across the boundary must change
# the name too.
expect_other_name() {
    local other
    other="$(aws_name "$1" "$2" "$3" 8.4)"
    [[ "$other" != "$name" ]] ||
        { echo "AWS MySQL Recipe names must hash the cluster, namespace, and resource ID: $* also gives $name" >&2; exit 1; }
}
expect_other_name cluster-b ns-a "$ID"
expect_other_name cluster-a ns-b "$ID"
expect_other_name cluster-a ns-a "${ID}2"
expect_other_name cluster a-ns-a "$ID"
expect_other_name cluster-a-ns a "$ID"

# AWS can't change a parameter group's family, so only the parameter group
# name includes the version, which aws_name checks.
name_80="$(aws_name cluster-a ns-a "$ID" 8.0)"
[[ "$name_80" == "$name" ]] ||
    { echo "AWS MySQL Recipe DB instance names must not depend on the version" >&2; exit 1; }

# The Amazon RDS CA Secret for the Environment's Region, in the app's
# namespace. It is created after the DB instance, so a deploy that fails
# earlier leaves no Secret. No resource owns it: the result doesn't list it.
resources="$(aws_resources cluster-a ns-a "$ID" 8.4)" || exit 1
rtc_check_rds_ca_secret "$REPO_ROOT" "$(jq -c '."core/Secret"' <<<"$resources")" db-mysql-rds-ca ns-a us-east-2 || exit 1
rtc_check_rds_ca_result "$(jq -c '.result.properties' <<<"$resources")" db-mysql-rds-ca || exit 1
# Two resources named db in different resource groups share the namespace and
# the Secret, with the same content, so deleting one leaves the other's mount.
team_a="$(aws_resources cluster-a ns-a /planes/radius/local/resourceGroups/team-a/providers/Radius.Data/mySqlDatabases/db 8.4)" || exit 1
team_b="$(aws_resources cluster-a ns-a /planes/radius/local/resourceGroups/team-b/providers/Radius.Data/mySqlDatabases/db 8.4)" || exit 1
rtc_check_rds_ca_shared "$(jq -c '."core/Secret"' <<<"$team_a")" "$(jq -c '."core/Secret"' <<<"$team_b")" || exit 1
jq -e '.resources.rdsCa.dependsOn == ["instance"]' <<<"$AWS_TEMPLATE" >/dev/null ||
    { echo "AWS MySQL Recipe CA Secret must depend on the DB instance" >&2; exit 1; }
resources="$(REGION=ap-southeast-6 aws_resources cluster-a ns-a "$ID" 8.4)" || exit 1
rtc_check_rds_ca_secret "$REPO_ROOT" "$(jq -c '."core/Secret"' <<<"$resources")" db-mysql-rds-ca ns-a ap-southeast-6 || exit 1

# A Region without a bundle fails before any AWS resource. Without a Region,
# the Recipe leaves the error to the AWS resources.
if output="$(REGION=xx-unknown-1 aws_resources cluster-a ns-a "$ID" 8.4 2>&1)"; then
    echo "AWS MySQL Recipe must fail for a Region without a CA bundle" >&2
    exit 1
fi
grep -qF "This Recipe has no Amazon RDS CA bundle for AWS Region 'xx-unknown-1'" <<<"$output" ||
    { echo "AWS MySQL Recipe gave an unexpected error for an unknown Region: $output" >&2; exit 1; }
resources="$(REGION='' aws_resources cluster-a ns-a "$ID" 8.4)" || exit 1
jq -e '."AWS.RDS/DBInstance" != null' <<<"$resources" >/dev/null ||
    { echo "AWS MySQL Recipe must still send the AWS resources without a Region" >&2; exit 1; }

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
AWS_PACK_TEMPLATE=$(rtc_build_recipe_pack "$AWS_PACK_PATH")
rtc_check_recipe_pack_params "$AWS_PACK_TEMPLATE" "Radius.Data/mySqlDatabases" "$AWS_TEMPLATE"

# RDS can't shrink storage, so after storage grows outside Radius, operators
# set the pack's mySqlAllocatedStorage to the current size. Prints the
# allocatedStorage that the pack passes to the MySQL Recipe, as JSON, for an
# optional mySqlAllocatedStorage value.
cp "$AWS_PACK_PATH" "$WORK_DIR/pack.bicep"
pack_mysql_storage() {
    local params param value
    params="$(jq -r '.parameters | to_entries[] | select(.value | has("defaultValue") | not) | .key' <<<"$AWS_PACK_TEMPLATE")" || return 1
    echo "using './pack.bicep'" >"$WORK_DIR/pack.bicepparam"
    while IFS= read -r param; do
        [[ -z "$param" ]] && continue
        value="$(rtc_recipe_pack_param_value "$param")" || return 1
        echo "param $param = '$value'" >>"$WORK_DIR/pack.bicepparam"
    done <<<"$params"
    [[ -z "${1:-}" ]] || echo "param mySqlAllocatedStorage = $1" >>"$WORK_DIR/pack.bicepparam"
    rm -f "$WORK_DIR/pack.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/pack.bicepparam" --mode Overwrite >/dev/null || return 1
    jq -c '[.predictedResources[] | select(.type | startswith("Radius.Core/recipePacks@"))
      | .properties.properties.recipes."Radius.Data/mySqlDatabases".parameters.allocatedStorage] | .[0]' \
        "$WORK_DIR/pack.snapshot.json"
}

# Existing pack deployments set no value and must keep the Recipe's 20 GiB.
storage="$(pack_mysql_storage)" || exit 1
[[ "$storage" == 20 ]] ||
    { echo "The aws-eks pack must pass allocatedStorage 20 to the MySQL Recipe by default, not $storage" >&2; exit 1; }

storage="$(pack_mysql_storage 22)" || exit 1
[[ "$storage" == 22 ]] ||
    { echo "The aws-eks pack must pass mySqlAllocatedStorage to the MySQL Recipe as allocatedStorage, not $storage" >&2; exit 1; }
# The Recipe rejects less than 20 GiB on every MySQL deploy, so the pack must
# reject it when it is deployed.
if pack_mysql_storage 19 >/dev/null 2>&1; then
    echo "The aws-eks pack must reject mySqlAllocatedStorage below 20" >&2
    exit 1
fi
resources="$(aws_resources cluster-a ns-a "$ID" 8.4 "$storage")" || exit 1
jq -e '."AWS.RDS/DBInstance".properties.AllocatedStorage == "22"' <<<"$resources" >/dev/null ||
    { echo "AWS MySQL Recipe must send allocatedStorage as the DB instance AllocatedStorage" >&2; exit 1; }

echo "AWS MySQL Recipe result and pack parameter contract test passed"
