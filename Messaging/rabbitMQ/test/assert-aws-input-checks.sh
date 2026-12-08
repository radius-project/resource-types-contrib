#!/bin/bash

# Deploys the AWS RabbitMQ Recipe from this checkout into an Environment with
# no AWS account. Invalid username, queue, and password properties must fail in
# the Recipe, before Radius reads the password Secret or calls AWS, and valid
# values must pass the checks. Needs a Radius cluster with the local Recipe
# registry (make create-radius-cluster).

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
RECIPE_PATH="$TEST_DIR/../recipes/aws/bicep/aws-mq-rabbitmq.bicep"
REGISTRY="${RECIPE_REGISTRY:-localhost:5000}"
CLUSTER_REGISTRY="${RECIPE_CLUSTER_REGISTRY:-reciperegistry:5000}"
NAME="rabbitmq-aws-input-checks"
CHECK_FAILED="Invalid Radius.Messaging/rabbitMQ properties for Amazon MQ"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${NAME}-XXXXXX")"
cleanup() {
    local status=$?
    # Every deploy here fails on purpose, and Radius v0.63.0 and later refuse to
    # delete an app after a failed Recipe deployment unless forced. Older CLIs
    # have no --force for app delete.
    rad app delete "$NAME" --yes --force >/dev/null 2>&1 ||
        rad app delete "$NAME" --yes >/dev/null 2>&1 || true
    if rad app show "$NAME" >/dev/null 2>&1; then
        echo "Cleanup left the app $NAME and its resources in Radius" >&2
        status=1
    fi
    rad env delete "$NAME" --yes >/dev/null 2>&1 || true
    rad resource delete Radius.Core/recipePacks "$NAME" --yes >/dev/null 2>&1 || true
    kubectl delete namespace "$NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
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

# The pack also wires the Kubernetes secrets Recipe, which stores the password
# in the Kubernetes Secret that the AWS Recipe reads.
cat >"$WORK_DIR/pack.bicep" <<EOF
extension radius

resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: '$NAME'
  properties: {
    recipes: {
      'Radius.Messaging/rabbitMQ': {
        kind: 'bicep'
        source: '$CLUSTER_REGISTRY/radius-recipes/$NAME:latest'
        plainHttp: true
        parameters: {
          eksClusterName: 'input-checks'
          subnetIds: 'subnet-0input,subnet-1checks'
        }
      }
      'Radius.Security/secrets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/secrets:latest'
      }
    }
  }
}
EOF

kubectl create namespace "$NAME" >/dev/null
rad env create "$NAME" --kubernetes-namespace "$NAME"
rad deploy "$WORK_DIR/pack.bicep" --environment "$NAME"
rad env update "$NAME" --recipe-packs "$NAME"

# Deploys the app with the given values and prints the output. The deploy
# always fails: either a check rejects a value, or AWS isn't configured.
deploy() {
    jq -n --arg app "$NAME" --arg username "$1" --arg queue "$2" --arg kind "$3" --arg password "$4" '{
      "$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
      contentVersion: "1.0.0.0",
      parameters: {
        applicationName: { value: $app },
        username: { value: $username },
        queue: { value: $queue },
        passwordKind: { value: $kind },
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

# Without a password, the check must fail before Radius looks for a Secret.
output="$(deploy 'guest' 'amq.jobs' none 'unused-password')"
expect_rejected "$output" 'unused-password' \
    "password is required" \
    "username can't be guest" \
    "queue 'amq.jobs' must be 1 to 255 bytes"
if grep -qiE 'secrets? .*not found' <<<"$output"; then
    echo "The checks must fail before Radius reads the password Secret:" >&2
    echo "$output" >&2
    exit 1
fi

output="$(deploy 'a~b' 'jobs' other 'unused-password')"
expect_rejected "$output" 'unused-password' \
    "password must be the ID of a Radius.Security/secrets resource" \
    "username 'a~b' must be 2 to 100 characters"

# Valid values pass the checks and fail later because the Environment has no
# AWS account.
password='Pa$$w0rd"\x!long'
output="$(deploy 'radius' 'jobs' secret "$password")"
if grep -qF -- "$CHECK_FAILED" <<<"$output" || ! grep -qE 'AWS\.(EKS|AmazonMQ)/|/extensions/aws/' <<<"$output"; then
    echo "Valid values didn't reach the AWS resources:" >&2
    echo "$output" >&2
    exit 1
fi
if grep -qF -- "$password" <<<"$output"; then
    echo "The error output contains the password" >&2
    exit 1
fi

echo "AWS RabbitMQ Recipe input check test passed"
