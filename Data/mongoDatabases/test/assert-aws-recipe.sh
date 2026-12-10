#!/bin/bash

# Checks the AWS MongoDB Recipe without an AWS account: its result has the
# same keys as the other mongoDatabases Recipes, its AWS resource names are
# stable and unique, and the aws-eks pack passes its parameters. Needs the
# Bicep CLI that the rad CLI installs.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
RECIPE_PATH="$TEST_DIR/../recipes/aws/bicep/aws-documentdb-mongo.bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"

# `extension aws` resolves through a bicepconfig.json next to the file, so
# compile a copy in a scratch directory.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mongo-aws-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
cp "$RECIPE_PATH" "$WORK_DIR/recipe.bicep"
cat >"$WORK_DIR/bicepconfig.json" <<'EOF'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "aws": "br:ghcr.io/radius-project/bicep-types-aws:edge",
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge"
  }
}
EOF
TEMPLATE=$("$BICEP" build --stdout "$WORK_DIR/recipe.bicep")

fail() {
    echo "AWS MongoDB Recipe: $1" >&2
    exit 1
}

# The same values and secret as the Kubernetes Recipe. The password is a
# secret only.
jq -e '
  .outputs.result.value |
  (has("resources") | not) and
  (.values | keys) == ["database", "endpoint"] and
  (.secrets | keys) == ["connectionString"]
' <<<"$TEMPLATE" >/dev/null ||
    fail "result must have values database and endpoint, and only the secret connectionString"

# Bicep compiles the outputs to ARM expressions, and `bicep snapshot` doesn't
# evaluate outputs, so check the expressions. The password, from the resource
# or else the Secret, and the database must be URI-encoded, and the options are
# the ones DocumentDB needs.
jq -e '
  .outputs.result.value |
  .values.endpoint == "[format(\u0027mongodb://{0}:{1}\u0027, reference(\u0027cluster\u0027).properties.Endpoint, variables(\u0027port\u0027))]" and
  (.secrets.connectionString | startswith("[format(\u0027mongodb://{0}:{1}@{2}:{3}/{4}?tls=true&replicaSet=rs0&readPreference=secondaryPreferred&retryWrites=false&authSource=admin\u0027, variables(\u0027username\u0027), uriComponent(if(variables(\u0027passwordFromResource\u0027), parameters(\u0027context\u0027).resource.properties.password, base64ToString(") and
    contains("reference(\u0027cluster\u0027).properties.Endpoint, variables(\u0027port\u0027), uriComponent(variables(\u0027database\u0027)))]"))
' <<<"$TEMPLATE" >/dev/null ||
    fail "endpoint or connectionString changed: check the format, URI encoding, and DocumentDB options"

# Prints the AWS resources a deploy would send for the sample inputs, keyed by
# resource type. The optional fourth argument is the resource's properties, as
# a Bicep object. A failed input check leaves no snapshot, so it returns 1.
aws_resources() {
    local cluster="$1" namespace="$2" resource_id="$3" properties="${4:-}"
    [[ -n "$properties" ]] || properties="{}"
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.bicep'
param context = {
  application: null
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  resource: {
    id: '$resource_id'
    name: 'db'
    type: 'Radius.Data/mongoDatabases'
    properties: $properties
  }
}
param eksClusterName = '$cluster'
param subnetIds = ' subnet-0abc, subnet-0def,'
EOF
    rm -f "$WORK_DIR/recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite >/dev/null || return 1
    jq -c '.predictedResources | map({key: (.type | sub("@.*$"; "")), value: .properties}) | from_entries' \
        "$WORK_DIR/recipe.snapshot.json"
}

# Prints the cluster name after checking that the subnet group and the
# instance have it and that the cluster and instance use the subnet group and
# cluster.
aws_name() {
    local resources name
    resources="$(aws_resources "$@")" || return 1
    name="$(jq -r '."AWS.DocDB/DBCluster".properties.DBClusterIdentifier' <<<"$resources")" || return 1
    jq -e --arg name "$name" '
      (."AWS.DocDB/DBSubnetGroup" | .alias == $name and .properties.DBSubnetGroupName == $name) and
      (."AWS.DocDB/DBCluster" | .alias == $name and .properties.DBSubnetGroupName == $name) and
      (."AWS.DocDB/DBInstance" | .alias == $name and .properties.DBInstanceIdentifier == $name and .properties.DBClusterIdentifier == $name)
    ' <<<"$resources" >/dev/null ||
        { echo "AWS MongoDB Recipe must name the subnet group, cluster, and instance $name, and link them" >&2; return 1; }
    echo "$name"
}

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Data/mongoDatabases/db
resources="$(aws_resources cluster-a ns-a "$ID")"
name="$(aws_name cluster-a ns-a "$ID")"

# A different name makes the next deploy create a new cluster and leave the
# old one, so existing names must not change.
[[ "$name" == mongo-3gyrheclgoe4k ]] ||
    fail "names changed to $name, which would replace existing databases"

# Radius resource IDs repeat across installations, so names must also hash the
# cluster and the Environment's Kubernetes namespace. Cluster names and
# namespaces can contain `-`, so moving one across the boundary must change
# the name too.
for args in "cluster-b ns-a $ID" "cluster-a ns-b $ID" "cluster-a ns-a ${ID}2" "cluster a-ns-a $ID" "cluster-a-ns a $ID"; do
    # shellcheck disable=SC2086
    other="$(aws_name $args)"
    [[ "$other" != "$name" ]] || fail "names must hash the cluster, namespace, and resource ID: $args also gives $name"
done

# The settings the README describes. The subnet list is
# trimmed, and the cluster gets the EKS cluster security group.
jq -e --arg id "$ID" '
  (."AWS.DocDB/DBSubnetGroup".properties.SubnetIds == ["subnet-0abc", "subnet-0def"]) and
  (."AWS.DocDB/DBCluster".properties | (has("EngineVersion") | not) and .Port == 27017 and .MasterUsername == "radius" and
    .StorageEncrypted == true and .DeletionProtection == false and .CopyTagsToSnapshot == true and
    .BackupRetentionPeriod == 1 and .VpcSecurityGroupIds == ["[reference(\u0027eksCluster\u0027).properties.ClusterSecurityGroupId]"]) and
  (."AWS.DocDB/DBInstance".properties.DBInstanceClass == "db.t3.medium") and
  ([.[].properties.Tags[] | select(.Key == "radapp.io/resource") | .Value] == [$id, $id, $id])
' <<<"$resources" >/dev/null ||
    fail "the subnet group, cluster, or instance settings changed"

# The password property goes to DocumentDB as it is, and the check runs on it
# instead of the Secret: an invalid property fails before any AWS resource.
password_resources="$(aws_resources cluster-a ns-a "$ID" "{ password: 'Passw0rd!#%&*~' }")" ||
    fail "a valid password property must pass the input check"
jq -e '
  (."AWS.DocDB/DBSubnetGroup".properties.DBSubnetGroupDescription == "Radius MongoDB db") and
  (."AWS.DocDB/DBCluster".properties.MasterUserPassword == "Passw0rd!#%&*~")
' <<<"$password_resources" >/dev/null ||
    fail "the password property must be the DocumentDB administrator password"
for password in "''" "'Passw0r'" "'Passw0rd@123'"; do
    if aws_resources cluster-a ns-a "$ID" "{ password: $password }" >/dev/null 2>&1; then
        fail "the input check must reject the password property $password"
    fi
done

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Data/mongoDatabases" "$TEMPLATE"

echo "AWS MongoDB Recipe result, names, and pack parameter test passed"
