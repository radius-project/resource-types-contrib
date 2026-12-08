#!/bin/bash

# Deploys the AWS MongoDB Recipe from this checkout into an Environment with no
# AWS account. A missing or invalid password in the credentials Secret, or an
# invalid database name, must fail in the Recipe, before any AWS call, without
# printing the password, and valid boundary values must pass the checks. Needs a Radius cluster with
# the local Recipe registry (make create-radius-cluster).

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
RECIPE_PATH="$TEST_DIR/../recipes/aws/bicep/aws-documentdb-mongo.bicep"
REGISTRY="${RECIPE_REGISTRY:-localhost:5000}"
CLUSTER_REGISTRY="${RECIPE_CLUSTER_REGISTRY:-reciperegistry:5000}"
# A name unique to this run, so cleanup can't remove anything it didn't create.
NAME="mongo-aws-input-checks-$(openssl rand -hex 3)"
SECRET="$NAME-mongodb-credentials"
SECRET_ERROR="The password key of Kubernetes Secret '$SECRET' in namespace '$NAME'"
CHECK_FAILED="Invalid Radius.Data/mongoDatabases values for Amazon DocumentDB"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${NAME}-XXXXXX")"
# Each flag is set once this run has created that resource, or tried to.
created_namespace=false
created_env=false
created_pack=false
deployed_app=false
cleanup() {
    local status=$?
    # Every deploy here fails, and Radius v0.63.0 and later delete an app with a
    # failed Recipe deployment only with --force, which earlier versions lack.
    # A delete that leaves the app or its database fails the test.
    if [[ "$deployed_app" == true ]]; then
        rad app delete "$NAME" --yes --force >/dev/null 2>&1 || rad app delete "$NAME" --yes >/dev/null 2>&1 || true
        if rad app show "$NAME" >/dev/null 2>&1 || rad resource show Radius.Data/mongoDatabases "$NAME" >/dev/null 2>&1; then
            echo "Cleanup left application $NAME or its mongoDatabases resource behind" >&2
            status=1
        fi
    fi
    if [[ "$created_env" == true ]]; then
        rad env delete "$NAME" --yes >/dev/null 2>&1 || true
    fi
    if [[ "$created_pack" == true ]]; then
        rad resource delete Radius.Core/recipePacks "$NAME" --yes >/dev/null 2>&1 || true
    fi
    if [[ "$created_namespace" == true ]]; then
        kubectl delete namespace "$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    fi
    rm -rf "$WORK_DIR"
    exit "$status"
}
trap cleanup EXIT

cat >"$WORK_DIR/bicepconfig.json" <<'EOF'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge",
    "aws": "br:ghcr.io/radius-project/bicep-types-aws:edge"
  }
}
EOF
cp "$RECIPE_PATH" "$WORK_DIR/recipe.bicep"
cp "$TEST_DIR/aws-input-checks.bicep" "$WORK_DIR/app.bicep"
rad bicep publish --file "$WORK_DIR/recipe.bicep" --target "br:$REGISTRY/radius-recipes/$NAME:latest" --plain-http

cat >"$WORK_DIR/pack.bicep" <<EOF
extension radius

resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: '$NAME'
  properties: {
    recipes: {
      'Radius.Data/mongoDatabases': {
        kind: 'bicep'
        source: '$CLUSTER_REGISTRY/radius-recipes/$NAME:latest'
        plainHttp: true
        parameters: {
          eksClusterName: 'input-checks'
          subnetIds: 'subnet-0input,subnet-1checks'
        }
      }
    }
  }
}
EOF

kubectl create namespace "$NAME" >/dev/null
created_namespace=true
rad env create "$NAME" --kubernetes-namespace "$NAME"
created_env=true
created_pack=true
rad deploy "$WORK_DIR/pack.bicep" --environment "$NAME"
rad env update "$NAME" --recipe-packs "$NAME"
# Every later step deploys the app. deploy runs in a command substitution, a
# subshell, so a flag set there wouldn't reach cleanup.
deployed_app=true

# Replaces the credentials Secret with the given key and value, without
# putting the value on a command line.
set_secret() {
    kubectl delete secret "$SECRET" -n "$NAME" --ignore-not-found >/dev/null
    printf '%s' "$2" >"$WORK_DIR/value"
    kubectl create secret generic "$SECRET" -n "$NAME" --from-file="$1=$WORK_DIR/value" >/dev/null
    rm -f "$WORK_DIR/value"
}

# Deploys the app and prints the output, with the database name given as the
# first argument, or unset without one. The deploy always fails: either a
# check rejects a value, or AWS isn't configured.
deploy() {
    local database=null
    if (( $# > 0 )); then
        database="$(jq -n --arg d "$1" '$d')"
    fi
    deploy_json "$database"
}

# deploy, with the database name as a JSON value, or null to leave it unset.
# JSON can hold a null character, which a shell variable can't.
deploy_json() {
    jq -n --arg app "$NAME" --argjson database "$1" '{
      "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
      contentVersion: "1.0.0.0",
      parameters: { applicationName: { value: $app }, database: { value: $database } }
    }' >"$WORK_DIR/parameters.json"
    if rad deploy "$WORK_DIR/app.bicep" --environment "$NAME" --parameters "@$WORK_DIR/parameters.json" 2>&1; then
        echo "Deploy unexpectedly succeeded" >&2
        return 1
    fi
}

# Fails unless the output says the check failed with each expected message,
# names the Secret, and doesn't have the password.
expect_rejected() {
    local output="$1" password="$2" message
    shift 2
    for message in "$CHECK_FAILED" "This deploy didn't create or change any AWS resources" "$@"; do
        grep -qF -- "$message" <<<"$output" ||
            { echo "Expected '$message' in:" >&2; echo "$output" >&2; exit 1; }
    done
    expect_no_password "$output" "$password"
    expect_no_aws_writes "$output"
}

# Fails if the output has the password in any form it could take there: as it
# is, JSON-escaped once or twice (the errors are JSON inside JSON), base64 as
# in the Secret's data, or its longest run of letters and digits, which no
# escaping changes.
expect_no_password() {
    local output="$1" password="$2" form run
    [[ -n "$password" ]] || return 0
    local forms=("$password" "$(printf '%s' "$password" | base64 | tr -d '\n')")
    form="$(jq -rn --arg p "$password" '$p | tojson | .[1:-1]')"
    forms+=("$form" "$(jq -rn --arg p "$form" '$p | tojson | .[1:-1]')")
    run="$(grep -oE '[A-Za-z0-9]+' <<<"$password" | awk '{ if (length($0) > length(best)) best = $0 } END { print best }')"
    if (( ${#run} >= 6 )); then
        forms+=("$run")
    fi
    for form in "${forms[@]}"; do
        if grep -qF -- "$form" <<<"$output"; then
            echo "The error output contains the password" >&2
            exit 1
        fi
    done
}

# Fails unless the deploy passed the checks. Only the subnet group can be the
# first AWS resource Radius tries to create: the cluster and instance depend on
# it, and the EKS cluster is only read. So a create shows that Radius evaluated
# the subnet group's properties, where the checks run, and they passed.
expect_accepted() {
    local output="$1" password="$2"
    if grep -qF -- "$CHECK_FAILED" <<<"$output" || ! grep -qF -- "/extensions/aws/latest/resource/createOrUpdate" <<<"$output"; then
        echo "Valid values didn't reach the subnet group:" >&2
        echo "$output" >&2
        exit 1
    fi
    expect_no_password "$output" "$password"
}

# Fails if the deploy sent an AWS resource to be created or updated.
expect_no_aws_writes() {
    if grep -qF -- "/extensions/aws/latest/resource/createOrUpdate" <<<"$1"; then
        echo "The deploy sent an AWS resource to be created:" >&2
        echo "$1" >&2
        exit 1
    fi
}

# Without the Secret, the deploy fails on the Secret and sends no AWS write.
output="$(deploy)"
# The message is JSON inside JSON, so the quotes around the name are escaped.
grep -qE -- "secrets [\\\\\"]+${SECRET}[\\\\\"]+ not found" <<<"$output" ||
    { echo "Expected the missing Secret $SECRET in:" >&2; echo "$output" >&2; exit 1; }
expect_no_aws_writes "$output"

# Too short, too long, and each character DocumentDB rejects. DocumentDB
# rejects 100 characters and a space although its API reference allows them.
for password in 'Passw0r' "$(printf 'p%.0s' {1..100})" 'Passw0rd/123' 'Passw0rd@123' 'Passw0rd"123' 'Passw0rd 123' 'Passw0rdé123'; do
    set_secret password "$password"
    expect_rejected "$(deploy)" "$password" "$SECRET_ERROR"
done

# A Secret without the password key.
set_secret username 'Passw0rd123'
expect_rejected "$(deploy)" 'Passw0rd123' "$SECRET_ERROR"

# An invalid database name and an invalid password are both reported.
set_secret password 'Passw0r'
expect_rejected "$(deploy '')" 'Passw0r' "database '' must be 1 to 63 bytes" "$SECRET_ERROR"

# Database names DocumentDB or MongoDB reject, with a valid password: empty,
# 64 bytes, 64 bytes in 32 characters, and each forbidden character. An
# explicit empty name isn't replaced by the default.
valid_password='Passw0rd!123'
set_secret password "$valid_password"
for database in '' "$(printf 'a%.0s' {1..64})" "$(printf 'é%.0s' {1..32})" 'app/db' 'app\db' 'app.db' 'app"db' "app\$db" 'app db'; do
    expect_rejected "$(deploy "$database")" "$valid_password" "must be 1 to 63 bytes in UTF-8"
done
expect_rejected "$(deploy_json '"app\u0000db"')" "$valid_password" "must be 1 to 63 bytes in UTF-8"

# The shortest and longest database names pass the check.
for database in 'a' "$(printf 'a%.0s' {1..63})"; do
    expect_accepted "$(deploy "$database")" "$valid_password"
done

# The longest password DocumentDB accepts, with every symbol it allows. It
# passes the check and fails later because the Environment has no AWS account.
password="P'ss~!#\$%^&*()_+-={}[]|\\:;<>,.?\`0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
password="$password$(printf 'x%.0s' $(seq $((99 - ${#password}))))"
set_secret password "$password"
expect_accepted "$(deploy)" "$password"

echo "AWS MongoDB Recipe input check test passed"
