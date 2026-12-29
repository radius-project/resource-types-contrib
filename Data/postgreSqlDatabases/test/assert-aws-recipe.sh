#!/bin/bash

# Checks what the AWS PostgreSQL Recipe compiles to, without an AWS account:
# its result, the AWS resources it sends for sample inputs, the input checks
# that fail before any AWS resource, and the aws-eks pack entry. Needs the
# Bicep CLI that the rad CLI installs.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
RECIPE=Data/postgreSqlDatabases/recipes/aws/bicep/aws-rds-postgresql.bicep
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"
CHECK_FAILED="Invalid Radius.Data/postgreSqlDatabases properties for Amazon RDS for PostgreSQL"

fail() {
    echo "AWS PostgreSQL Recipe: $*" >&2
    exit 1
}

# Prints a Bicep string literal for $1.
bicep_string() {
    jq -rn --arg value "$1" --arg q "'" '$q + ($value | gsub("\\\\"; "\\\\") | gsub($q; "\\" + $q) | gsub("\\$\\{"; "\\${")) + $q'
}

# shellcheck source=.github/scripts/lib-rds-ca-test.sh
source "$REPO_ROOT/.github/scripts/lib-rds-ca-test.sh"

# `extension aws` resolves through a bicepconfig.json next to the file or in a
# parent directory, so compile a copy in a scratch directory.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/postgresql-aws-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
RECIPE_COPY="$(rtc_stage_data_recipe "$REPO_ROOT" "$RECIPE" "$WORK_DIR")"
cp "$PACK_PATH" "$WORK_DIR/pack.bicep"
cat >"$WORK_DIR/bicepconfig.json" <<'EOF'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "aws": "br:ghcr.io/radius-project/bicep-types-aws:edge",
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge"
  }
}
EOF
TEMPLATE=$("$BICEP" build --stdout "$RECIPE_COPY")
# bicep snapshot evaluates resources, not outputs, so evaluate the compiled
# template with one more resource whose properties are the Recipe result.
jq --argjson result "$(jq '.outputs.result.value' <<<"$TEMPLATE")" '
  .resources.resultProbe = (.resources.instance | .properties = {alias: "result", properties: $result} | del(.dependsOn))
' <<<"$TEMPLATE" >"$WORK_DIR/recipe.json"

# Same connection values as the Kubernetes and Azure Recipes, and no
# credentials or SQL. No resources: the CA Secret has no owner.
jq -e '
  .outputs.result.value |
  (has("secrets") | not) and
  (has("resources") | not) and
  (.values | keys | sort) == ["database", "host", "port"] and
  ([.. | objects | keys[]] | index("username") == null) and
  ([.. | objects | keys[]] | index("password") == null) and
  ([.. | objects | keys[]] | index("initSql") == null)
' <<<"$TEMPLATE" >/dev/null || fail "the result must have only host, port, and database values"

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Data/postgreSqlDatabases/db

# The Environment's AWS Region and the resource name. Set them before a call
# to test other values.
REGION=us-east-2
RESOURCE_NAME=db

# Evaluates the Recipe and prints the AWS resources that a deploy would send,
# keyed by resource type, or the error when the Recipe fails. Arguments: the
# cluster, the namespace, the resource ID, the Bicep text of the resource
# properties, and optionally allocatedStorage. Returns 1 when the Recipe
# fails.
snapshot() {
    local cluster="$1" namespace="$2" resource_id="$3" properties="$4" storage="${5:-}" output
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.json'
param context = {
  application: null
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test', name: 'test' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  aws: { region: '$REGION' }
  resource: {
    id: '$resource_id'
    name: '$RESOURCE_NAME'
    properties: $properties
  }
}
param eksClusterName = '$cluster'
param subnetIds = 'subnet-0abc,subnet-0def'
EOF
    [[ -z "$storage" ]] || echo "param allocatedStorage = $storage" >>"$WORK_DIR/recipe.bicepparam"
    rm -f "$WORK_DIR/recipe.snapshot.json"
    # bicep snapshot prints a failed template function and still exits 0.
    output="$("$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite 2>&1)" || true
    if [[ ! -f "$WORK_DIR/recipe.snapshot.json" ]]; then
        echo "$output"
        return 1
    fi
    jq -c '.predictedResources | map({key: (if .properties.alias == "result" then "result" else .type | sub("@.*$"; "") end), value: .properties}) | from_entries' \
        "$WORK_DIR/recipe.snapshot.json"
}

VALID="{ username: 'admin1', password: 'Passw0rd123' }"

resources() {
    snapshot cluster-a ns-a "$ID" "$1" "${2:-}" || fail "valid properties $1 failed: $(snapshot cluster-a ns-a "$ID" "$1" "${2:-}")"
}

# Prints the DB instance name after checking that the subnet group and the
# parameter group are named after it, and that the DB instance uses both.
db_name() {
    local out name
    out="$(snapshot "$1" "$2" "$3" "$VALID")" || fail "valid properties failed: $out"
    name="$(jq -r '."AWS.RDS/DBInstance".properties.DBInstanceIdentifier' <<<"$out")"
    jq -e --arg name "$name" --arg pg "$name-16" '
      (."AWS.RDS/DBInstance" | .alias == $name and .properties.DBSubnetGroupName == $name and .properties.DBParameterGroupName == $pg) and
      (."AWS.RDS/DBSubnetGroup" | .alias == $name and .properties.DBSubnetGroupName == $name) and
      (."AWS.RDS/DBParameterGroup" | .alias == $pg and .properties.DBParameterGroupName == $pg and .properties.Family == "postgres16")
    ' <<<"$out" >/dev/null ||
        fail "must name the subnet group $name and the parameter group $name-16 in family postgres16, and the DB instance must use both"
    echo "$name"
}

name="$(db_name cluster-a ns-a "$ID")"
# A different name makes the next deploy create a new DB instance and leave
# the old one, so existing names must not change.
[[ "$name" == postgresql-ixeagoj4iokim ]] ||
    fail "names changed to $name, which would replace existing databases"

# Radius resource IDs repeat across installations, so names must also hash the
# cluster and the Environment's Kubernetes namespace. Cluster names and
# namespaces can contain `-`, so moving one across the boundary must change
# the name too.
for args in "cluster-b ns-a $ID" "cluster-a ns-b $ID" "cluster-a ns-a ${ID}2" "cluster a-ns-a $ID" "cluster-a-ns a $ID"; do
    # shellcheck disable=SC2086
    other="$(db_name $args)"
    [[ "$other" != "$name" ]] || fail "names must hash the cluster, namespace, and resource ID: $args also gives $name"
done

# The DB instance settings that keep the database private, encrypted, and
# traceable, with the same defaults as the other platforms.
out="$(resources "$VALID")"
jq -e '
  ."AWS.RDS/DBInstance".properties |
  .Engine == "postgres" and .EngineVersion == "16" and .DBInstanceClass == "db.t3.micro" and
  .DBName == "postgres_db" and .MasterUsername == "admin1" and .Port == "5432" and
  .AllocatedStorage == "20" and .StorageType == "gp3" and .StorageEncrypted == true and
  .PubliclyAccessible == false and .MultiAZ == false and .DeletionProtection == false and
  .CopyTagsToSnapshot == true and (.VPCSecurityGroups | length) == 1 and
  ([.Tags[].Key] | sort) == ["radapp.io/application", "radapp.io/environment", "radapp.io/resource"]
' <<<"$out" >/dev/null || fail "unexpected DB instance properties: $(jq -c '."AWS.RDS/DBInstance".properties | del(.MasterUserPassword)' <<<"$out")"
jq -e '."AWS.RDS/DBParameterGroup".properties.Parameters == {"rds.force_ssl": "1"}' <<<"$out" >/dev/null ||
    fail "tls must default to required, which sets rds.force_ssl to 1"
jq -e '."AWS.RDS/DBSubnetGroup".properties.SubnetIds == ["subnet-0abc", "subnet-0def"]' <<<"$out" >/dev/null ||
    fail "the subnet group must use subnetIds"
jq -e '
  .result.properties.values | .port == 5432 and .database == "postgres_db" and
  .host == "[reference(\u0027instance\u0027).properties.Endpoint.Address]"
' <<<"$out" >/dev/null || fail "the result must report the RDS endpoint, port 5432, and the database: $(jq -c .result <<<"$out")"

# The Amazon RDS CA Secret for the Environment's Region, in the app's
# namespace. It is created after the DB instance, so a deploy that fails
# earlier leaves no Secret. No resource owns it: the result doesn't list it.
rtc_check_rds_ca_secret "$REPO_ROOT" "$(jq -c '."core/Secret"' <<<"$out")" db-postgresql-rds-ca ns-a us-east-2 || fail "unexpected CA Secret"
rtc_check_rds_ca_result "$(jq -c '.result.properties' <<<"$out")" db-postgresql-rds-ca || fail "unexpected result"
# Two resources named db in different resource groups share the namespace and
# the Secret, with the same content, so deleting one leaves the other's mount.
team_a="$(snapshot cluster-a ns-a /planes/radius/local/resourceGroups/team-a/providers/Radius.Data/postgreSqlDatabases/db "$VALID")" || fail "team-a failed"
team_b="$(snapshot cluster-a ns-a /planes/radius/local/resourceGroups/team-b/providers/Radius.Data/postgreSqlDatabases/db "$VALID")" || fail "team-b failed"
[[ "$(jq -r '."AWS.RDS/DBInstance".properties.DBInstanceIdentifier' <<<"$team_a")" != "$(jq -r '."AWS.RDS/DBInstance".properties.DBInstanceIdentifier' <<<"$team_b")" ]] ||
    fail "resources in different resource groups must get different DB instances"
rtc_check_rds_ca_shared "$(jq -c '."core/Secret"' <<<"$team_a")" "$(jq -c '."core/Secret"' <<<"$team_b")" || fail "same-name resources must share the CA Secret"
jq -e '.resources.rdsCa.dependsOn == ["instance"]' <<<"$TEMPLATE" >/dev/null || fail "the CA Secret must depend on the DB instance"
out="$(REGION=eu-west-1 resources "$VALID")"
rtc_check_rds_ca_secret "$REPO_ROOT" "$(jq -c '."core/Secret"' <<<"$out")" db-postgresql-rds-ca ns-a eu-west-1 || fail "the CA Secret must follow the Region"

# The name is <base>-postgresql-rds-ca. Names that aren't lowercase or are
# longer than 43 characters get the DocumentDB credentials Secret's base: the
# first 29 characters in lowercase and a hash.
out="$(RESOURCE_NAME=MyDb resources "$VALID")"
jq -re '."core/Secret".metadata.name | test("^mydb-[a-z0-9]{13}-postgresql-rds-ca$")' <<<"$out" >/dev/null || fail "a mixed-case name must be lowercased and hashed"
long="$(printf 'a%.0s' {1..44})"
out="$(RESOURCE_NAME="$long" resources "$VALID")"
jq -re --arg prefix "${long:0:29}-" '."core/Secret".metadata.name | startswith($prefix) and endswith("-postgresql-rds-ca") and length == 61' <<<"$out" >/dev/null ||
    fail "a name longer than 43 characters must be shortened and hashed"
out="$(RESOURCE_NAME="${long:0:43}" resources "$VALID")"
jq -e --arg name "${long:0:43}-postgresql-rds-ca" '."core/Secret".metadata.name == $name' <<<"$out" >/dev/null || fail "a lowercase name of 43 characters must be kept"
# That is the longest CA Secret name of the four Recipes, because postgresql
# is the longest engine. A Secret name allows 253 characters, and at 61 it
# also fits a 63-character DNS label.
jq -e '."core/Secret".metadata.name | length == 61 and test("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$")' <<<"$out" >/dev/null ||
    fail "the longest CA Secret name must be a valid Kubernetes name of at most 63 characters"

# A Region without a bundle fails before any AWS resource. Without a Region,
# the Recipe leaves the error to the AWS resources.
if output="$(REGION=xx-unknown-1 snapshot cluster-a ns-a "$ID" "$VALID")"; then
    fail "a Region without a CA bundle must fail"
fi
grep -qF "This Recipe has no Amazon RDS CA bundle for AWS Region 'xx-unknown-1'" <<<"$output" || fail "unexpected error for an unknown Region: $output"
grep -qF "This deploy didn't create or change any AWS resources" <<<"$output" || fail "the Region error must say nothing changed: $output"
REGION='' resources "$VALID" | jq -e '."AWS.RDS/DBInstance" != null' >/dev/null || fail "without a Region, the Recipe must still send the AWS resources"

for size in S M L; do
    expected=db.m5.large
    [[ "$size" == S ]] && expected=db.t3.micro
    out="$(resources "{ username: 'admin1', password: 'Passw0rd123', size: '$size' }")"
    jq -e --arg class "$expected" '."AWS.RDS/DBInstance".properties.DBInstanceClass == $class' <<<"$out" >/dev/null ||
        fail "size $size must use $expected"
done

out="$(resources "{ username: 'admin1', password: 'Passw0rd123', database: 'appdb', tls: 'optional' }" 22)"
jq -e '
  ."AWS.RDS/DBParameterGroup".properties.Parameters == {"rds.force_ssl": "0"} and
  ."AWS.RDS/DBInstance".properties.DBName == "appdb" and
  ."AWS.RDS/DBInstance".properties.AllocatedStorage == "22"
' <<<"$out" >/dev/null || fail "tls optional must set rds.force_ssl to 0, and database and allocatedStorage must reach the DB instance"

# Server settings go to the parameter group as they are. tls owns
# rds.force_ssl and the server stays on 5432, in any case, as on Azure.
out="$(resources "{ username: 'admin1', password: 'Passw0rd123', tls: 'required', serverSettings: { log_min_duration_statement: '1000', 'RDS.Force_SSL': '0', Port: '6432', 'pg_trgm.similarity_threshold': '0.5' } }")"
jq -e '."AWS.RDS/DBParameterGroup".properties.Parameters == {"log_min_duration_statement": "1000", "pg_trgm.similarity_threshold": "0.5", "rds.force_ssl": "1"}' <<<"$out" >/dev/null ||
    fail "serverSettings must reach the parameter group, except rds.force_ssl and port: $(jq -c '."AWS.RDS/DBParameterGroup".properties.Parameters' <<<"$out")"

# Extensions need no AWS change: RDS allows the extensions it supports, and
# the application creates them, as on Azure.
out2="$(resources "{ username: 'admin1', password: 'Passw0rd123', extensions: ['pg_trgm', 'vector'] }")"
[[ "$(jq -S . <<<"$out2")" == "$(jq -S . <<<"$(resources "$VALID")")" ]] ||
    fail "extensions must not change the AWS resources"

# Invalid values fail before any AWS resource, in one error that lists every
# invalid value and never shows the password or the SQL.
expect_rejected() {
    local properties="$1" secret="$2" output message
    shift 2
    if output="$(snapshot cluster-a ns-a "$ID" "$properties")"; then
        fail "$properties must be rejected"
    fi
    for message in "$CHECK_FAILED" "This deploy didn't create or change any AWS resources" "$@"; do
        grep -qF -- "$message" <<<"$output" || fail "expected '$message' in: $output"
    done
    if [[ -n "$secret" ]] && grep -qF -- "$secret" <<<"$output"; then
        fail "the error contains a secret value: $output"
    fi
}

expect_rejected "{ database: 'app-db', username: 'rdsadmin', password: 'Passw0rd@123' }" 'Passw0rd@123' \
    "database 'app-db' must be 1 to 63 characters" \
    "username 'rdsadmin' is a reserved word" \
    "password must be 8 to 128 printable ASCII characters"

long="a$(printf 'b%.0s' {1..63})"
expect_rejected "{ database: '$long', username: '1admin', password: 'Passw0r' }" 'Passw0r' \
    "database '$long' must be 1 to 63 characters" \
    "username '1admin' must be 1 to 63 characters" \
    "password must be 8 to 128 printable ASCII characters"

expect_rejected "{ database: 'Select', username: 'User', password: 'Passw0rd 123' }" 'Passw0rd 123' \
    "database 'Select' is a reserved word" \
    "username 'User' is a reserved word" \
    "password must be 8 to 128 printable ASCII characters"

expect_rejected "{ database: '_appdb', username: 'app user', password: 'Passw0rd\"123' }" 'Passw0rd"123' \
    "database '_appdb' must be 1 to 63 characters, start with a letter, and contain only letters, digits, and underscores" \
    "username 'app user' must be 1 to 63 characters" \
    "password must be 8 to 128 printable ASCII characters"

# RDS accepts letters outside ASCII, and rejects other characters outside
# ASCII, such as €. Bicep can't tell them apart, so only ASCII characters are
# checked, and the rest go to RDS. Measured with CreateDBInstance; see the
# pull request for the request IDs.
out="$(resources "{ database: 'édb_数据库', username: 'αβγ_1', password: 'Passw0rd123' }")"
jq -e '."AWS.RDS/DBInstance".properties | .DBName == "édb_数据库" and .MasterUsername == "αβγ_1"' <<<"$out" >/dev/null ||
    fail "letters outside ASCII must reach RDS"
resources "{ database: 'app€', username: 'user€', password: 'Passw0rd123' }" >/dev/null
expect_rejected "{ database: 'é-db', username: 'é admin', password: 'Passw0rd123' }" '' \
    "database 'é-db' must be 1 to 63 characters" \
    "username 'é admin' must be 1 to 63 characters"

# RDS reserves admin and PostgreSQL keywords up to version 16, in any case,
# and role names that start with a lowercase pg_.
expect_rejected "{ database: 'Admin', username: 'pg_app', password: 'Passw0rd123' }" '' \
    "database 'Admin' is a reserved word" \
    "username 'pg_app' can't start with pg_"
expect_rejected "{ database: 'appdb', username: 'ADMIN', password: 'Passw0rd123' }" '' \
    "username 'ADMIN' is a reserved word"
# RDS accepts keywords added after its list, and pg_ in another case.
resources "{ database: 'json', username: 'Pg_App', password: 'Passw0rd123' }" >/dev/null
resources "{ database: 'pg_app', username: 'PG_App', password: 'Passw0rd123' }" >/dev/null

sql="CREATE TABLE secret_marker (id int);"
expect_rejected "{ username: 'admin1', password: 'Passw0rd123', initSql: '$sql' }" "secret_marker" \
    "initSql isn't supported on AWS"

# Empty or whitespace-only SQL runs nothing on the other platforms either.
resources "{ username: 'admin1', password: 'Passw0rd123', initSql: ' \n ' }" >/dev/null

# The longest values RDS accepts, and every password symbol it allows.
database="a$(printf 'b%.0s' {1..60})_9"
username="U$(printf 'x%.0s' {1..60})_9"
password="P'ss~!#\$%^&*()_+-={}[]|\\:;<>,.?\`$(printf 'a%.0s' {1..96})"
out="$(resources "{ database: '$database', username: '$username', password: $(bicep_string "$password") }")"
jq -e --arg d "$database" --arg u "$username" --arg p "$password" '."AWS.RDS/DBInstance".properties | .DBName == $d and .MasterUsername == $u and .MasterUserPassword == $p' \
    <<<"$out" >/dev/null || fail "the longest valid values must pass the checks"
(( ${#password} == 128 )) || fail "the test password must be 128 characters"

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe doesn't declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Data/postgreSqlDatabases" "$TEMPLATE"

# Prints the allocatedStorage that the pack passes to the PostgreSQL Recipe,
# as JSON, for an optional postgreSqlAllocatedStorage value.
pack_storage() {
    local param value
    echo "using './pack.bicep'" >"$WORK_DIR/pack.bicepparam"
    while IFS= read -r param; do
        [[ -z "$param" ]] && continue
        value="$(rtc_recipe_pack_param_value "$param")" || return 1
        echo "param $param = '$value'" >>"$WORK_DIR/pack.bicepparam"
    done < <(jq -r '.parameters | to_entries[] | select(.value | has("defaultValue") | not) | .key' <<<"$PACK_TEMPLATE")
    [[ -z "${1:-}" ]] || echo "param postgreSqlAllocatedStorage = $1" >>"$WORK_DIR/pack.bicepparam"
    rm -f "$WORK_DIR/pack.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/pack.bicepparam" --mode Overwrite >/dev/null 2>&1 || return 1
    [[ -f "$WORK_DIR/pack.snapshot.json" ]] || return 1
    jq -c '[.predictedResources[] | select(.type | startswith("Radius.Core/recipePacks@"))
      | .properties.properties.recipes."Radius.Data/postgreSqlDatabases".parameters.allocatedStorage] | .[0]' \
        "$WORK_DIR/pack.snapshot.json"
}

[[ "$(pack_storage)" == 20 ]] || fail "the aws-eks pack must pass allocatedStorage 20 by default"
[[ "$(pack_storage 22)" == 22 ]] || fail "the aws-eks pack must pass postgreSqlAllocatedStorage as allocatedStorage"
# The Recipe rejects less than 20 GiB on every deploy, so the pack must reject
# it when it is deployed.
if pack_storage 19 >/dev/null; then
    fail "the aws-eks pack must reject postgreSqlAllocatedStorage below 20"
fi

echo "AWS PostgreSQL Recipe contract test passed"
