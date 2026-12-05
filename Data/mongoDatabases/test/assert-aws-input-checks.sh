#!/bin/bash

# Deploys the AWS MongoDB Recipe from this checkout into an Environment with no
# AWS account. A missing or invalid password in the credentials Secret must
# fail in the Recipe, before any AWS call, without printing the password, and
# a valid boundary password must pass the check. Needs a Radius cluster with
# the local Recipe registry (make create-radius-cluster).

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
RECIPE_PATH="$TEST_DIR/../recipes/aws/bicep/aws-documentdb-mongo.bicep"
REGISTRY="${RECIPE_REGISTRY:-localhost:5000}"
CLUSTER_REGISTRY="${RECIPE_CLUSTER_REGISTRY:-reciperegistry:5000}"
NAME="mongo-aws-input-checks"
SECRET="$NAME-mongodb-credentials"
CHECK_FAILED="Invalid Radius.Data/mongoDatabases credentials for Amazon DocumentDB"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${NAME}-XXXXXX")"
cleanup() {
    # Every deploy here fails, and Radius v0.63.0 and later delete an app with a
    # failed Recipe deployment only with --force, which earlier versions lack.
    rad app delete "$NAME" --yes --force >/dev/null 2>&1 || rad app delete "$NAME" --yes >/dev/null 2>&1 || true
    rad env delete "$NAME" --yes >/dev/null 2>&1 || true
    rad resource delete Radius.Core/recipePacks "$NAME" --yes >/dev/null 2>&1 || true
    kubectl delete namespace "$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    rm -rf "$WORK_DIR"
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
rad env create "$NAME" --kubernetes-namespace "$NAME"
rad deploy "$WORK_DIR/pack.bicep" --environment "$NAME"
rad env update "$NAME" --recipe-packs "$NAME"

# Replaces the credentials Secret with the given key and value, without
# putting the value on a command line.
set_secret() {
    kubectl delete secret "$SECRET" -n "$NAME" --ignore-not-found >/dev/null
    printf '%s' "$2" >"$WORK_DIR/value"
    kubectl create secret generic "$SECRET" -n "$NAME" --from-file="$1=$WORK_DIR/value" >/dev/null
    rm -f "$WORK_DIR/value"
}

# Deploys the app and prints the output. The deploy always fails: either the
# check rejects the password, or AWS isn't configured.
deploy() {
    if rad deploy "$WORK_DIR/app.bicep" --environment "$NAME" --parameters "applicationName=$NAME" 2>&1; then
        echo "Deploy unexpectedly succeeded" >&2
        return 1
    fi
}

# Fails unless the output says the check failed, names the Secret, and doesn't
# have the password.
expect_rejected() {
    local output="$1" password="$2" message
    for message in "$CHECK_FAILED" "Kubernetes Secret '$SECRET' in namespace '$NAME'" "This deploy didn't create or change any AWS resources"; do
        grep -qF -- "$message" <<<"$output" ||
            { echo "Expected '$message' in:" >&2; echo "$output" >&2; exit 1; }
    done
    if [[ -n "$password" ]] && grep -qF -- "$password" <<<"$output"; then
        echo "The error output contains the password" >&2
        exit 1
    fi
    expect_no_aws_writes "$output"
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
    expect_rejected "$(deploy)" "$password"
done

# A Secret without the password key.
set_secret username 'Passw0rd123'
expect_rejected "$(deploy)" 'Passw0rd123'

# The longest password DocumentDB accepts, with every symbol it allows. It
# passes the check and fails later because the Environment has no AWS account.
password="P'ss~!#\$%^&*()_+-={}[]|\\:;<>,.?\`0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
password="$password$(printf 'x%.0s' $(seq $((99 - ${#password}))))"
set_secret password "$password"
output="$(deploy)"
if grep -qF -- "$CHECK_FAILED" <<<"$output" || ! grep -qE 'AWS\.(EKS|DocDB)/|/extensions/aws/' <<<"$output"; then
    echo "A valid password didn't reach the AWS resources:" >&2
    echo "$output" >&2
    exit 1
fi
if grep -qF -- "$password" <<<"$output"; then
    echo "The error output contains the password" >&2
    exit 1
fi

echo "AWS MongoDB Recipe input check test passed"
