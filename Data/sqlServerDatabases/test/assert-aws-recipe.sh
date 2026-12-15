#!/bin/bash

# Checks what the AWS SQL Server Recipe compiles to, without an AWS account:
# its result, the AWS and Kubernetes resources it sends for sample inputs, the
# input checks that fail before any AWS resource, and the aws-eks pack entry.
# Needs the Bicep CLI that the rad CLI installs.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
RECIPE=Data/sqlServerDatabases/recipes/aws/bicep/aws-rds-sqlserver.bicep
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"
CHECK_FAILED="Invalid Radius.Data/sqlServerDatabases properties for Amazon RDS for SQL Server"

fail() {
    echo "AWS SQL Server Recipe: $*" >&2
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
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sqlserver-aws-recipe-XXXXXX")"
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

# Same connection values as the Azure Recipe, and no credentials.
jq -e '
  .outputs.result.value |
  (has("secrets") | not) and
  (.values | keys | sort) == ["database", "host", "port"] and
  ([.. | objects | keys[]] | index("username") == null) and
  ([.. | objects | keys[]] | index("password") == null)
' <<<"$TEMPLATE" >/dev/null || fail "the result must have only host, port, and database values"

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Data/sqlServerDatabases/db

# The Environment's AWS Region. Set it before a call to test another one.
REGION=us-east-2

# Evaluates the Recipe and prints the resources that a deploy would send,
# keyed by resource type, plus the CA Secret as "rdsCa" and the evaluated
# result as "result", or the error
# when the Recipe fails. Arguments: the cluster, the namespace, the resource
# ID, the Bicep text of the resource properties, and optionally
# allocatedStorage. Returns 1 when the Recipe fails.
snapshot() {
    local cluster="$1" namespace="$2" resource_id="$3" properties="$4" storage="${5:-}" output
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.json'
param context = {
  application: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/applications/app', name: 'app' }
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test', name: 'test' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  aws: { region: '$REGION' }
  resource: {
    id: '$resource_id'
    name: 'db'
    properties: $properties
  }
}
param eksClusterName = '$cluster'
param subnetIds = '["subnet-0abc", "subnet-0def"]'
EOF
    [[ -z "$storage" ]] || echo "param allocatedStorage = $storage" >>"$WORK_DIR/recipe.bicepparam"
    rm -f "$WORK_DIR/recipe.snapshot.json"
    # bicep snapshot prints a failed template function and still exits 0.
    output="$("$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite 2>&1)" || true
    if [[ ! -f "$WORK_DIR/recipe.snapshot.json" ]]; then
        echo "$output"
        return 1
    fi
    jq -c '.predictedResources | map({key: (
        if .properties.alias == "result" then "result"
        elif (.properties.metadata.name // "" | endswith("-rds-ca")) then "rdsCa"
        else .type | sub("@.*$"; "") end), value: .properties}) | from_entries' \
        "$WORK_DIR/recipe.snapshot.json"
}

VALID="{ database: 'appdb', username: 'admin1', password: 'Passw0rd123' }"

resources() {
    local out
    out="$(snapshot cluster-a ns-a "$ID" "$1" "${2:-}")" || fail "valid properties $1 failed: $out"
    echo "$out"
}

# Prints the DB instance name after checking that the subnet group and the
# parameter group are named after it, and that the DB instance uses both.
db_name() {
    local out name
    out="$(snapshot "$1" "$2" "$3" "$VALID")" || fail "valid properties failed: $out"
    name="$(jq -r '."AWS.RDS/DBInstance".properties.DBInstanceIdentifier' <<<"$out")"
    jq -e --arg name "$name" --arg pg "$name-1600" '
      (."AWS.RDS/DBInstance" | .alias == $name and .properties.DBSubnetGroupName == $name and .properties.DBParameterGroupName == $pg) and
      (."AWS.RDS/DBSubnetGroup" | .alias == $name and .properties.DBSubnetGroupName == $name) and
      (."AWS.RDS/DBParameterGroup" | .alias == $pg and .properties.DBParameterGroupName == $pg and .properties.Family == "sqlserver-ex-16.0")
    ' <<<"$out" >/dev/null ||
        fail "must name the subnet group $name and the parameter group $name-1600 in family sqlserver-ex-16.0, and the DB instance must use both"
    echo "$name"
}

name="$(db_name cluster-a ns-a "$ID")"
# A different name makes the next deploy create a new DB instance and leave
# the old one, so existing names must not change.
[[ "$name" == sqlserver-brqghi2eipwre ]] ||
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
# traceable. RDS for SQL Server rejects DBName.
out="$(resources "$VALID")"
jq -e '
  ."AWS.RDS/DBInstance".properties |
  .Engine == "sqlserver-ex" and .EngineVersion == "16.00" and .LicenseModel == "license-included" and
  .DBInstanceClass == "db.t3.micro" and (has("DBName") | not) and .MasterUsername == "admin1" and
  .Port == "1433" and .AllocatedStorage == "20" and .StorageType == "gp3" and .StorageEncrypted == true and
  .PubliclyAccessible == false and .MultiAZ == false and .DeletionProtection == false and
  .CopyTagsToSnapshot == true and (.VPCSecurityGroups | length) == 1 and
  ([.Tags[].Key] | sort) == ["radapp.io/application", "radapp.io/environment", "radapp.io/resource"]
' <<<"$out" >/dev/null || fail "unexpected DB instance properties: $(jq -c '."AWS.RDS/DBInstance".properties | del(.MasterUserPassword)' <<<"$out")"
jq -e '."AWS.RDS/DBParameterGroup".properties.Parameters == {"rds.force_ssl": "1"}' <<<"$out" >/dev/null ||
    fail "the parameter group must require TLS, like Azure SQL Database"
jq -e '."AWS.RDS/DBSubnetGroup".properties.SubnetIds == ["subnet-0abc", "subnet-0def"]' <<<"$out" >/dev/null ||
    fail "the subnet group must use subnetIds"

# The Pod creates the database only when it's missing, with the password from
# the Secret, never in its spec. It is a Pod because Radius can't delete Jobs.
# Radius doesn't wait for it, so it has no deadline: it restarts until it
# succeeds, and a Pod that stopped at a deadline would never run again.
pod_name="$(jq -r '."core/Pod".metadata.name' <<<"$out")"
[[ "$pod_name" == "$name-db-"* ]] || fail "the Pod must be named after the DB instance, not $pod_name"
[[ "$(jq -r 'keys | map(select(startswith("batch/"))) | length' <<<"$out")" == 0 ]] || fail "Radius can't delete Jobs, so the Recipe must not create one"
jq -e --arg name "$name" '
  ."core/Secret" | .metadata.name == ($name + "-admin") and .metadata.namespace == "ns-a" and
  .stringData == {SQLCMDPASSWORD: "Passw0rd123"}
' <<<"$out" >/dev/null || fail "the Secret must hold only the password: $(jq -c '."core/Secret".metadata' <<<"$out")"
jq -e --arg name "$name" '
  ."core/Pod" | (.metadata.namespace == "ns-a") and (.spec |
    .restartPolicy == "OnFailure" and (has("activeDeadlineSeconds") | not) and
    .automountServiceAccountToken == false and .nodeSelector."kubernetes.io/arch" == "amd64" and
    .securityContext.runAsNonRoot == true and (.containers | length) == 1 and (.containers[0] |
      (.image | startswith("mcr.microsoft.com/mssql/server:2022-latest@sha256:")) and
      .command[0] == "/opt/mssql-tools18/bin/sqlcmd" and
      ((.command | index(["-U"])) as $u | .command[$u + 1] == "admin1") and
      (.command | index(["-N"])) != null and
      .command[-2:] == ["-Q", "IF DB_ID(N'"'"'appdb'"'"') IS NULL CREATE DATABASE [appdb]"] and
      .env == [{name: "SQLCMDPASSWORD", valueFrom: {secretKeyRef: {name: ($name + "-admin"), key: "SQLCMDPASSWORD"}}}] and
      .securityContext.allowPrivilegeEscalation == false))
' <<<"$out" >/dev/null || fail "unexpected Pod: $(jq -c '."core/Pod"' <<<"$out")"
if jq -e '."core/Pod" | tostring | contains("Passw0rd123")' <<<"$out" >/dev/null; then
    fail "the Pod spec must not contain the password"
fi

# The result lists the Kubernetes resources for cleanup and reports the
# endpoint that RDS returns.
jq -e --arg name "$name" --arg pod "$pod_name" '
  .result.properties |
  .resources == ["/planes/kubernetes/local/namespaces/ns-a/providers/core/Secret/\($name)-admin", "/planes/kubernetes/local/namespaces/ns-a/providers/core/Pod/\($pod)"] and
  .values.port == 1433 and .values.database == "appdb" and
  (.values.host | contains("reference(\u0027instance\u0027).properties.Endpoint.Address"))
' <<<"$out" >/dev/null || fail "unexpected result: $(jq -c .result <<<"$out")"

# The Amazon RDS CA Secret for the Environment's Region, in the app's
# namespace. It is created after the DB instance, so a deploy that fails
# earlier leaves no Secret. No resource owns it: the result doesn't list it.
rtc_check_rds_ca_secret "$REPO_ROOT" "$(jq -c .rdsCa <<<"$out")" db-sqlserver-rds-ca ns-a us-east-2 || fail "unexpected CA Secret"
rtc_check_rds_ca_result "$(jq -c '.result.properties' <<<"$out")" db-sqlserver-rds-ca || fail "unexpected result"
# Two resources named db in different resource groups share the namespace and
# the Secret, with the same content, so deleting one leaves the other's mount.
team_a="$(snapshot cluster-a ns-a /planes/radius/local/resourceGroups/team-a/providers/Radius.Data/sqlServerDatabases/db "$VALID")" || fail "team-a failed"
team_b="$(snapshot cluster-a ns-a /planes/radius/local/resourceGroups/team-b/providers/Radius.Data/sqlServerDatabases/db "$VALID")" || fail "team-b failed"
rtc_check_rds_ca_shared "$(jq -c .rdsCa <<<"$team_a")" "$(jq -c .rdsCa <<<"$team_b")" || fail "same-name resources must share the CA Secret"
jq -e '.resources.rdsCa.dependsOn == ["instance"]' <<<"$TEMPLATE" >/dev/null || fail "the CA Secret must depend on the DB instance"
out_region="$(REGION=sa-west-1 resources "$VALID")"
rtc_check_rds_ca_secret "$REPO_ROOT" "$(jq -c .rdsCa <<<"$out_region")" db-sqlserver-rds-ca ns-a sa-west-1 || fail "the CA Secret must follow the Region"

# A Region without a bundle fails before any AWS resource. Without a Region,
# the Recipe leaves the error to the AWS resources.
if output="$(REGION=xx-unknown-1 snapshot cluster-a ns-a "$ID" "$VALID")"; then
    fail "a Region without a CA bundle must fail"
fi
grep -qF "This Recipe has no Amazon RDS CA bundle for AWS Region 'xx-unknown-1'" <<<"$output" || fail "unexpected error for an unknown Region: $output"
REGION='' resources "$VALID" | jq -e '."AWS.RDS/DBInstance" != null' >/dev/null || fail "without a Region, the Recipe must still send the AWS resources"

# Kubernetes can't change most of a Pod's spec, so another database or
# username needs another Pod. The password is in the Secret, so it doesn't.
for properties in "{ database: 'otherdb', username: 'admin1', password: 'Passw0rd123' }" "{ database: 'appdb', username: 'admin2', password: 'Passw0rd123' }"; do
    other_pod="$(resources "$properties" | jq -r '."core/Pod".metadata.name')"
    [[ "$other_pod" != "$pod_name" ]] || fail "$properties must give another Pod name"
done
same_pod="$(resources "{ database: 'appdb', username: 'admin1', password: 'Other0rd123' }" | jq -r '."core/Pod".metadata.name')"
[[ "$same_pod" == "$pod_name" ]] || fail "a new password must keep the Pod"

# The pinned image must exist: a tag with a digest pulls by digest.
image="$(jq -r '."core/Pod".spec.containers[0].image' <<<"$out")"
status="$(curl -s -o /dev/null -w '%{http_code}' \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json,application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.v2+json,application/vnd.docker.distribution.manifest.list.v2+json' \
    "https://mcr.microsoft.com/v2/mssql/server/manifests/${image##*@}")"
[[ "$status" == 200 ]] || fail "the Pod image $image doesn't resolve on MCR (HTTP $status)"

out="$(resources "$VALID" 25)"
jq -e '."AWS.RDS/DBInstance".properties.AllocatedStorage == "25"' <<<"$out" >/dev/null ||
    fail "allocatedStorage must reach the DB instance"

# Invalid values fail before any resource, in one error that lists every
# invalid value and never shows the password.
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
        fail "the error contains the password: $output"
    fi
}

expect_rejected "{ database: 'app-db', username: 'rdsadmin', password: 'Passw0rd@123' }" 'Passw0rd@123' \
    "database 'app-db' must be 1 to 123 characters" \
    "username 'rdsadmin' is a reserved word" \
    "password must be 8 to 128 printable ASCII characters"

# The database name goes into the Pod's SQL.
expect_rejected "$(printf '{ database: %s, username: %s, password: %s }' "$(bicep_string "x]; DROP DATABASE [y")" "'1admin'" "'Passw0r'")" 'Passw0r' \
    "database 'x]; DROP DATABASE [y' must be 1 to 123 characters" \
    "username '1admin' must be 1 to 128 characters" \
    "password must be 8 to 128 printable ASCII characters"

expect_rejected "{ database: 'Master', username: 'SA', password: 'Passw0rd 123' }" 'Passw0rd 123' \
    "database 'Master' is a system database name" \
    "username 'SA' is a reserved word" \
    "password must be 8 to 128 printable ASCII characters"

# RDS reserves T-SQL keywords and built-in names such as dbo, in any case, and
# accepts others such as admin.
expect_rejected "{ database: 'appdb', username: 'Dbo', password: 'Passw0rd123' }" '' \
    "username 'Dbo' is a reserved word"
expect_rejected "{ database: 'appdb', username: 'database', password: 'Passw0rd123' }" '' \
    "username 'database' is a reserved word"
resources "{ database: 'appdb', username: 'admin', password: 'Passw0rd123' }" >/dev/null

expect_rejected "{ database: 'appdé', username: 'admin1', password: 'Passw0rd\"123' }" 'Passw0rd"123' \
    "database 'appdé' must be 1 to 123 characters, start with an ASCII letter, and contain only ASCII letters" \
    "password must be 8 to 128 printable ASCII characters"

# SQL Server names the log file after the database, so CREATE DATABASE
# allows only 123 characters. The username can have 128.
long_database="a$(printf 'b%.0s' {1..121})_9"
expect_rejected "{ database: '$long_database', username: 'admin1', password: 'Passw0rd123' }" '' \
    "database '$long_database' must be 1 to 123 characters"

# The longest values RDS and CREATE DATABASE accept, and every password
# symbol RDS allows.
database="a$(printf 'b%.0s' {1..120})_9"
username="U$(printf 'x%.0s' {1..125})_9"
password="P'ss~!#\$%^&*()_+-={}[]|\\:;<>,.?\`$(printf 'a%.0s' {1..96})"
(( ${#password} == 128 )) || fail "the test password must be 128 characters"
(( ${#database} == 123 && ${#username} == 128 )) || fail "the test names must be 123 and 128 characters"
out="$(resources "{ database: '$database', username: '$username', password: $(bicep_string "$password") }")"
jq -e --arg d "$database" --arg u "$username" --arg p "$password" '(."AWS.RDS/DBInstance".properties | .MasterUsername == $u and .MasterUserPassword == $p) and ."core/Pod".spec.containers[0].command[-1] == "IF DB_ID(N\u0027\($d)\u0027) IS NULL CREATE DATABASE [\($d)]"' \
    <<<"$out" >/dev/null || fail "the longest valid values must pass the checks"

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe doesn't declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Data/sqlServerDatabases" "$TEMPLATE"

# Prints the allocatedStorage that the pack passes to the SQL Server Recipe,
# as JSON, for an optional sqlServerAllocatedStorage value.
pack_storage() {
    local param value
    echo "using './pack.bicep'" >"$WORK_DIR/pack.bicepparam"
    while IFS= read -r param; do
        [[ -z "$param" ]] && continue
        value="$(rtc_recipe_pack_param_value "$param")" || return 1
        echo "param $param = '$value'" >>"$WORK_DIR/pack.bicepparam"
    done < <(jq -r '.parameters | to_entries[] | select(.value | has("defaultValue") | not) | .key' <<<"$PACK_TEMPLATE")
    [[ -z "${1:-}" ]] || echo "param sqlServerAllocatedStorage = $1" >>"$WORK_DIR/pack.bicepparam"
    rm -f "$WORK_DIR/pack.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/pack.bicepparam" --mode Overwrite >/dev/null 2>&1 || return 1
    [[ -f "$WORK_DIR/pack.snapshot.json" ]] || return 1
    jq -c '[.predictedResources[] | select(.type | startswith("Radius.Core/recipePacks@"))
      | .properties.properties.recipes."Radius.Data/sqlServerDatabases".parameters.allocatedStorage] | .[0]' \
        "$WORK_DIR/pack.snapshot.json"
}

[[ "$(pack_storage)" == 20 ]] || fail "the aws-eks pack must pass allocatedStorage 20 by default"
[[ "$(pack_storage 22)" == 22 ]] || fail "the aws-eks pack must pass sqlServerAllocatedStorage as allocatedStorage"
# The Recipe rejects less than 20 GiB on every deploy, so the pack must reject
# it when it is deployed.
if pack_storage 19 >/dev/null; then
    fail "the aws-eks pack must reject sqlServerAllocatedStorage below 20"
fi

echo "AWS SQL Server Recipe contract test passed"
