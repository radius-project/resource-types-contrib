#!/bin/bash

# ------------------------------------------------------------
# Copyright 2025 The Radius Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ------------------------------------------------------------

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
SYNC_SCRIPT="${REPO_ROOT}/.github/scripts/compute-radius-sync-payload.sh"
VERSION_SCRIPT="${REPO_ROOT}/.github/scripts/release/next-version.sh"
CHANGES_SCRIPT="${REPO_ROOT}/.github/scripts/release/detect-changes.sh"
BUNDLE_SCRIPT="${REPO_ROOT}/.github/scripts/release/build-recipe-pack-bundle.sh"
SOURCES_SCRIPT="${REPO_ROOT}/.github/scripts/release/verify-recipe-pack-sources.sh"
BOOTSTRAP_SCRIPT="${REPO_ROOT}/.github/scripts/release/bootstrap-recipe-pack-latest.sh"
PACK_WORKFLOW="${REPO_ROOT}/.github/workflows/release-recipe-pack.yaml"
TAGS_SCRIPT="${REPO_ROOT}/.github/scripts/resolve-recipe-tags.sh"
PUBLISH_SCRIPT="${REPO_ROOT}/.github/scripts/publish-bicep-recipe.sh"
RC_SOURCES_SCRIPT="${REPO_ROOT}/.github/scripts/release/prepare-release-candidate-sources.sh"
LIST_NAMESPACES_SCRIPT="${REPO_ROOT}/.github/scripts/release/list-namespaces.sh"
NOTIFY_WORKFLOW="${REPO_ROOT}/.github/workflows/notify-radius.yaml"
NAMESPACE_WORKFLOW="${REPO_ROOT}/.github/workflows/release-namespace.yaml"
PUBLISH_WORKFLOW="${REPO_ROOT}/.github/workflows/publish-bicep-recipes.yaml"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rtc-release-tests-XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_eq() {
    local want="$1" got="$2" message="$3"
    [[ "$got" == "$want" ]] || fail "$message: got '$got', want '$want'"
}

output_value() {
    local file="$1" key="$2"
    sed -n "s/^${key}=//p" "$file" | tail -n1
}

# Local repo config beats the developer's global config, so fixtures still
# commit and tag on machines that enforce signing.
init_repo() {
    local repo="$1"
    git init -q "$repo"
    git -C "$repo" config user.name "Release Test"
    git -C "$repo" config user.email "release-test@example.com"
    git -C "$repo" config commit.gpgsign false
    git -C "$repo" config tag.gpgSign false
}

create_repo() {
    local repo="$1" category="$2"
    init_repo "$repo"
    mkdir -p "$repo/$category/widgets"
    cat >"$repo/$category/widgets/widget.yaml" <<EOF
namespace: Radius.${category}
types:
  widgets:
    apiVersions:
      '2025-01-01-preview':
        schema: {}
EOF
    git -C "$repo" add .
    git -C "$repo" commit -q -m "add ${category} manifest"
}

create_recipe_pack_repo() {
    local repo="$1" pack="$2"
    init_repo "$repo"
    mkdir -p "$repo/recipe-packs/$pack"
    cat >"$repo/recipe-packs/$pack/default-recipepack.bicep" <<'EOF'
extension radius
EOF
    echo "# ${pack} recipe pack" >"$repo/recipe-packs/$pack/README.md"
    git -C "$repo" add .
    git -C "$repo" commit -q -m "add ${pack} recipe pack"
}

commit_file() {
    local repo="$1" path="$2" content="$3" message="$4"
    mkdir -p "$repo/$(dirname "$path")"
    printf '%s\n' "$content" >"$repo/$path"
    git -C "$repo" add -A
    git -C "$repo" commit -q -m "$message"
}

# Run detect-changes.sh for one released unit, writing its outputs to $output.
detect_changes() {
    local repo="$1" output="$2" unit_var="$3" unit="$4"
    : >"$output"
    env REPO_ROOT="$repo" GITHUB_OUTPUT="$output" "${unit_var}=${unit}" \
        bash "$CHANGES_SCRIPT" >/dev/null 2>&1 ||
        fail "change detection failed for ${unit}"
}

test_release_notification_guards() {
    local repo="$TEST_ROOT/stable-only" output="$TEST_ROOT/stable-only.out"
    create_repo "$repo" "Data"

    REPO_ROOT="$repo" EVENT_NAME=release RELEASE_TAG="Radius.Data/v1.0.0" \
        RELEASE_PRERELEASE=false GITHUB_OUTPUT="$output" \
        bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "release" "$(output_value "$output" channel)" "stable release channel"
    assert_eq "1" "$(output_value "$output" unit_count)" "stable release unit count"
    assert_eq "Radius.Data" "$(output_value "$output" affected)" "stable release namespace"

    : >"$output"
    REPO_ROOT="$repo" EVENT_NAME=release RELEASE_TAG="Radius.Data/v1.1.0-rc.1" \
        RELEASE_PRERELEASE=true GITHUB_OUTPUT="$output" \
        bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "0" "$(output_value "$output" unit_count)" "prerelease unit count"
    assert_eq "prerelease" "$(output_value "$output" reason)" "prerelease skip reason"

    for invalid_tag in \
        docs-2026 \
        Radius.Data/v1.1.0-rc.1 \
        Radius.Data/v01.1.0 \
        Radius.Data/extra/v1.1.0 \
        recipe-pack/kubernetes/extra/v1.1.0; do
        : >"$output"
        REPO_ROOT="$repo" EVENT_NAME=release RELEASE_TAG="$invalid_tag" \
            RELEASE_PRERELEASE=false GITHUB_OUTPUT="$output" \
            bash "$SYNC_SCRIPT" >/dev/null 2>&1
        assert_eq "0" "$(output_value "$output" unit_count)" \
            "invalid stable release tag unit count"
        assert_eq "invalid-release-tag" "$(output_value "$output" reason)" \
            "invalid stable release tag skip reason"
    done

    grep -qE '^[[:space:]]{6}- released$' "$NOTIFY_WORKFLOW" ||
        fail "notify workflow is not subscribed to stable release events"
    grep -qE '^[[:space:]]{2}push:' "$NOTIFY_WORKFLOW" ||
        fail "notify workflow has no edge fallback trigger"
    grep -qE '^[[:space:]]{2}queue:[[:space:]]+max$' "$NOTIFY_WORKFLOW" ||
        fail "notify workflow can discard pending edge fallback pushes"
    grep -qE '^[[:space:]]{2}group:[[:space:]]+notify-radius$' "$NOTIFY_WORKFLOW" ||
        fail "edge and release notifications can race in separate groups"
}

test_edge_fallback_until_stable_release() {
    local repo="$TEST_ROOT/edge-fallback" output="$TEST_ROOT/edge-fallback.out"
    local before after payload
    create_repo "$repo" "Data"
    mkdir -p "$repo/recipe-packs/kubernetes"
    echo "extension radius" >"$repo/recipe-packs/kubernetes/default-recipepack.bicep"
    git -C "$repo" add .
    git -C "$repo" commit -q -m "add kubernetes recipe pack"

    # Prereleases are not stable baselines, so both units still use edge.
    git -C "$repo" tag "Radius.Data/v0.1.0-rc.1"
    git -C "$repo" tag "recipe-pack/kubernetes/v0.1.0-rc.1"
    before="$(git -C "$repo" rev-parse HEAD)"
    echo "# updated" >>"$repo/Data/widgets/widget.yaml"
    echo "// updated" >>"$repo/recipe-packs/kubernetes/default-recipepack.bicep"
    git -C "$repo" commit -q -am "update unreleased units"
    after="$(git -C "$repo" rev-parse HEAD)"

    REPO_ROOT="$repo" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "edge" "$(output_value "$output" channel)" "edge fallback channel"
    assert_eq "Radius.Data" "$(output_value "$output" affected)" "edge fallback namespace"
    assert_eq "kubernetes" "$(output_value "$output" affected_recipe_packs)" \
        "edge fallback recipe pack"
    payload="$(output_value "$output" payload)"
    assert_eq "$after" "$(jq -r '.namespaces[0].ref' <<<"$payload")" \
        "edge fallback namespace ref"
    assert_eq "$after" "$(jq -r '.recipe_packs[0].ref' <<<"$payload")" \
        "edge fallback recipe pack ref"

    # A recipe-only change still advances an unreleased namespace because
    # Radius resolves that namespace pin to the recipe's SHA-tagged OCI image.
    before="$after"
    mkdir -p "$repo/Data/widgets/recipes/kubernetes/bicep"
    echo "param context object" >"$repo/Data/widgets/recipes/kubernetes/bicep/widget.bicep"
    git -C "$repo" add .
    git -C "$repo" commit -q -m "update unreleased namespace recipe"
    after="$(git -C "$repo" rev-parse HEAD)"
    : >"$output"

    REPO_ROOT="$repo" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "Radius.Data" "$(output_value "$output" affected)" \
        "recipe-only namespace edge fallback"
    assert_eq "0" "$(output_value "$output" recipe_pack_count)" \
        "recipe-only edge fallback pack count"

    # A stable namespace release freezes that namespace on its release channel,
    # while the still-unreleased recipe pack continues to follow edge.
    git -C "$repo" tag "Radius.Data/v0.1.0"
    before="$after"
    echo "# stable namespace update" >>"$repo/Data/widgets/widget.yaml"
    echo "// still edge" >>"$repo/recipe-packs/kubernetes/default-recipepack.bicep"
    git -C "$repo" commit -q -am "update after namespace release"
    after="$(git -C "$repo" rev-parse HEAD)"
    : >"$output"

    REPO_ROOT="$repo" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "0" "$(output_value "$output" namespace_count)" \
        "stable namespace edge fallback count"
    assert_eq "kubernetes" "$(output_value "$output" affected_recipe_packs)" \
        "unreleased recipe pack edge fallback"

    # Once both units have stable releases, pushes no longer notify Radius.
    git -C "$repo" tag "recipe-pack/kubernetes/v0.1.0"
    before="$after"
    echo "# stable update" >>"$repo/Data/widgets/widget.yaml"
    echo "// stable update" >>"$repo/recipe-packs/kubernetes/default-recipepack.bicep"
    git -C "$repo" commit -q -am "update stable units"
    after="$(git -C "$repo" rev-parse HEAD)"
    : >"$output"

    REPO_ROOT="$repo" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "0" "$(output_value "$output" unit_count)" "stable units edge fallback count"
    assert_eq "stable-release-exists" "$(output_value "$output" reason)" \
        "stable units edge fallback reason"
}

test_edge_fallback_push_transitions() {
    local repo="$TEST_ROOT/edge-transitions" output="$TEST_ROOT/edge-transitions.out"
    local before after
    create_repo "$repo" "Data"

    # Deleting the last manifest still identifies the old namespace from the
    # before side of the diff.
    before="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" rm -q Data/widgets/widget.yaml
    git -C "$repo" commit -q -m "delete Data manifest"
    after="$(git -C "$repo" rev-parse HEAD)"
    REPO_ROOT="$repo" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "Radius.Data" "$(output_value "$output" affected)" \
        "deleted namespace edge fallback"

    # A namespace rename advances both the old and new units for downstream
    # pruning and registration.
    local rename_repo="$TEST_ROOT/edge-rename" rename_output="$TEST_ROOT/edge-rename.out"
    create_repo "$rename_repo" "Data"
    before="$(git -C "$rename_repo" rev-parse HEAD)"
    git -C "$rename_repo" mv Data Compute
    sed -i 's/Radius\.Data/Radius.Compute/' "$rename_repo/Compute/widgets/widget.yaml"
    git -C "$rename_repo" add .
    git -C "$rename_repo" commit -q -m "rename Data namespace to Compute"
    after="$(git -C "$rename_repo" rev-parse HEAD)"
    REPO_ROOT="$rename_repo" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$rename_output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "Radius.Data,Radius.Compute" "$(output_value "$rename_output" affected)" \
        "renamed namespaces edge fallback"

    # A repository-wide stable tag disables edge fallback for every unit.
    local global_repo="$TEST_ROOT/edge-global-stable" global_output="$TEST_ROOT/edge-global-stable.out"
    create_repo "$global_repo" "Data"
    mkdir -p "$global_repo/recipe-packs/kubernetes"
    echo "extension radius" >"$global_repo/recipe-packs/kubernetes/default-recipepack.bicep"
    git -C "$global_repo" add .
    git -C "$global_repo" commit -q -m "add recipe pack"
    git -C "$global_repo" tag v1.0.0
    before="$(git -C "$global_repo" rev-parse HEAD)"
    echo "# updated" >>"$global_repo/Data/widgets/widget.yaml"
    echo "// updated" >>"$global_repo/recipe-packs/kubernetes/default-recipepack.bicep"
    git -C "$global_repo" commit -q -am "update globally released units"
    after="$(git -C "$global_repo" rev-parse HEAD)"
    REPO_ROOT="$global_repo" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$global_output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "0" "$(output_value "$global_output" unit_count)" \
        "repository-wide stable edge fallback count"
    assert_eq "stable-release-exists" "$(output_value "$global_output" reason)" \
        "repository-wide stable edge fallback reason"

    # A force-push checkout may not contain event.before. Recover that commit
    # by SHA when the remote still exposes it, otherwise a deleted namespace
    # would be invisible in the current tree.
    local force_source="$TEST_ROOT/edge-force-source"
    local force_remote="$TEST_ROOT/edge-force-remote.git"
    local force_clone="$TEST_ROOT/edge-force-clone"
    local force_output="$TEST_ROOT/edge-force.out"
    create_repo "$force_source" "Data"
    before="$(git -C "$force_source" rev-parse HEAD)"
    git init -q --bare "$force_remote"
    git -C "$force_remote" config uploadpack.allowAnySHA1InWant true
    git -C "$force_source" remote add origin "$force_remote"
    git -C "$force_source" push -q origin HEAD:main
    git -C "$force_source" rm -q Data/widgets/widget.yaml
    git -C "$force_source" commit -q -m "force-delete Data manifest"
    after="$(git -C "$force_source" rev-parse HEAD)"
    git -C "$force_source" push -q --force origin HEAD:main
    git clone -q --depth 1 --branch main "file://$force_remote" "$force_clone"
    if git -C "$force_clone" cat-file -e "${before}^{commit}" 2>/dev/null; then
        fail "force-push fixture unexpectedly contains event.before"
    fi

    REPO_ROOT="$force_clone" EVENT_NAME=push BEFORE_SHA="$before" AFTER_SHA="$after" \
        GITHUB_OUTPUT="$force_output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "Radius.Data" "$(output_value "$force_output" affected)" \
        "force-push deleted namespace edge fallback"
}

test_recipe_publication_requires_main() {
    grep -q "github.ref == 'refs/heads/main'" "$NAMESPACE_WORKFLOW" ||
        fail "namespace release can invoke recipe publication outside main"
    grep -q "github.ref == 'refs/heads/main'" "$PUBLISH_WORKFLOW" ||
        fail "recipe publisher can run outside main"
}

# Print the recipe path a publish-bicep-recipe.sh step publishes. Fails unless
# the command is one line that passes the script exactly a name and a .bicep path.
publish_step_recipe() {
    local command="$1" word found=false words_text
    local -a words args=()
    [[ "$command" != *$'\n'* ]] || return 1
    command="${command%%[[:space:]]#*}"
    words_text="$(xargs printf '%s\n' <<<"$command" 2>/dev/null)" || return 1
    mapfile -t words <<<"$words_text"
    for word in "${words[@]}"; do
        if [[ "$found" == true ]]; then
            args+=("$word")
        elif [[ "$word" == ./.github/scripts/publish-bicep-recipe.sh ]]; then
            found=true
        fi
    done
    [[ "$found" == true && ${#args[@]} -eq 2 && "${args[1]}" == *.bicep ]] || return 1
    printf '%s\n' "${args[1]}"
}

# Parallel Bicep builds on an empty cache can fail with BCP190 (#605), so one
# restore must fill the cache for every published recipe before they start,
# and after bicepconfig.json defines the extension aliases it restores.
test_parallel_recipe_builds_use_a_restored_cache() {
    local steps='.jobs."publish-bicep-recipes".steps' config_at restore_at parallel_at
    local pattern recipe command count i
    local -a restored
    # shellcheck disable=SC2016 # Literal yq expressions.
    config_at="$(yq -r "${steps}"' | to_entries[] | select(.value.run // "" | contains("update-bicepconfig.sh")) | .key' "$PUBLISH_WORKFLOW")"
    # shellcheck disable=SC2016
    restore_at="$(yq -r "${steps}"' | to_entries[] | select(.value.run // "" | contains("bicep\" restore --pattern ")) | .key' "$PUBLISH_WORKFLOW")"
    parallel_at="$(yq -r "${steps} | to_entries[] | select(.value.parallel) | .key" "$PUBLISH_WORKFLOW")"
    [[ "$config_at" =~ ^[0-9]+$ ]] || fail "recipe publisher does not create bicepconfig.json once"
    [[ "$restore_at" =~ ^[0-9]+$ ]] || fail "recipe publisher does not restore Bicep artifacts once"
    [[ "$parallel_at" =~ ^[0-9]+$ ]] || fail "recipe publisher has no single parallel block"
    ((config_at < restore_at)) || fail "Bicep restore runs before bicepconfig.json defines the extension aliases"
    ((restore_at < parallel_at)) || fail "Bicep restore runs after the parallel recipe builds start"
    assert_eq true "$(yq -r "${steps}[${restore_at}].continue-on-error" "$PUBLISH_WORKFLOW")" \
        "a failed Bicep restore must not stop recipe publication"

    pattern="$(yq -r "${steps}[${restore_at}].run" "$PUBLISH_WORKFLOW" | sed -nE "s/.* --pattern '([^']+)'$/\1/p")"
    [[ -n "$pattern" ]] || fail "Bicep restore pattern not found"
    mapfile -t restored < <(cd "$REPO_ROOT" && compgen -G "$pattern")
    count="$(yq -r "${steps}[${parallel_at}].parallel | length" "$PUBLISH_WORKFLOW")"
    ((count > 0)) || fail "no published recipes found"
    for ((i = 0; i < count; i++)); do
        command="$(yq -r "${steps}[${parallel_at}].parallel[${i}].run" "$PUBLISH_WORKFLOW")"
        recipe="$(publish_step_recipe "$command")" ||
            fail "cannot read the recipe path from publish step $i: $command"
        printf '%s\n' "${restored[@]}" | grep -Fxq "$recipe" ||
            fail "Bicep restore pattern '$pattern' does not cover $recipe"
    done
}

test_namespace_release_choices() {
    local discovered choices
    discovered="$(bash "$LIST_NAMESPACES_SCRIPT")"
    choices="$(sed -nE 's/^[[:space:]]+- (Radius\.[A-Za-z0-9._-]+)$/\1/p' "$NAMESPACE_WORKFLOW")"
    assert_eq "$discovered" "$choices" "namespace release choices"
}

test_prerelease_labels() {
    local repo="$TEST_ROOT/prerelease" label
    create_repo "$repo" "Data"

    REPO_ROOT="$repo" NAMESPACE=Radius.Data BUMP=minor PRERELEASE_LABEL=rc.1 \
        bash "$VERSION_SCRIPT" >/dev/null 2>&1 || fail "valid prerelease label rc.1 was rejected"

    for label in rc..1 rc.01 01 .rc rc.; do
        if REPO_ROOT="$repo" NAMESPACE=Radius.Data BUMP=minor PRERELEASE_LABEL="$label" \
            bash "$VERSION_SCRIPT" >/dev/null 2>&1; then
            fail "invalid prerelease label '$label' was accepted"
        fi
    done
}

test_recipe_pack_versioning() {
    local repo="$TEST_ROOT/recipe-pack" output="$TEST_ROOT/recipe-pack.out"
    create_recipe_pack_repo "$repo" "kubernetes"

    REPO_ROOT="$repo" RECIPE_PACK=kubernetes BUMP=minor GITHUB_OUTPUT="$output" \
        bash "$VERSION_SCRIPT" >/dev/null 2>&1 || fail "initial recipe pack version was rejected"
    assert_eq "none" "$(output_value "$output" current)" "initial recipe pack current version"
    assert_eq "recipe-pack/kubernetes/v0.1.0" "$(output_value "$output" tag)" "initial recipe pack tag"

    git -C "$repo" tag "recipe-pack/kubernetes/v0.1.0"
    : >"$output"
    REPO_ROOT="$repo" RECIPE_PACK=kubernetes BUMP=patch PRERELEASE_LABEL=rc.1 \
        GITHUB_OUTPUT="$output" bash "$VERSION_SCRIPT" >/dev/null 2>&1 ||
        fail "recipe pack patch bump was rejected"
    assert_eq "0.1.0" "$(output_value "$output" current)" "recipe pack current version"
    assert_eq "recipe-pack/kubernetes/v0.1.1-rc.1" "$(output_value "$output" tag)" "recipe pack prerelease tag"
    assert_eq "true" "$(output_value "$output" is_prerelease)" "recipe pack prerelease flag"

    if REPO_ROOT="$repo" RECIPE_PACK=does-not-exist bash "$VERSION_SCRIPT" >/dev/null 2>&1; then
        fail "unknown recipe pack was accepted"
    fi

    if REPO_ROOT="$repo" NAMESPACE=Radius.Data RECIPE_PACK=kubernetes \
        bash "$VERSION_SCRIPT" >/dev/null 2>&1; then
        fail "NAMESPACE and RECIPE_PACK together were accepted"
    fi
}

test_recipe_pack_bundle() {
    local repo="$TEST_ROOT/recipe-pack-bundle" output="$TEST_ROOT/recipe-pack-bundle.out" asset
    create_recipe_pack_repo "$repo" "kubernetes"

    (cd "$repo" && REPO_ROOT="$repo" RECIPE_PACK=kubernetes VERSION=0.1.0 \
        GITHUB_OUTPUT="$output" bash "$BUNDLE_SCRIPT" >/dev/null 2>&1) ||
        fail "recipe pack bundle build failed"

    asset="$(output_value "$output" asset)"
    assert_eq "recipe-pack-kubernetes-v0.1.0.tar.gz" "$(basename "$asset")" "recipe pack asset name"
    assert_eq "1" "$(output_value "$output" count)" "recipe pack template count"
    [[ -f "$asset" ]] || fail "recipe pack asset was not created"
    tar -tzf "$asset" | grep -q 'recipe-packs/kubernetes/default-recipepack.bicep' ||
        fail "recipe pack bundle is missing the pack template"
    tar -tzf "$asset" | grep -q 'recipe-packs/kubernetes/README.md' ||
        fail "recipe pack bundle is missing the pack README"
}

test_recipe_pack_sources_must_resolve() {
    local repo="$TEST_ROOT/recipe-pack-sources" checker="$TEST_ROOT/check-source.sh" checked="$TEST_ROOT/checked-sources"
    create_recipe_pack_repo "$repo" "widgets"
    cat >"$repo/recipe-packs/widgets/widgets.bicep" <<'EOF'
extension radius
resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'widgets'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/example/recipes/containers:latest'
      }
      'Radius.Data/postgreSqlDatabases': {
        kind: 'bicep'
        source: 'mcr.microsoft.com/bicep/avm/res/db/server:0.1.0'
        parameters: {
          configurations: [{ name: 'azure.extensions', source: 'user-override', value: 'vector' }]
        }
      }
      'Radius.Data/redisCaches': {
        kind: 'bicep'
        source: 'ghcr.io/example/recipes/missing:latest'
      }
      'Radius.Data/mySqlDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/example/recipes/unreleased:latest'
      }
    }
  }
}
EOF
    cat >"$checker" <<EOF
#!/bin/bash
echo "\$1" >>"$checked"
case "\$1" in
    *missing:latest|*unreleased:latest) exit 10 ;;
    *transient:latest) exit 1 ;;
esac
[[ "\$1" != *missing* ]]
EOF
    chmod +x "$checker"

    : >"$checked"
    if REPO_ROOT="$repo" RECIPE_PACK=widgets ALLOW_EDGE_FALLBACK=true CHECK_SOURCE_CMD="$checker" \
        bash "$SOURCES_SCRIPT" >/dev/null 2>"$TEST_ROOT/strict-sources.err"; then
        fail "recipe pack release accepted a Recipe source that does not resolve"
    fi
    # Monitoring may tolerate edge-only sources, but not a source missing both tags.
    assert_eq "6" "$(wc -l <"$checked" | tr -d ' ')" "checked OCI Recipe source count"
    grep -q 'user-override' "$checked" && fail "non-OCI source value was checked"
    grep -q 'Release Recipe Pack creates :latest only for in-repo Recipe images that have never had one' \
        "$TEST_ROOT/strict-sources.err" ||
        fail "strict failure does not explain which :latest tags a release creates"

    sed -i.bak '/missing:latest/d' "$repo/recipe-packs/widgets/widgets.bicep"
    rm -f "$repo/recipe-packs/widgets/widgets.bicep.bak"
    : >"$checked"
    if REPO_ROOT="$repo" RECIPE_PACK=widgets CHECK_SOURCE_CMD="$checker" \
        bash "$SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "strict recipe pack release accepted an unresolved :latest source"
    fi
    assert_eq "3" "$(wc -l <"$checked" | tr -d ' ')" "strict source check count"

    : >"$checked"
    REPO_ROOT="$repo" RECIPE_PACK=widgets ALLOW_EDGE_FALLBACK=true CHECK_SOURCE_CMD="$checker" \
        GITHUB_ACTIONS=true bash "$SOURCES_SCRIPT" >"$TEST_ROOT/sources.err" 2>&1 ||
        fail "monitoring rejected a source whose edge resolves"
    assert_eq "4" "$(wc -l <"$checked" | tr -d ' ')" "monitoring source check count"
    grep -q '^PENDING  ghcr.io/example/recipes/unreleased:latest (latest could not be resolved; edge is available; verify publication status)' "$TEST_ROOT/sources.err" ||
        fail "unresolved :latest source with a published edge was not reported accurately"
    grep -q '^::warning::ghcr.io/example/recipes/unreleased:latest latest could not be resolved; edge is available; verify publication status\.' "$TEST_ROOT/sources.err" ||
        fail "monitoring warning did not describe the observed tag state"
    grep -q "^Resolved 2 of 3 Recipe sources in the 'widgets' pack; 1 have latest unavailable but edge resolves\\." "$TEST_ROOT/sources.err" ||
        fail "summary did not distinguish resolved sources from edge-only sources"

    sed -i.bak 's/unreleased:latest/transient:latest/' "$repo/recipe-packs/widgets/widgets.bicep"
    rm -f "$repo/recipe-packs/widgets/widgets.bicep.bak"
    : >"$checked"
    if REPO_ROOT="$repo" RECIPE_PACK=widgets ALLOW_EDGE_FALLBACK=true CHECK_SOURCE_CMD="$checker" \
        bash "$SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "monitoring tolerated a registry error because edge resolved"
    fi
    assert_eq "3" "$(wc -l <"$checked" | tr -d ' ')" "transient source check count"
    if grep -q 'transient:edge' "$checked"; then
        fail "registry error incorrectly triggered edge fallback"
    fi
}

# Write a pack template with one Terraform entry sourced from a Git module.
write_git_pack() {
    local template="$1" module="$2" ref="$3"
    cat >"$template" <<EOF
extension radius
resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'widgets'
  properties: {
    recipes: {
      'Radius.Data/widgets': {
        recipeKind: 'terraform'
        source: 'git::https://github.com/example/contrib.git//${module}/recipes/kubernetes/terraform?ref=${ref}'
      }
    }
  }
}
EOF
}

test_pinned_git_recipe_sources() {
    local repo="$TEST_ROOT/git-sources" revision=0123456789012345678901234567890123456789
    local archive="$TEST_ROOT/source-archive" bin="$TEST_ROOT/source-bin" template
    create_recipe_pack_repo "$repo" widgets
    template="$repo/recipe-packs/widgets/default-recipepack.bicep"
    mkdir -p "$archive/contrib-$revision/Data/widgets/recipes/kubernetes/terraform" "$bin"
    touch "$archive/contrib-$revision/Data/widgets/recipes/kubernetes/terraform/main.tf"
    tar -czf "$TEST_ROOT/module.tar.gz" -C "$archive" "contrib-$revision"
    cat >"$bin/curl" <<'EOF'
#!/bin/bash
[[ "${!#}" == "https://codeload.github.com/example/contrib/tar.gz/0123456789012345678901234567890123456789" ]] || exit 1
cat "$SOURCE_ARCHIVE"
EOF
    chmod +x "$bin/curl"
    write_git_pack "$template" "Data/widgets" "$revision"
    SOURCE_ARCHIVE="$TEST_ROOT/module.tar.gz" PATH="$bin:$PATH" \
        REPO_ROOT="$repo" RECIPE_PACK=widgets bash "$SOURCES_SCRIPT" >/dev/null 2>&1 ||
        fail "pinned Git source containing the module should resolve"
    write_git_pack "$template" "Data/missing" "$revision"
    if SOURCE_ARCHIVE="$TEST_ROOT/module.tar.gz" PATH="$bin:$PATH" \
        REPO_ROOT="$repo" RECIPE_PACK=widgets bash "$SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "an existing commit without the requested module must fail"
    fi
    write_git_pack "$template" "Data/widgets" main
    if REPO_ROOT="$repo" RECIPE_PACK=widgets CHECK_SOURCE_CMD=true \
        bash "$SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "a moving Git source must fail before invoking the checker"
    fi
}

# A pack release creates `latest` only for in-repo images directly referenced
# as `:latest` that have never had one, and only after the whole pack checks
# out and each SHA tag matches its signed digest. Registry semantics are in
# test-recipe-oci.sh.
test_recipe_pack_latest_bootstrap() {
    local repo="$TEST_ROOT/latest-bootstrap" bin="$TEST_ROOT/latest-bootstrap-bin"
    local log="$TEST_ROOT/latest-bootstrap.log" summary="$TEST_ROOT/latest-bootstrap.md"
    local checker="$TEST_ROOT/bootstrap-check.sh" checked="$TEST_ROOT/bootstrap-checked"
    local pack="$repo/recipe-packs/widgets/widgets.bicep" err="$TEST_ROOT/bootstrap.err"
    local sha="0123456789abcdef0123456789abcdef01234567" want_repos invalid
    local -a run
    create_recipe_pack_repo "$repo" "widgets"
    rm "$repo/recipe-packs/widgets/default-recipepack.bicep"
    cat >"$pack" <<'EOF'
extension radius
@description('Ignored: source: \'ghcr.io/radius-project/kube-recipes/described:latest\'')
param registry string = 'ghcr.io/radius-project/kube-recipes/param:latest'
resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'widgets'
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containers:latest'
      }
      'Radius.AI/models': {
        kind: 'bicep'
        parameters: {
          source: 'ghcr.io/radius-project/kube-recipes/nested:latest'
          image: { source: 'ghcr.io/radius-project/kube-recipes/deeper:latest' }
        }
        source: 'ghcr.io/radius-project/aws-eks-recipes/models:latest'
      }
      // 'Radius.Data/redisCaches': {
      //   source: 'ghcr.io/radius-project/kube-recipes/commented:latest'
      // }
      /*
      'Radius.Data/mongoDatabases': {
        source: 'ghcr.io/radius-project/kube-recipes/blockcommented:latest'
      }
      */
      'Radius.Data/sqlServerDatabases': {
        kind: 'bicep'
        source: 'mcr.microsoft.com/bicep/avm/res/sql/server:0.21.4'
      }
      'Radius.Data/rabbitMQ': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/unused:latest' /* comment */ == '' ? 'mcr.microsoft.com/bicep/avm/res/a:1.0.0' : 'mcr.microsoft.com/bicep/avm/res/sql/server:0.21.4'
      }
      'Radius.Data/postgreSqlDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/postgresqldatabases:latest'
      }
    }
  }
}
EOF
    mkdir -p "$bin"
    # Registry fake: KEEP lists repositories that already have latest, BAD
    # names a repository whose SHA tag holds an unsigned build.
    cat >"$bin/oras" <<'EOF'
#!/bin/bash
set -euo pipefail
echo "$*" >>"$ORAS_LOG"
case "$1" in
repo)
    if [[ -n "${ORAS_FAIL_LISTING:-}" && "$3" == *"/$ORAS_FAIL_LISTING" ]]; then
        echo "Error: HTTP 503 service unavailable" >&2
        exit 1
    fi
    if grep -Fxq "${3##*/}" <<<"${KEEP:-}"; then echo '{"tags":["edge","latest"]}'; else echo '{"tags":["edge"]}'; fi
    ;;
resolve)
    if [[ "$2" == *:latest ]] && ! grep -q "^tag ${2%:latest}@" "$ORAS_LOG"; then
        echo "$2: not found" >&2
        exit 1
    fi
    if [[ -n "${BAD:-}" && "$2" == *"/$BAD:"* ]]; then
        printf 'sha256:%s\n' "$(printf 'c%.0s' {1..64})"
    else
        printf 'sha256:%s\n' "$(printf 'b%.0s' {1..64})"
    fi
    ;;
tag) ;;
*) exit 1 ;;
esac
EOF
    # Attestation fake: the signed inventory for every in-repo image.
    cat >"$bin/gh" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ "$1 $2" == "attestation verify" && -z "${GH_FAIL:-}" && "$(cat "$3")" == "$SOURCE_SHA" ]] || exit 1
[[ "$*" == *"--source-ref refs/heads/main --source-digest $SOURCE_SHA --signer-digest $SOURCE_SHA "* ]] || exit 1
locator="$(sha256sum <"$3")"
jq -n --arg loc "${locator%% *}" --arg d "$(printf 'b%.0s' {1..64})" '[{verificationResult:{statement:{subject:(
    [{name:"recipe-source.txt",digest:{sha256:$loc}}] +
    (["kube-recipes/containers","aws-eks-recipes/models","kube-recipes/postgresqldatabases"] |
        map({name:("ghcr.io/radius-project/" + .), digest:{sha256:$d}})))}}}]'
EOF
    cat >"$checker" <<EOF
#!/bin/bash
echo "\$1" >>"$checked"
[[ "\$1" != *:latest ]] || grep -q "^tag \${1%:latest}@" "$log" || grep -Fxq "\${1%:latest}" <<<"\${KEEP_PATHS:-}" || exit 10
[[ "\$1" != *"\${MISSING_SOURCE:-unset}"* ]] || exit 10
EOF
    chmod +x "$bin/oras" "$bin/gh" "$checker"
    want_repos=$'ghcr.io/radius-project/aws-eks-recipes/models\nghcr.io/radius-project/kube-recipes/containers\nghcr.io/radius-project/kube-recipes/postgresqldatabases'
    run=(env PATH="$bin:$PATH" ORAS_LOG="$log" CHECK_SOURCE_CMD="$checker" REPO_ROOT="$repo"
        RECIPE_PACK=widgets SOURCE_SHA="$sha" GITHUB_STEP_SUMMARY="$summary")
    reset_run() { : >"$log"; : >"$summary"; : >"$checked"; }
    no_tags() {
        if grep -q '^tag ' "$log"; then
            fail "$1"
        fi
    }

    # Only direct entry sources reach ORAS; a dry run checks the whole pack
    # through the SHA tags and writes nothing.
    reset_run
    "${run[@]}" DRY_RUN=true bash "$BOOTSTRAP_SCRIPT" 2>"$err" || fail "dry-run bootstrap failed: $(cat "$err")"
    assert_eq "$want_repos" "$(sed -n 's/^repo tags \([^ ]*\) .*/\1/p' "$log" | sort -u)" "bootstrap image selection"
    no_tags "dry-run bootstrap wrote a tag"
    grep -Fq "mcr.microsoft.com/bicep/avm/res/sql/server:0.21.4" "$checked" ||
        fail "dry run did not check the external source"
    grep -Fq "PLANNED  ghcr.io/radius-project/aws-eks-recipes/models:latest (latest will be created from $sha)" "$err" ||
        fail "dry run did not report the planned source"
    grep -Fq "* would create \`ghcr.io/radius-project/kube-recipes/containers:latest\`" "$summary" ||
        fail "dry-run summary did not list the planned tag"

    reset_run
    "${run[@]}" bash "$BOOTSTRAP_SCRIPT" 2>"$err" || fail "bootstrap failed: $(cat "$err")"
    assert_eq "$want_repos" "$(sed -n 's/^tag \([^@]*\)@sha256:[0-9a-f]* latest$/\1/p' "$log")" \
        "bootstrap latest writes"
    grep -Fq "* created \`ghcr.io/radius-project/aws-eks-recipes/models:latest\`" "$summary" ||
        fail "summary did not list the created tag"

    # Nothing is written while any source in the pack fails its check.
    reset_run
    if "${run[@]}" MISSING_SOURCE=sql/server bash "$BOOTSTRAP_SCRIPT" >/dev/null 2>&1; then
        fail "bootstrap passed with a missing external source"
    fi
    no_tags "bootstrap wrote latest while an external source was missing"

    # An image kept for its existing latest isn't planned, so losing that latest
    # is reported as missing rather than as a planned creation.
    reset_run
    if "${run[@]}" KEEP=containers DRY_RUN=true bash "$BOOTSTRAP_SCRIPT" >/dev/null 2>"$err"; then
        fail "bootstrap passed when a kept latest did not resolve"
    fi
    grep -q '^MISSING  ghcr.io/radius-project/kube-recipes/containers:latest' "$err" ||
        fail "a kept image without latest was not reported as missing"
    reset_run
    "${run[@]}" KEEP=containers KEEP_PATHS=ghcr.io/radius-project/kube-recipes/containers bash "$BOOTSTRAP_SCRIPT" \
        >/dev/null 2>&1 || fail "bootstrap failed with a kept latest"
    if grep -q '^tag ghcr.io/radius-project/kube-recipes/containers@' "$log"; then
        fail "bootstrap moved an existing latest"
    fi

    # A SHA tag that doesn't hold the signed build fails before any write and
    # says so in the summary.
    reset_run
    if "${run[@]}" BAD=postgresqldatabases bash "$BOOTSTRAP_SCRIPT" >/dev/null 2>"$err"; then
        fail "bootstrap passed with an unsigned SHA tag"
    fi
    no_tags "bootstrap wrote latest with an unsigned SHA tag"
    grep -q "not the signed digest" "$err" || fail "unsigned SHA tag was not reported"
    grep -q "^Failed; see the step log. Rerun this workflow run" "$summary" ||
        fail "summary did not report the failure"

    for invalid in GH_FAIL=1 ORAS_FAIL_LISTING=models DRY_RUN=True DRY_RUN=1 DRY_RUN=; do
        reset_run
        if "${run[@]}" "$invalid" bash "$BOOTSTRAP_SCRIPT" >/dev/null 2>&1; then
            fail "bootstrap passed with $invalid"
        fi
        no_tags "bootstrap wrote latest with $invalid"
        if [[ "$invalid" == DRY_RUN=* && -s "$log" ]]; then
            fail "bootstrap called the registry with $invalid"
        fi
    done

    # A template that fails to parse after a valid entry stops before ORAS.
    cp "$pack" "$TEST_ROOT/widgets.bicep.orig"
    printf "%s\n" "param broken string = 'unterminated" >>"$pack"
    reset_run
    if "${run[@]}" bash "$BOOTSTRAP_SCRIPT" >/dev/null 2>"$err"; then
        fail "bootstrap passed with a partial source listing"
    fi
    [[ ! -s "$log" ]] || fail "bootstrap called the registry after a partial source listing"
    grep -Fq "could not read the Recipe sources of the 'widgets' pack" "$err" ||
        fail "partial source listing was not reported"
    if REPO_ROOT="$repo" RECIPE_PACK=widgets CHECK_SOURCE_CMD="$checker" \
        bash "$SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "source check passed with a partial source listing"
    fi

    # A pack without in-repo :latest sources still gets the whole-pack check.
    printf '%s\n' "resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {" \
        "  properties: { recipes: { 'Radius.Data/sqlServerDatabases': {" \
        "    source: 'mcr.microsoft.com/bicep/avm/res/sql/server:0.21.4'" "  } } }" "}" >"$pack"
    reset_run
    "${run[@]}" bash "$BOOTSTRAP_SCRIPT" 2>/dev/null || fail "bootstrap failed for a pack without in-repo :latest sources"
    [[ ! -s "$log" ]] || fail "bootstrap called the registry for a pack without in-repo :latest sources"
    [[ -s "$checked" ]] || fail "bootstrap skipped the pack check for a pack without in-repo :latest sources"
    cp "$TEST_ROOT/widgets.bicep.orig" "$pack"

    # The source check stays strict unless the bootstrap names the planned images.
    cat >"$checker" <<'EOF'
#!/bin/bash
[[ "$1" != *:latest ]] || exit 10
EOF
    if REPO_ROOT="$repo" RECIPE_PACK=widgets CHECK_SOURCE_CMD="$checker" PLANNED_LATEST_SHA="$sha" \
        bash "$SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "source check accepted a missing :latest that is not planned"
    fi
    REPO_ROOT="$repo" RECIPE_PACK=widgets CHECK_SOURCE_CMD="$checker" PLANNED_LATEST_SHA="$sha" \
        PLANNED_REPOSITORIES="$want_repos" bash "$SOURCES_SCRIPT" >/dev/null 2>"$err" ||
        fail "source check rejected planned :latest sources: $(cat "$err")"
    grep -Fxq "3 more have no latest yet; it will be created from $sha." "$err" ||
        fail "summary did not count planned sources"
    if REPO_ROOT="$repo" RECIPE_PACK=widgets CHECK_SOURCE_CMD="$checker" PLANNED_LATEST_SHA=main \
        PLANNED_REPOSITORIES="$want_repos" bash "$SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "source check accepted a planned commit that is not a full SHA"
    fi

    # Workflow contract: only a real release on main can write packages, under
    # the lock shared with publish-bicep-recipes.yaml, and the release waits
    # for the bootstrap or the read-only preview.
    local job
    for job in $(yq -r '.jobs | to_entries[] | select(.value.permissions.packages == "write") | .key' "$PACK_WORKFLOW"); do
        yq -r ".jobs.\"$job\".if" "$PACK_WORKFLOW" | grep -Fq '!inputs.dry_run' ||
            fail "job $job can write packages during a dry run"
        yq -r ".jobs.\"$job\".if" "$PACK_WORKFLOW" | grep -Fq "github.ref == 'refs/heads/main'" ||
            fail "job $job can write packages from a branch"
    done
    assert_eq "bootstrap-latest" \
        "$(yq -r '.jobs | to_entries[] | select(.value.permissions.packages == "write") | .key' "$PACK_WORKFLOW")" \
        "jobs with package write permission"
    yq -r '.jobs.preview-latest.if' "$PACK_WORKFLOW" | grep -Fq 'inputs.dry_run' ||
        fail "the read-only preview must run for dry runs"
    assert_eq "publish-bicep-recipes max" \
        "$(yq -r '.jobs.bootstrap-latest.concurrency | .group + " " + .queue' "$PACK_WORKFLOW")" \
        "latest bootstrap concurrency"
    assert_eq "publish-bicep-recipes max" "$(yq -r '.concurrency | .group + " " + .queue' "$PUBLISH_WORKFLOW")" \
        "publish-bicep-recipes concurrency"
    for job in preview-latest bootstrap-latest; do
        assert_eq $'./.github/scripts/release/next-version.sh\n./.github/scripts/release/bootstrap-recipe-pack-latest.sh' \
            "$(yq -r ".jobs.\"$job\".steps[] | select(.run) | .run" "$PACK_WORKFLOW")" "$job steps"
    done
    assert_eq "check preview-latest bootstrap-latest" "$(yq -r '.jobs.release.needs | join(" ")' "$PACK_WORKFLOW")" \
        "release job dependencies"
    # shellcheck disable=SC2016 # Literal workflow expression.
    assert_eq '${{ !inputs.dry_run }}' \
        "$(yq -r '.jobs.release.steps[] | select(.name == "Verify Recipe sources resolve") | .if' "$PACK_WORKFLOW")" \
        "release source check runs after real bootstraps only"
}

# Only a plain string that is the whole `source` value of an entry directly
# under a recipePacks resource's `properties.recipes` is a Recipe source.
test_recipe_pack_source_parser() {
    local parser="${REPO_ROOT}/.github/scripts/release/recipe-pack-sources.awk" file="$TEST_ROOT/parse.bicep"
    local entry="'Radius.Data/redisCaches': {"
    parse() {
        printf '%s\n' "$@" >"$file"
        awk -f "$parser" "$file" 2>/dev/null
    }
    pack() {
        parse "@description('Has // and \\' inside')" "resource p 'Radius.Core/recipePacks@2025-08-01-preview' = {" \
            "  properties: {" "    recipes: {" "      $entry" "$@" "      }" "    }" "  }" "}"
    }
    assert_eq "a:latest" "$(pack "        source: 'a:latest' // trailing comment")" "plain source"
    assert_eq "" "$(pack "        source: 'a:latest' == x ? 'b' : 'c'")" "expression source"
    # shellcheck disable=SC2016 # Literal Bicep interpolation.
    assert_eq "" "$(pack '        source: '"'"'a:${tag}'"'")" "interpolated source"
    assert_eq "" "$(pack "        source: x ? 'a:latest' : 'b:latest'")" "ternary source"
    if pack "        source: 'a\\u{3a}latest'" >/dev/null; then fail "parser accepted an escaped source"; fi
    if pack "        source: '''a:latest" "b:latest'''" >/dev/null; then fail "parser accepted a multi-line source"; fi
    if pack "        source: 'a:latest'" "        params: toLower('x'" >/dev/null; then
        fail "parser accepted unbalanced parentheses"
    fi
    assert_eq "" "$(parse "var x = format('Radius.Core/recipePacks@{0}', {" "  properties: { recipes: { $entry" \
        "    source: 'a:latest'" "  } } }" "})")" "recipePacks string outside a resource declaration"
    assert_eq "" "$(parse "resource p 'Radius.Core/environments@2025-08-01-preview' = {" \
        "  properties: { recipes: { $entry" "    source: 'a:latest'" "  } } }" "}")" "other resource type"
    # Comments are whitespace: a value ends only where Bicep ends it.
    assert_eq "" "$(pack "        source: 'u:latest' /* comment */ == '' ? 'a:1' : 'b:1'")" "block comment inside an expression"
    assert_eq "" "$(pack "        source: 'u:latest' /* comment" "        */ == '' ? 'a:1' : 'b:1'")" \
        "multi-line block comment inside an expression"
    assert_eq "" "$(pack "        source: 'u:latest' // comment" "          ? 'a:1'" "          : 'b:1'")" \
        "ternary continued on the next line"
    assert_eq "" "$(pack "        source: x" "          ? 'u:latest'" "          : 'b:1'")" "multi-line ternary branch"
    assert_eq "a:1 b:1" "$(pack "        kind: '/* not a comment'" "        source: 'a:1' // '*/'" "      }" \
        "      'Radius.Data/mySqlDatabases': {" "        source: 'b:1' /* '//' */" | tr '\n' ' ' | sed 's/ $//')" \
        "comment markers in strings and comments"
    assert_eq "a:1 b:1" "$(parse "resource p 'Radius.Core/recipePacks@2025-08-01-preview' = {" \
        "  properties: { recipes: { $entry source: 'a:1', kind: 'bicep' }, 'Radius.Data/x': { source: 'b:1' } } }" "}" |
        tr '\n' ' ' | sed 's/ $//')" "single-line entries"
    assert_eq "a:1" "$(parse "resource /* c */ p 'Radius.Core/recipePacks@2025-08-01-preview' = /* c */ if /* c */ (a && !empty(b)) {" \
        "  properties: { recipes: { $entry" "    source: 'a:1'" "  } } }" "}")" "conditional declaration"
    # Forms whose sources can't be read literally fail instead of being skipped.
    if parse "resource p 'Radius.Core/recipePacks@2025-08-01-preview' = [for x in xs: {" \
        "  properties: { recipes: { $entry" "    source: 'a:1'" "  } } }" "}]" >/dev/null; then
        fail "parser accepted a resource loop of Recipe Packs"
    fi
    if parse "resource p 'Radius.Core/recipePacks@2025-08-01-preview' = {" "  properties: {" "    recipes: r" "  }" "}" \
        >/dev/null; then
        fail "parser accepted a recipes variable"
    fi
    if pack "        x: 1" "      }" "      'Radius.Data/x': union({ source: 'a:1' }, {})" "      'Radius.Data/y': {" >/dev/null; then
        fail "parser accepted a recipe entry expression"
    fi
    if parse "resource p 'Radius.Core/recipePacks@2025-08-01-preview' = {" "  properties: union({}, {})" "}" >/dev/null; then
        fail "parser accepted a properties expression"
    fi
    if pack "        x: 1" "      }" "      'Radius.Data/x': [" "      ]" "      'Radius.Data/y': {" >/dev/null; then
        fail "parser accepted a recipe entry array"
    fi
}

test_recipe_pack_release_is_synced() {
    local repo="$TEST_ROOT/recipe-pack-sync" output="$TEST_ROOT/recipe-pack-sync.out" payload
    create_recipe_pack_repo "$repo" "kubernetes"

    REPO_ROOT="$repo" EVENT_NAME=release RELEASE_TAG="recipe-pack/kubernetes/v0.1.0" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "0" "$(output_value "$output" namespace_count)" "recipe pack release namespace count"
    assert_eq "1" "$(output_value "$output" recipe_pack_count)" "recipe pack release pack count"
    assert_eq "kubernetes" "$(output_value "$output" affected_recipe_packs)" "recipe pack release affected pack"

    payload="$(output_value "$output" payload)"
    assert_eq '[{"name":"kubernetes","ref":"recipe-pack/kubernetes/v0.1.0"}]' \
        "$(jq -c '.recipe_packs' <<<"$payload")" "recipe pack release payload pins"
    assert_eq "[]" "$(jq -c '.namespaces' <<<"$payload")" "recipe pack release payload namespaces"

    : >"$output"
    REPO_ROOT="$repo" EVENT_NAME=release RELEASE_TAG="recipe-pack/does-not-exist/v0.1.0" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "0" "$(output_value "$output" unit_count)" "unknown recipe pack unit count"
    assert_eq "unknown-recipe-pack" "$(output_value "$output" reason)" "unknown recipe pack skip reason"
}

test_repo_wide_release_covers_all_units() {
    local repo="$TEST_ROOT/repo-wide" output="$TEST_ROOT/repo-wide.out" payload
    create_repo "$repo" "Data"
    mkdir -p "$repo/recipe-packs/kubernetes"
    echo "extension radius" >"$repo/recipe-packs/kubernetes/default-recipepack.bicep"
    git -C "$repo" add .
    git -C "$repo" commit -q -m "add kubernetes recipe pack"

    REPO_ROOT="$repo" EVENT_NAME=release RELEASE_TAG="v0.1.0" \
        GITHUB_OUTPUT="$output" bash "$SYNC_SCRIPT" >/dev/null 2>&1
    assert_eq "2" "$(output_value "$output" unit_count)" "repo-wide release unit count"
    assert_eq "Radius.Data" "$(output_value "$output" affected)" "repo-wide release namespaces"
    assert_eq "kubernetes" "$(output_value "$output" affected_recipe_packs)" "repo-wide release recipe packs"

    # Radius reads `name` and accepts `namespace` as a legacy alias; both must
    # be present so one payload works with either consumer version.
    payload="$(output_value "$output" payload)"
    assert_eq "Radius.Data" "$(jq -r '.namespaces[0].name' <<<"$payload")" "repo-wide namespace name"
    assert_eq "Radius.Data" "$(jq -r '.namespaces[0].namespace' <<<"$payload")" "repo-wide namespace alias"
}

test_release_change_detection() {
    local repo="$TEST_ROOT/changes" output="$TEST_ROOT/changes.out"
    create_repo "$repo" "Data"
    commit_file "$repo" "recipe-packs/kubernetes/default-recipepack.bicep" \
        "extension radius" "add kubernetes recipe pack"

    # Never released: there is always something to publish.
    detect_changes "$repo" "$output" NAMESPACE Radius.Data
    assert_eq "true" "$(output_value "$output" changed)" "unreleased namespace changed"
    assert_eq "no-previous-release" "$(output_value "$output" reason)" "unreleased namespace reason"
    assert_eq "none" "$(output_value "$output" previous_tag)" "unreleased namespace baseline"
    # A first release publishes the whole scope, so reporting "0 files" would
    # contradict the `changed=true` it just emitted.
    assert_eq "1" "$(output_value "$output" count)" "unreleased namespace file count"

    git -C "$repo" tag "Radius.Data/v0.1.0"
    git -C "$repo" tag "recipe-pack/kubernetes/v0.1.0"

    # Released at this very commit: nothing new to publish.
    detect_changes "$repo" "$output" NAMESPACE Radius.Data
    assert_eq "false" "$(output_value "$output" changed)" "released namespace changed"
    assert_eq "no-changes" "$(output_value "$output" reason)" "released namespace reason"
    assert_eq "Radius.Data/v0.1.0" "$(output_value "$output" previous_tag)" "released namespace baseline"

    # Test applications never ship, so they are not a reason to release.
    commit_file "$repo" "Data/widgets/test/app.bicep" "extension radius" "add widget test app"
    detect_changes "$repo" "$output" NAMESPACE Radius.Data
    assert_eq "false" "$(output_value "$output" changed)" "test-only change changed"

    # A recipe does ship: it is published under the release commit's SHA.
    commit_file "$repo" "Data/widgets/recipes/kubernetes/bicep/widget.bicep" \
        "param context object" "add widget recipe"
    detect_changes "$repo" "$output" NAMESPACE Radius.Data
    assert_eq "true" "$(output_value "$output" changed)" "recipe change changed"
    assert_eq "1" "$(output_value "$output" count)" "recipe change file count"

    # Independent lifecycles: namespace churn must not release the recipe pack.
    detect_changes "$repo" "$output" RECIPE_PACK kubernetes
    assert_eq "false" "$(output_value "$output" changed)" "unrelated namespace change changed the pack"

    commit_file "$repo" "recipe-packs/kubernetes/default-recipepack.bicep" \
        "extension radius // updated" "update kubernetes recipe pack"
    detect_changes "$repo" "$output" RECIPE_PACK kubernetes
    assert_eq "true" "$(output_value "$output" changed)" "recipe pack change changed"

    # A reverted change leaves nothing to publish, even though commits exist.
    local pack_repo="$TEST_ROOT/changes-revert" pack_output="$TEST_ROOT/changes-revert.out"
    create_recipe_pack_repo "$pack_repo" "azure"
    git -C "$pack_repo" tag "recipe-pack/azure/v0.1.0"
    commit_file "$pack_repo" "recipe-packs/azure/default-recipepack.bicep" \
        "extension radius // temporary" "tweak azure recipe pack"
    commit_file "$pack_repo" "recipe-packs/azure/default-recipepack.bicep" \
        "extension radius" "revert azure recipe pack tweak"
    detect_changes "$pack_repo" "$pack_output" RECIPE_PACK azure
    assert_eq "false" "$(output_value "$pack_output" changed)" "reverted change changed"

    # Prereleases are staging artifacts, so they are never the baseline --
    # promoting one to a stable release must not be blocked.
    git -C "$repo" tag "Radius.Data/v0.2.0-rc.1"
    detect_changes "$repo" "$output" NAMESPACE Radius.Data
    assert_eq "Radius.Data/v0.1.0" "$(output_value "$output" previous_tag)" "prerelease used as baseline"
    assert_eq "true" "$(output_value "$output" changed)" "prerelease promotion changed"

    # A baseline this checkout cannot resolve fails open, and the count still
    # describes the release scope instead of claiming nothing changed. The tag
    # points at a blob, which stands in for any baseline that will not peel to a
    # commit (shallow clone, deleted or unfetched tag).
    local broken="$TEST_ROOT/changes-unreachable" broken_output="$TEST_ROOT/changes-unreachable.out" blob
    create_repo "$broken" "Data"
    blob="$(git -C "$broken" hash-object -w --stdin <<<"not a commit")"
    git -C "$broken" update-ref "refs/tags/Radius.Data/v0.1.0" "$blob"
    detect_changes "$broken" "$broken_output" NAMESPACE Radius.Data
    assert_eq "true" "$(output_value "$broken_output" changed)" "unreachable baseline changed"
    assert_eq "previous-release-unreachable" "$(output_value "$broken_output" reason)" "unreachable baseline reason"
    assert_eq "1" "$(output_value "$broken_output" count)" "unreachable baseline file count"
}

test_recipe_tags() {
    local sha="0123456789abcdef0123456789abcdef01234567"

    # The commit SHA is unconditional: Radius pins a namespace to a SHA and
    # reuses it verbatim as the recipe's OCI tag, so every publish must produce
    # that tag no matter which channel triggered it.
    assert_eq "$sha edge" "$(COMMIT_SHA="$sha" bash "$TAGS_SCRIPT")" "edge tags"
    assert_eq "$sha 0.51.0" \
        "$(COMMIT_SHA="$sha" RELEASE_VERSION=0.51.0 bash "$TAGS_SCRIPT")" "stable release tags"
    assert_eq "$sha 0.51.0-rc.1" \
        "$(COMMIT_SHA="$sha" RELEASE_VERSION=0.51.0-rc.1 bash "$TAGS_SCRIPT")" "prerelease tags"
    assert_eq "$sha" \
        "$(COMMIT_SHA="$sha" PIN_ONLY=true bash "$TAGS_SCRIPT")" "pin-only tags"

    # An abbreviated or uppercase SHA would never match the pin Radius records.
    for bad in "${sha:0:7}" "${sha^^}" "" "not-a-sha"; do
        if COMMIT_SHA="$bad" bash "$TAGS_SCRIPT" >/dev/null 2>&1; then
            fail "invalid commit SHA '$bad' was accepted"
        fi
    done

    for bad in v0.51.0 01.2.3 1.02.3 1.2.03 1.2 1.2.3-rc.01 "edge latest"; do
        if COMMIT_SHA="$sha" RELEASE_VERSION="$bad" bash "$TAGS_SCRIPT" >/dev/null 2>&1; then
            fail "invalid recipe release version '$bad' was accepted"
        fi
    done
}

# Release publishes record each pushed digest, without its tag, so the workflow
# can sign build provenance for exactly what it published.
test_recipe_publication_subjects() {
    local bin="$TEST_ROOT/publish-bin" subjects="$TEST_ROOT/publish-subjects"
    local digest sha="0123456789abcdef0123456789abcdef01234567"
    digest="$(printf 'a%.0s' {1..64})"
    mkdir -p "$bin" "$subjects"
    cat >"$bin/rad" <<'EOF'
#!/bin/bash
set -euo pipefail
while (($#)); do
    if [[ "$1" == --target ]]; then
        target="${2#br:}"
        printf 'Pushed to %s@sha256:%s\n' "${target%:*}" "$TEST_RECIPE_DIGEST"
        exit
    fi
    shift
done
exit 1
EOF
    printf '#!/bin/bash\necho "sha256:%s"\n' "$digest" >"$bin/oras"
    chmod +x "$bin/rad" "$bin/oras"

    PATH="$bin:$PATH" TEST_RECIPE_DIGEST="$digest" \
        REGISTRY=ghcr.io/example/kube-recipes TAGS="$sha 0.51.0" \
        bash "$PUBLISH_SCRIPT" demo demo.bicep >/dev/null
    [[ -z "$(ls -A "$subjects")" ]] || fail "subjects were recorded for an unattested publish"

    PATH="$bin:$PATH" TEST_RECIPE_DIGEST="$digest" \
        REGISTRY=ghcr.io/example/kube-recipes TAGS="$sha 0.51.0" \
        RECIPE_SUBJECTS_DIR="$subjects" bash "$PUBLISH_SCRIPT" demo demo.bicep >/dev/null
    assert_eq "${digest}  ghcr.io/example/kube-recipes/demo" "$(sort -u "$subjects"/*)" \
        "recorded recipe subjects"

    printf '#!/bin/bash\necho "sha256:%s"\n' "${digest:0:12}" >"$bin/oras"
    if PATH="$bin:$PATH" TEST_RECIPE_DIGEST="$digest" \
        REGISTRY=ghcr.io/example/kube-recipes TAGS="$sha" \
        RECIPE_SUBJECTS_DIR="$subjects" bash "$PUBLISH_SCRIPT" demo demo.bicep >/dev/null 2>&1; then
        fail "an invalid recipe digest was recorded"
    fi
}

# A Radius release pins each namespace and Recipe Pack to a commit. The release
# candidate tests restore exactly those revisions, drop anything unpinned, and
# point repo-owned Recipe sources at the published commit-SHA tag.
test_release_candidate_sources() {
    local repo="$TEST_ROOT/rc-sources" defaults="$TEST_ROOT/rc-defaults.yaml" pinned pack bad
    create_repo "$repo" "Data"
    mkdir -p "$repo/recipe-packs/legacy"
    cat >"$repo/recipe-packs/legacy/pack.bicep" <<'EOF'
resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'legacy'
  properties: {
    recipes: {
      'Radius.Data/widgets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/widgets:latest'
      }
      'Radius.Data/gadgets': {
        kind: 'bicep'
        source: 'mcr.microsoft.com/bicep/avm/res/gadget:0.1.0'
      }
    }
  }
}
EOF
    git -C "$repo" add -A
    git -C "$repo" commit -q -m "add legacy pack"
    pinned="$(git -C "$repo" rev-parse HEAD)"

    # Unreleased work on top of the pinned commit.
    commit_file "$repo" "Data/widgets/unreleased.txt" "new" "add unreleased file"
    commit_file "$repo" "Extra/things/things.yaml" "namespace: Radius.Extra
types:
  things: {}" "add unreleased namespace"
    git -C "$repo" rm -q -r recipe-packs/legacy
    commit_file "$repo" "recipe-packs/current/pack.bicep" "extension radius" "rename pack"
    printf 'local change\n' >>"$repo/Data/widgets/widget.yaml"

    # Valid pins, so each negative case below fails only on its own guard.
    write_valid_defaults() {
        cat >"$defaults" <<EOF
resourceTypes:
  - name: Radius.Data
    repo: github.com/radius-project/resource-types-contrib
    ref: ${pinned}
recipePacks:
  - name: legacy
    repo: github.com/radius-project/resource-types-contrib
    ref: ${pinned}
EOF
    }
    reset_rc_repo() {
        git -C "$repo" checkout -q -- . && git -C "$repo" clean -q -fd
    }

    write_valid_defaults
    : >"$TEST_ROOT/rc.out"
    REPO_ROOT="$repo" RADIUS_VERSION=v0.62.0-rc1 DEFAULTS_FILE="$defaults" \
        GITHUB_OUTPUT="$TEST_ROOT/rc.out" bash "$RC_SOURCES_SCRIPT" >/dev/null 2>&1 ||
        fail "release candidate sources could not be prepared"

    assert_eq "0.62.0-rc1" "$(output_value "$TEST_ROOT/rc.out" radius_version)" "normalized Radius version"
    assert_eq "v0.62.0-rc1" "$(output_value "$TEST_ROOT/rc.out" radius_tag)" "Radius tag"
    git -C "$repo" show "${pinned}:Data/widgets/widget.yaml" | cmp -s - "$repo/Data/widgets/widget.yaml" ||
        fail "pinned namespace manifest was not restored"
    [[ ! -e "$repo/Data/widgets/unreleased.txt" ]] || fail "unreleased namespace file was kept"
    [[ ! -e "$repo/Extra" ]] || fail "unpinned namespace was kept"
    [[ ! -e "$repo/recipe-packs/current" ]] || fail "unpinned Recipe Pack was kept"
    pack="$repo/recipe-packs/legacy/pack.bicep"
    grep -Fq "source: 'ghcr.io/radius-project/kube-recipes/widgets:${pinned}'" "$pack" ||
        fail "repo-owned Recipe source was not pinned to the namespace commit"
    grep -Fq "source: 'mcr.microsoft.com/bicep/avm/res/gadget:0.1.0'" "$pack" ||
        fail "external Recipe source was changed"

    # A released rad cannot resolve a repo-owned source whose namespace is not
    # pinned, so preparing the sources fails too.
    reset_rc_repo
    cat >"$defaults" <<EOF
resourceTypes:
  - name: Radius.Extra
    repo: github.com/radius-project/resource-types-contrib
    ref: $(git -C "$repo" rev-parse HEAD)
recipePacks:
  - name: legacy
    repo: github.com/radius-project/resource-types-contrib
    ref: ${pinned}
EOF
    if REPO_ROOT="$repo" RADIUS_VERSION=0.62.0-rc1 DEFAULTS_FILE="$defaults" \
        bash "$RC_SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "a repo-owned Recipe source with an unpinned namespace was accepted"
    fi

    # Control: the valid pins still succeed on the reset tree, so the negative
    # cases below fail only because of the change each one makes.
    reset_rc_repo
    write_valid_defaults
    REPO_ROOT="$repo" RADIUS_VERSION=0.62.0-rc1 DEFAULTS_FILE="$defaults" \
        bash "$RC_SOURCES_SCRIPT" >/dev/null 2>&1 ||
        fail "valid pins were rejected after reset"

    # Only the Recipe Pack pin points at another repository.
    reset_rc_repo
    write_valid_defaults
    sed -i '/^recipePacks:/,$ s#github.com/radius-project/resource-types-contrib#github.com/example/fork#' "$defaults"
    if REPO_ROOT="$repo" RADIUS_VERSION=0.62.0-rc1 DEFAULTS_FILE="$defaults" \
        bash "$RC_SOURCES_SCRIPT" >/dev/null 2>&1; then
        fail "a pin to another repository was accepted"
    fi

    reset_rc_repo
    write_valid_defaults
    for bad in edge latest 0.62 "0.62.0 rc1"; do
        if REPO_ROOT="$repo" RADIUS_VERSION="$bad" DEFAULTS_FILE="$defaults" \
            bash "$RC_SOURCES_SCRIPT" >/dev/null 2>&1; then
            fail "invalid Radius version '$bad' was accepted"
        fi
    done
}

command -v jq >/dev/null 2>&1 || fail "jq is required"
test_release_notification_guards
test_edge_fallback_until_stable_release
test_edge_fallback_push_transitions
test_recipe_publication_requires_main
test_parallel_recipe_builds_use_a_restored_cache
test_namespace_release_choices
test_prerelease_labels
test_recipe_pack_versioning
test_recipe_pack_bundle
test_recipe_pack_sources_must_resolve
test_pinned_git_recipe_sources
test_recipe_pack_source_parser
test_recipe_pack_latest_bootstrap
test_recipe_pack_release_is_synced
test_repo_wide_release_covers_all_units
test_release_change_detection
test_recipe_tags
test_recipe_publication_subjects
bash "${REPO_ROOT}/.github/scripts/tests/test-recipe-oci.sh"
bash "${REPO_ROOT}/.github/scripts/tests/test-final-recipe-release.sh"
test_release_candidate_sources
echo "Release automation tests passed"
