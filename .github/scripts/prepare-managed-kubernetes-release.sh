#!/bin/bash
# Copyright 2026 The Radius Authors.
# Licensed under the Apache License, Version 2.0.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
bash "$script_dir/release/prepare-release-candidate-sources.sh"
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$script_dir/lib-recipe-packs.sh"
packs="$(rtc_recipe_packs_for_platform_group kubernetes)"
[[ -n "$packs" ]] || {
    echo "Error: the requested Radius release pins no Kubernetes pack." >&2
    exit 1
}
while IFS= read -r pack; do
    RECIPE_PACK="$pack" ALLOW_EDGE_FALLBACK=false \
        bash "$script_dir/release/verify-recipe-pack-sources.sh"
done <<<"$packs"
