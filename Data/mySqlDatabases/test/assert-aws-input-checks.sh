#!/bin/bash

# Deploys the AWS MySQL Recipe from this checkout into an Environment with no
# AWS account. Invalid database, username, and password values must fail in the
# Recipe, before any AWS call, and valid boundary values must pass the checks.
# Needs a Radius cluster with the local Recipe registry (make create-radius-cluster).

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
RECIPE=Data/mySqlDatabases/recipes/aws/bicep/aws-rds-mysql.bicep
REGISTRY="${RECIPE_REGISTRY:-localhost:5000}"
CLUSTER_REGISTRY="${RECIPE_CLUSTER_REGISTRY:-reciperegistry:5000}"
# A name unique to this run, so cleanup can't remove anything it didn't create.
NAME="mysql-aws-input-checks-$(openssl rand -hex 3)"
CHECK_FAILED="Invalid Radius.Data/mySqlDatabases properties for Amazon RDS for MySQL"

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
        if rad app show "$NAME" >/dev/null 2>&1 || rad resource show Radius.Data/mySqlDatabases "$NAME" >/dev/null 2>&1; then
            echo "Cleanup left application $NAME or its mySqlDatabases resource behind" >&2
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
# The Recipe imports Data/shared, so copy both with the same layout.
# shellcheck source=.github/scripts/lib-rds-ca-test.sh
source "$REPO_ROOT/.github/scripts/lib-rds-ca-test.sh"
recipe_copy="$(rtc_stage_data_recipe "$REPO_ROOT" "$RECIPE" "$WORK_DIR")"
cp "$TEST_DIR/aws-input-checks.bicep" "$WORK_DIR/app.bicep"
rad bicep publish --file "$recipe_copy" --target "br:$REGISTRY/radius-recipes/$NAME:latest" --plain-http

cat >"$WORK_DIR/pack.bicep" <<EOF
extension radius

resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: '$NAME'
  properties: {
    recipes: {
      'Radius.Data/mySqlDatabases': {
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

# Deploys the app with the given values and prints the output. The deploy
# always fails: either a check rejects a value, or AWS isn't configured.
deploy() {
    jq -n --arg app "$NAME" --arg database "$1" --arg username "$2" --arg password "$3" '{
      "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
      contentVersion: "1.0.0.0",
      parameters: {
        applicationName: { value: $app },
        database: { value: $database },
        username: { value: $username },
        password: { value: $password }
      }
    }' >"$WORK_DIR/parameters.json"
    if rad deploy "$WORK_DIR/app.bicep" --environment "$NAME" --parameters "@$WORK_DIR/parameters.json" 2>&1; then
        echo "Deploy unexpectedly succeeded" >&2
        return 1
    fi
}

# Fails unless the output has every expected message and not the password.
expect_rejected() {
    local output="$1" password="$2" message
    shift 2
    for message in "$CHECK_FAILED" "This deploy didn't create or change any AWS resources" "$@"; do
        grep -qF -- "$message" <<<"$output" ||
            { echo "Expected '$message' in:" >&2; echo "$output" >&2; exit 1; }
    done
    if grep -qF -- "$password" <<<"$output"; then
        echo "The error output contains the password" >&2
        exit 1
    fi
}

password='Passw0rd@123'
output="$(deploy 'app-db' 'rdsadmin' "$password")"
expect_rejected "$output" "$password" \
    "database 'app-db' must be 1 to 64 characters" \
    "username 'rdsadmin' is a reserved word" \
    "password must be 8 to 41 printable ASCII characters"

long_username="$(printf 'a%.0s' {1..33})"
password='Passw0r'
output="$(deploy 'Select' "$long_username" "$password")"
expect_rejected "$output" "$password" \
    "database 'Select' is a reserved word" \
    "username '$long_username' must be 1 to 32 characters" \
    "password must be 8 to 41 printable ASCII characters"

password='Passw0rd 123'
output="$(deploy '1db' 'MySQL' "$password")"
expect_rejected "$output" "$password" \
    "database '1db' must be 1 to 64 characters, start with an ASCII letter, and contain only ASCII letters" \
    "username 'MySQL' is a reserved word" \
    "password must be 8 to 41 printable ASCII characters"

# RDS accepts non-ASCII letters in the database name, but the Recipe allows
# only ASCII letters.
password='Passw0rd123'
output="$(deploy 'appdé' 'accessible' "$password")"
expect_rejected "$output" "$password" \
    "database 'appdé' must be 1 to 64 characters, start with an ASCII letter, and contain only ASCII letters" \
    "username 'accessible' is a reserved word"

# The longest values RDS accepts, and every password symbol it allows. These
# pass the checks and fail later because the Environment has no AWS account.
# Radius v0.62.0 reports the AWS resource types; later versions report the
# AWS extension scope.
database="a$(printf 'b%.0s' {1..61})_9"
username="U$(printf 'x%.0s' {1..30})_"
password="P'ss~!#\$%^&*()_+-={}[]|\\:;<>,.?\`abcdefghi"
output="$(deploy "$database" "$username" "$password")"
if grep -qF -- "$CHECK_FAILED" <<<"$output" || ! grep -qE 'AWS\.(EKS|RDS)/|/extensions/aws/' <<<"$output"; then
    echo "Valid values didn't reach the AWS resources:" >&2
    echo "$output" >&2
    exit 1
fi

echo "AWS MySQL Recipe input check test passed"
