#!/bin/bash

# Offline OCI publication tests using only Bash and jq.
set -euo pipefail
SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$SCRIPTS/recipe-oci.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/recipe-oci-tests-XXXXXX")"
trap 'rm -rf "$TEST_ROOT"' EXIT
REPOSITORY=ghcr.io/example/recipes/demo
SOURCE=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
DIGEST="sha256:$(printf '1%.0s' {1..64})"
OLDER="sha256:$(printf '2%.0s' {1..64})"
NEWER="sha256:$(printf '3%.0s' {1..64})"
CASES=0

mkdir -p "$TEST_ROOT/bin"
cat >"$TEST_ROOT/bin/oras" <<'EOF'
#!/bin/bash
set -euo pipefail
state="${REGISTRY_STATE:?}"
tool="${0##*/}"
call="$(jq -cn --args '$ARGS.positional' -- "$tool" "$@")"
jq --argjson call "$call" '.calls += [$call]' "$state" >"$state.tmp"
mv "$state.tmp" "$state"
error() { echo "$*" >&2; exit 1; }
write_tag() {
    jq --arg ref "$1" --arg digest "$2" '.tags[$ref] = $digest' "$state" >"$state.tmp"
    mv "$state.tmp" "$state"
}
if [[ "$tool" == rad ]]; then
    if jq -e '.build_error == true' "$state" >/dev/null; then
        error "Bicep compilation failed"
    fi
    while (($#)); do
        if [[ "$1" == --target ]]; then
            target="${2#br:}"
            digest="$(jq -r '.build_digest' "$state")"
            write_tag "$target" "$(jq -r '.staged_digest // .build_digest' "$state")"
            jq -r --arg output "Pushed to ${target%:*}@$digest" \
                '.build_output // $output' "$state"
            exit
        fi
        shift
    done
    error "Missing publication target"
fi
case "${1:-}" in
resolve)
    if message="$(jq -er --arg ref "$2" '.resolve_errors[$ref] // empty' "$state")"; then
        error "$message"
    fi
    if digest="$(jq -er --arg ref "$2" '.tags[$ref] // empty' "$state")"; then
        echo "$digest"
    else
        error "Error response from registry: $2: not found"
    fi
    ;;
repo)
    [[ "${2:-} ${4:-} ${5:-}" == "tags --format json" ]] || error "Expected native ORAS --format json"
    if message="$(jq -er --arg repo "$3" '.list_errors[$repo] // .list_error // empty' "$state")"; then
        error "$message"
    fi
    if jq -e '.invalid_list == true' "$state" >/dev/null; then
        echo '{}'
    else
        listing="$(jq --arg prefix "$3:" '{tags: [.tags | keys[] | select(startswith($prefix)) | ltrimstr($prefix)]}' "$state")"
        # The registry rejects a repository that has never been pushed.
        jq -e '.tags != []' <<<"$listing" >/dev/null || error "Error response from registry: name unknown: $3"
        echo "$listing"
    fi
    # Another writer (a stable promotion) creates latest right after this listing.
    if digest="$(jq -er --arg repo "$3" '.latest_after_list[$repo] // empty' "$state")"; then
        write_tag "$3:latest" "$digest"
    fi
    ;;
tag)
    fault="$(jq -r '.tag_fault // empty' "$state")"
    [[ "$fault" != before ]] || error "Registry connection failed before write"
    repository="${2%@*}"
    digest="${2##*@}"
    shift 2
    for tag in "$@"; do write_tag "$repository:$tag" "$digest"; done
    [[ "$fault" != after ]] || error "Registry response lost after write"
    ;;
*) error "Unexpected invocation: $*" ;;
esac
EOF
cp "$TEST_ROOT/bin/oras" "$TEST_ROOT/bin/rad"
chmod +x "$TEST_ROOT/bin/oras" "$TEST_ROOT/bin/rad"
export PATH="$TEST_ROOT/bin:$PATH"

fail() {
    echo "FAIL ($CASE_NAME): $*" >&2
    exit 1
}
new_case() {
    CASE_NAME="$1"
    ((++CASES))
    CASE_ROOT="$TEST_ROOT/$CASES"
    mkdir "$CASE_ROOT"
    export REGISTRY_STATE="$CASE_ROOT/state.json"
    jq -n --arg digest "$DIGEST" '{tags:{}, calls:[], build_digest:$digest}' >"$REGISTRY_STATE"
    SUBJECTS="$CASE_ROOT/subjects.txt"
    printf '%s  %s\n' "${DIGEST#sha256:}" "$REPOSITORY" >"$SUBJECTS"
}
change() {
    jq "$@" "$REGISTRY_STATE" >"$REGISTRY_STATE.tmp"
    mv "$REGISTRY_STATE.tmp" "$REGISTRY_STATE"
}
seed() { change --arg ref "$REPOSITORY:$1" --arg digest "$2" ".tags[\$ref] = \$digest"; }
tag_is() {
    [[ "$(jq -r --arg ref "$REPOSITORY:$1" '.tags[$ref]' "$REGISTRY_STATE")" == "$2" ]] ||
        fail "unexpected digest for $1"
}
writes() { jq '[.calls[] | select(.[0] == "rad" or .[0:2] == ["oras","tag"])] | length' "$REGISTRY_STATE"; }
tag_writes() { jq '[.calls[] | select(.[0:2] == ["oras","tag"])] | length' "$REGISTRY_STATE"; }
run_helper() {
    if STDOUT="$(bash "$HELPER" "$@" 2>"$CASE_ROOT/stderr")"; then STATUS=0; else STATUS=$?; fi
    RESULT="$STDOUT$(<"$CASE_ROOT/stderr")"
}
publish() { run_helper publish recipe.bicep "$REPOSITORY" "$SOURCE" "$@"; }
promote() { run_helper promote "${1:-0.62.1}" "$SUBJECTS" "${2:-0.62}"; }
success() { [[ "$STATUS" == 0 ]] || fail "$RESULT"; }
failure() { [[ "$STATUS" != 0 && "$RESULT" == *"$1"* ]] || fail "expected failure '$1': $RESULT"; }
no_writes() { [[ "$(writes)" == 0 ]] || fail "unexpected registry writes"; }

new_case main
seed latest "$OLDER"
seed 0.62 "$OLDER"
publish edge
success
[[ "$STDOUT" == "$DIGEST" ]] || fail "publisher output must be one digest"
tag_is edge "$DIGEST"
tag_is latest "$OLDER"
tag_is 0.62 "$OLDER"
[[ "$(jq '[.calls[] | select(.[0] == "rad")] | length' "$REGISTRY_STATE")" == 1 ]] || fail "content built more than once"

new_case retry
publish "$SOURCE" 0.62.1
success
before="$(tag_writes)"
publish "$SOURCE" 0.62.1
success
[[ "$(tag_writes)" == "$before" ]] || fail "retry retagged identical content"
[[ "$(jq '[.calls[] | select(.[0] == "rad")] | length' "$REGISTRY_STATE")" == 2 ]] ||
    fail "retry trusted the source tag without rebuilding"

for tag in edge 0.62.1 "$SOURCE"; do
    new_case tampered_source
    seed "$SOURCE" "$OLDER"
    seed edge "$OLDER"
    seed latest "$OLDER"
    seed 0.62.1 "$OLDER"
    publish "$tag"
    failure "conflicting digest"
    [[ -z "$STDOUT" ]] || fail "unverified digest returned for attestation"
    [[ "$(tag_writes)" == 0 ]] || fail "tampered content was tagged"
    tag_is "$SOURCE" "$OLDER"
    tag_is edge "$OLDER"
    tag_is latest "$OLDER"
    tag_is 0.62.1 "$OLDER"
done

new_case staging_readback
change --arg digest "$OLDER" ".staged_digest = \$digest"
publish edge
failure "Staged recipe digest"
[[ -z "$STDOUT" && "$(tag_writes)" == 0 ]] ||
    fail "registry digest replaced the locally built digest"

for output in '' "Pushed to ghcr.io/untrusted/recipe@$DIGEST" \
    "Pushed to $REPOSITORY@sha256:1234" \
    "Pushed to $REPOSITORY@$DIGEST"$'\n'"Pushed to $REPOSITORY@$OLDER"; do
    new_case invalid_build_output
    change --arg output "$output" ".build_output = \$output"
    publish edge
    failure "build digest"
    [[ -z "$STDOUT" && "$(tag_writes)" == 0 ]] ||
        fail "invalid publisher output was trusted"
done

new_case immutable_conflict
seed "$SOURCE" "$DIGEST"
seed 0.62.1 "$OLDER"
publish 0.62.1
failure "conflicting digest"
[[ "$(tag_writes)" == 0 ]] || fail "immutable conflict changed a tag"
tag_is 0.62.1 "$OLDER"

for tag in latest 0.62 'bad tag' "$(printf 'a%.0s' {1..129})"; do
    new_case invalid_tag
    publish "$tag"
    [[ "$STATUS" != 0 ]] || fail "accepted $tag"
    no_writes
done

new_case source_identity
run_helper publish recipe.bicep "$REPOSITORY" short edge
failure "full source commit SHA"
no_writes

for message in 'manifest unknown: HTTP 401 unauthorized' \
    'manifest unknown: HTTP 403 forbidden' 'manifest unknown: denied' 'TLS handshake timeout'; do
    new_case lookup_failure
    change --arg ref "$REPOSITORY:$SOURCE" --arg message "$message" ".resolve_errors[\$ref] = \$message"
    publish edge
    failure "$message"
    no_writes
done

new_case reference_is_not_error_code
run_helper publish recipe.bicep "$REPOSITORY" "403${SOURCE:3}" edge
success
tag_is edge "$DIGEST"

new_case malformed_digest
seed "$SOURCE" sha256:1234
publish edge
failure "Invalid digest"
no_writes

new_case build_failure
seed "$SOURCE" "$DIGEST"
seed edge "$OLDER"
seed latest "$OLDER"
change '.build_error = true'
publish edge
failure "Bicep compilation failed"
tag_is edge "$OLDER"
tag_is latest "$OLDER"

new_case prerelease_staging
seed edge "$OLDER"
seed latest "$OLDER"
publish 0.63.0-rc.1
success
tag_is 0.63.0-rc.1 "$DIGEST"
tag_is edge "$OLDER"
tag_is latest "$OLDER"

new_case stable_promotion
seed 0.62.1 "$DIGEST"
seed latest "$OLDER"
seed 0.62 "$OLDER"
seed edge "$NEWER"
promote
success
tag_is latest "$DIGEST"
tag_is 0.62 "$DIGEST"
tag_is edge "$NEWER"
[[ "$(jq '[.calls[] | select(.[0] == "rad")] | length' "$REGISTRY_STATE")" == 0 ]] || fail "promotion rebuilt content"

new_case older_line
seed 0.62.1 "$DIGEST"
seed 0.63.0 "$NEWER"
seed latest "$NEWER"
seed 0.62 "$OLDER"
promote
success
tag_is latest "$NEWER"
tag_is 0.62 "$DIGEST"

new_case older_same_line
seed 0.62.1 "$DIGEST"
seed 0.62.2 "$NEWER"
seed latest "$NEWER"
seed 0.62 "$NEWER"
promote
success
no_writes
[[ "$RESULT" == *"newer version 0.62.2"* ]] || fail "missing skip reason"

new_case channel_boundary
seed 0.62.1 "$DIGEST"
seed 10.62.2 "$NEWER"
seed latest "$NEWER"
promote
success
tag_is 0.62 "$DIGEST"
tag_is latest "$NEWER"

new_case numeric_order
seed 0.62.10 "$DIGEST"
seed 0.62.9 "$OLDER"
seed 99.0.0-rc.1 "$NEWER"
seed Radius.Data/v99.0.0 "$NEWER"
promote 0.62.10 0.62
success
tag_is latest "$DIGEST"

new_case no_rc_promotion
promote 0.63.0-rc.1
failure "stable full version"
no_writes

new_case subject_digest
seed 0.62.1 "$OLDER"
promote
failure "Full-version digest changed"
no_writes

for subject in '' $'\n' 'invalid subject' "${DIGEST#sha256:}  $REPOSITORY extra"; do
    new_case invalid_subject
    printf '%s' "$subject" >"$SUBJECTS"
    promote
    [[ "$STATUS" != 0 ]] || fail "accepted malformed subjects"
    no_writes
done

new_case listing_failure
seed 0.62.1 "$DIGEST"
change '.list_error = "HTTP 403 forbidden"'
promote
failure "HTTP 403 forbidden"
no_writes

new_case malformed_listing
seed 0.62.1 "$DIGEST"
change '.invalid_list = true'
promote
failure "Invalid registry tag listing"
no_writes

new_case lost_response
seed 0.62.1 "$DIGEST"
change '.tag_fault = "after"'
promote
success
tag_is latest "$DIGEST"
before="$(writes)"
promote
success
[[ "$(writes)" == "$before" ]] || fail "reconciled retry wrote again"

new_case failed_write
seed 0.62.1 "$DIGEST"
seed latest "$OLDER"
seed 0.62 "$OLDER"
change '.tag_fault = "before"'
promote
failure "did not resolve"
tag_is latest "$OLDER"

new_case latest_only
seed 0.62.1 "$DIGEST"
run_helper promote 0.62.1 "$SUBJECTS"
success
tag_is latest "$DIGEST"
jq -e --arg ref "$REPOSITORY:0.62" '.tags | has($ref) | not' "$REGISTRY_STATE" >/dev/null ||
    fail "modern promotion created a channel alias"

new_case publisher_rejects_tampered_subject
seed "$SOURCE" "$OLDER"
mkdir "$CASE_ROOT/subjects"
if REGISTRY="${REPOSITORY%/*}" TAGS="$SOURCE" RECIPE_SUBJECTS_DIR="$CASE_ROOT/subjects" \
    bash "$SCRIPTS/publish-bicep-recipe.sh" demo recipe.bicep >"$CASE_ROOT/output" 2>&1; then
    fail "pin-only publisher accepted substituted source content"
fi
grep -Fq 'conflicting digest' "$CASE_ROOT/output" || fail "wrong rejection reason"
[[ -z "$(ls -A "$CASE_ROOT/subjects")" ]] ||
    fail "unverified content was recorded for attestation"

# Final promotion checks the entire frozen inventory before writing. It uses
# only OCI digests, including when a retry reconciles a partial publication.
REPOSITORY='ghcr.io/radius-project/kube-recipes/demo'
other='ghcr.io/radius-project/azure-aci-recipes/demo'
new_case frozen_promotion
seed "$SOURCE" "$DIGEST"
seed edge "$NEWER"
seed latest "$OLDER"
seed 0.62.2 "$NEWER"
run_helper tag-version "$SOURCE" 0.62.1 "$SUBJECTS"
success
tag_is 0.62.1 "$DIGEST"
tag_is latest "$OLDER"
tag_is edge "$NEWER"
before="$(writes)"
run_helper tag-version "$SOURCE" 0.62.1 "$SUBJECTS"
success
run_helper promote 0.62.1 "$SUBJECTS"
success
[[ "$before" == 1 && "$(writes)" == 1 ]] || fail "unexpected build or tag write"

for conflict in source version missing denied; do
    new_case "frozen_${conflict}"
    seed "$SOURCE" "$DIGEST"
    printf '%s  %s\n' "${OLDER#sha256:}" "$other" >>"$SUBJECTS"
    # The single-quoted arguments to change are jq programs.
    # shellcheck disable=SC2016
    case "$conflict" in
    source) change --arg k "$other:$SOURCE" --arg d "$NEWER" '.tags[$k] = $d' ;;
    version)
        change --arg s "$other:$SOURCE" --arg d "$OLDER" --arg v "$other:0.62.1" --arg n "$NEWER" \
            '.tags[$s] = $d | .tags[$v] = $n'
        ;;
    denied)
        change --arg s "$other:$SOURCE" --arg d "$OLDER" --arg v "$other:0.62.1" \
            '.tags[$s] = $d | .resolve_errors[$v] = "HTTP 403 forbidden"'
        ;;
    esac
    run_helper tag-version "$SOURCE" 0.62.1 "$SUBJECTS"
    [[ "$STATUS" != 0 ]] || fail "accepted conflicting or unavailable pin/version"
    no_writes
done

# A pack release creates latest only for images that never had one, from the
# release commit's SHA tag, and checks every image before the first write.
# The signed inventory Publish Bicep Recipes attested for $SOURCE.
signed() { printf '%s  %s\n%s  %s\n' "${DIGEST#sha256:}" "$REPOSITORY" "${OLDER#sha256:}" "$other" >"$CASE_ROOT/signed"; }
bootstrap() {
    [[ -f "$CASE_ROOT/signed" ]] || signed
    run_helper bootstrap-latest "$@" "$SOURCE" "$CASE_ROOT/signed" "$REPOSITORY" "$other"
}
other_is() {
    [[ "$(jq -r --arg ref "$other:$1" '.tags[$ref]' "$REGISTRY_STATE")" == "$2" ]] ||
        fail "unexpected digest for $other:$1"
}
seed_sources() {
    seed "$SOURCE" "$DIGEST"
    seed edge "$NEWER"
    change --arg k "$other:$SOURCE" --arg d "$OLDER" ".tags[\$k] = \$d"
}

new_case bootstrap_first_release
seed_sources
change --arg k "$other:latest" --arg d "$NEWER" ".tags[\$k] = \$d"
bootstrap
success
tag_is latest "$DIGEST"
other_is latest "$NEWER"
[[ "$(tag_writes)" == 1 ]] || fail "expected one latest write"
[[ "$STDOUT" == *"created       $REPOSITORY:latest -> $SOURCE ($DIGEST)"* &&
    "$STDOUT" == *"keep          $other:latest (already exists)"* ]] || fail "unexpected report: $STDOUT"
bootstrap
success
[[ "$(tag_writes)" == 1 ]] || fail "rerun wrote again"

new_case bootstrap_dry_run
seed_sources
bootstrap --dry-run
success
no_writes
[[ "$STDOUT" == *"would create  $REPOSITORY:latest -> $SOURCE ($DIGEST)"* &&
    "$STDOUT" == *"would create  $other:latest -> $SOURCE ($OLDER)"* ]] || fail "unexpected report: $STDOUT"

new_case bootstrap_listing_failure
seed_sources
change --arg k "$other" ".list_errors[\$k] = \"HTTP 503 service unavailable\""
bootstrap
failure "Could not list tags for $other. No latest tags were created."
no_writes

new_case bootstrap_malformed_listing
seed_sources
change '.invalid_list = true'
bootstrap
failure "Invalid registry tag listing"
no_writes

new_case bootstrap_missing_source
seed "$SOURCE" "$DIGEST"
change --arg k "$other:edge" --arg d "$OLDER" ".tags[\$k] = \$d"
bootstrap
failure "$other:$SOURCE does not exist. Publish Bicep Recipes tags every main commit"
no_writes

new_case bootstrap_unknown_repository
seed "$SOURCE" "$DIGEST"
bootstrap
failure "Could not list tags for $other. No latest tags were created."
no_writes

new_case bootstrap_unresolvable_source
seed_sources
change --arg k "$other:$SOURCE" ".resolve_errors[\$k] = \"HTTP 403 forbidden\""
bootstrap
failure "Could not resolve $other:$SOURCE. No latest tags were created."
no_writes

new_case bootstrap_concurrent_latest
seed_sources
change --arg k "$REPOSITORY" --arg d "$NEWER" ".latest_after_list[\$k] = \$d"
bootstrap
failure "conflicting digest"
tag_is latest "$NEWER"
no_writes

new_case bootstrap_lost_response
seed_sources
change '.tag_fault = "after"'
bootstrap
success
tag_is latest "$DIGEST"
other_is latest "$OLDER"

# A writable SHA tag that doesn't hold the signed build is never copied.
new_case bootstrap_unsigned_digest
seed_sources
change --arg k "$other:$SOURCE" --arg d "$NEWER" ".tags[\$k] = \$d"
bootstrap
failure "$other:$SOURCE is $NEWER, not the signed digest $OLDER. No latest tags were created."
no_writes

new_case bootstrap_dry_run_unsigned_digest
seed_sources
change --arg k "$other:$SOURCE" --arg d "$NEWER" ".tags[\$k] = \$d"
bootstrap --dry-run
failure "not the signed digest"

new_case bootstrap_not_in_inventory
seed_sources
signed
sed -i.bak '2d' "$CASE_ROOT/signed"
bootstrap
failure "$other has no signed digest for $SOURCE. No latest tags were created."
no_writes

new_case missing_latest
seed_sources
change --arg k "$other:latest" --arg d "$NEWER" ".tags[\$k] = \$d"
run_helper missing-latest "$REPOSITORY" "$other"
success
[[ "$STDOUT" == "$REPOSITORY" ]] || fail "unexpected missing list: $STDOUT"
change --arg k "$other" ".list_errors[\$k] = \"HTTP 503 service unavailable\""
run_helper missing-latest "$REPOSITORY" "$other"
failure "Could not list tags for $other."
no_writes

for invalid in short-sha foreign-image no-images no-subjects; do
    new_case "bootstrap_${invalid}"
    seed_sources
    signed
    case "$invalid" in
    short-sha) run_helper bootstrap-latest "${SOURCE:0:12}" "$CASE_ROOT/signed" "$REPOSITORY" ;;
    foreign-image) run_helper bootstrap-latest "$SOURCE" "$CASE_ROOT/signed" ghcr.io/example/recipes/demo ;;
    no-images) run_helper bootstrap-latest --dry-run "$SOURCE" "$CASE_ROOT/signed" ;;
    no-subjects) run_helper bootstrap-latest "$SOURCE" "$CASE_ROOT/none" "$REPOSITORY" ;;
    esac
    [[ "$STATUS" != 0 ]] || fail "accepted invalid bootstrap input"
    no_writes
done

new_case workflow_contract
workflow="$SCRIPTS/../workflows/publish-bicep-recipes.yaml"
for expected in \
    'queue: max' \
    'needs: [verify-release, publish-bicep-recipes, attest-bicep-recipes]' \
    "!contains(inputs.release_version, '-') && !inputs.pin_only" \
    "format('bicep-recipes / {0}', inputs.release_identifier)" \
    "tags=\"\$COMMIT_SHA\""; do
    grep -Fq "$expected" "$workflow" || fail "missing workflow contract: $expected"
done
grep -Eq '^  group: publish-bicep-recipes$' "$workflow" ||
    fail "publication must use one shared concurrency group"
[[ "$(grep -Fc 'id-token: write' "$workflow")" == 1 ]] || fail "signing permissions leaked"

echo "Recipe OCI tests passed ($CASES cases)"
