#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

for platform in kubernetes kubernetes-rustfs; do
  mkdir -p "$TEST_ROOT/Storage/objectStorage/recipes/$platform/"{bicep,terraform}
  touch "$TEST_ROOT/Storage/objectStorage/recipes/$platform/bicep/recipe.bicep"
  touch "$TEST_ROOT/Storage/objectStorage/recipes/$platform/terraform/main.tf"
done
for language in bicep terraform; do
  for protocol in azureBlob s3; do
    OBJECT_STORAGE_PROTOCOL="$protocol" RECIPE_PLATFORM_FILTER=kubernetes \
      bash "$ROOT/.github/scripts/generate-recipe-pack.sh" "$TEST_ROOT" "${language}pack" "$TEST_ROOT/pack.bicep"
    [[ $(grep -c "'Radius.Storage/objectStorage':" "$TEST_ROOT/pack.bicep") == 1 ]]
    if [[ "$protocol" == s3 ]]; then
      grep -q kubernetes-rustfs "$TEST_ROOT/pack.bicep"
    elif grep -q kubernetes-rustfs "$TEST_ROOT/pack.bicep"; then
      echo 'Blob selection included RustFS' >&2
      exit 1
    fi
  done
done
if OBJECT_STORAGE_PROTOCOL=invalid bash "$ROOT/.github/scripts/generate-recipe-pack.sh" "$TEST_ROOT" biceppack "$TEST_ROOT/out"; then
  echo 'Invalid protocol passed' >&2; exit 1
fi
mv "$TEST_ROOT/Storage/objectStorage/recipes/kubernetes/bicep/recipe.bicep" "$TEST_ROOT/blob.bicep"
if OBJECT_STORAGE_PROTOCOL=azureBlob RECIPE_PLATFORM_FILTER=kubernetes \
  bash "$ROOT/.github/scripts/generate-recipe-pack.sh" "$TEST_ROOT" biceppack "$TEST_ROOT/out"; then
  echo 'Missing Blob backend passed' >&2; exit 1
fi
for platform in kubernetes kubernetes-other; do
  mkdir -p "$TEST_ROOT/Data/cache/recipes/$platform/bicep"
  touch "$TEST_ROOT/Data/cache/recipes/$platform/bicep/recipe.bicep"
done
if OBJECT_STORAGE_PROTOCOL=s3 RECIPE_PLATFORM_FILTER=kubernetes \
  bash "$ROOT/.github/scripts/generate-recipe-pack.sh" "$TEST_ROOT" biceppack "$TEST_ROOT/out"; then
  echo 'Duplicate type passed' >&2; exit 1
fi
echo 'Object storage pack selection tests passed'
