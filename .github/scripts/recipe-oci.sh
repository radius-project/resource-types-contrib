#!/bin/bash

# Verify recipe content against a fresh build; promote aliases by digest.
# bootstrap-latest is the one non-promotion writer of `latest`: Release Recipe
# Pack uses it for in-repo images that have never had a `latest` tag.
set -euo pipefail

readonly STABLE_VERSION='(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)'

fail() {
    echo "Error: $*" >&2
    exit 1
}

resolve() {
    local reference="$1" result diagnostic
    if result="$(oras resolve "$reference" 2>&1)"; then
        [[ "$result" =~ ^sha256:[0-9a-f]{64}$ ]] ||
            fail "Invalid digest for $reference: $result"
        printf '%s\n' "$result"
        return
    fi
    diagnostic="${result//"$reference"/}"
    if grep -Eqi 'MANIFEST_UNKNOWN|manifest unknown|: not found([[:space:]]|$)' <<<"$diagnostic" &&
        ! grep -Eqi '401|403|unauthorized|denied|forbidden' <<<"$diagnostic"; then
        return 10
    fi
    echo "$result" >&2
    return 1
}

tag_digest() {
    local repository="$1" digest="$2" tag="$3" mutable="$4"
    local current status
    if current="$(resolve "$repository:$tag")"; then
        [[ "$current" != "$digest" ]] || return 0
        [[ "$mutable" == true ]] ||
            fail "Immutable tag $repository:$tag has a conflicting digest."
    else
        status=$?
        [[ "$status" == 10 ]] || return "$status"
    fi
    [[ "${5:-}" != check-only ]] || return 0

    # A lost write response is safe only when readback proves the intended tag.
    if ! oras tag "$repository@$digest" "$tag" >&2; then
        echo "Checking the destination after an uncertain tag write." >&2
    fi
    current="$(resolve "$repository:$tag")" ||
        fail "Cannot verify $repository:$tag after tagging."
    [[ "$current" == "$digest" ]] ||
        fail "Tag $repository:$tag did not resolve to $digest."
}

publish() {
    local recipe="$1" repository="$2" source="$3"
    shift 3
    local digest tag mutable status output
    local staging="build-$source"
    [[ "$source" =~ ^[0-9a-f]{40}$ ]] || fail "A full source commit SHA is required."
    (($# > 0)) || fail "At least one destination tag is required."
    for tag in "$@"; do
        [[ "$tag" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ ]] ||
            fail "Invalid recipe tag: $tag"
        [[ "$tag" != latest && ! "$tag" =~ ^[0-9]+\.[0-9]+$ ]] ||
            fail "Stable aliases must be promoted after verification."
    done

    resolve "$repository:$source" >/dev/null || {
        status=$?
        [[ "$status" == 10 ]] || return "$status"
    }

    # Registry SHA tags are writable. Trust the local publisher's digest,
    # not an existing source tag or a staging tag that could be substituted.
    if ! output="$(rad bicep publish --file "$recipe" --target "br:$repository:$staging")"; then
        printf '%s\n' "$output" >&2
        fail "Failed to build and publish recipe $recipe."
    fi
    printf '%s\n' "$output" >&2
    digest="$(awk -v prefix="Pushed to $repository@" \
        'index($0, prefix) == 1 { print substr($0, length(prefix) + 1) }' <<<"$output")"
    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
        fail "Publisher did not report one valid build digest for $repository."
    [[ "$(resolve "$repository:$staging")" == "$digest" ]] ||
        fail "Staged recipe digest does not match the local build: $repository:$staging"

    tag_digest "$repository" "$digest" "$source" false
    for tag in "$@"; do
        mutable=false
        [[ "$tag" != edge && "$tag" != pr-* ]] || mutable=true
        tag_digest "$repository" "$digest" "$tag" "$mutable"
    done
    printf '%s\n' "$digest"
}

tag_version() {
    local source="$1" version="$2" subjects="$3"
    local checksum repository extra digest
    [[ "$source" =~ ^[0-9a-f]{40}$ && "$version" =~ ^${STABLE_VERSION}$ ]] ||
        fail "Final publication requires a source SHA and stable full version."
    [[ -s "$subjects" ]] || fail "No verified recipe subjects were supplied."

    # Check the whole set before the first write. A missing source pin is not
    # permission to rebuild; a different version digest is never overwritten.
    while read -r checksum repository extra || [[ -n "$checksum$repository$extra" ]]; do
        [[ "$checksum" =~ ^[0-9a-f]{64}$ && "$repository" =~ ^ghcr\.io/radius-project/[a-z0-9-]+-recipes/[a-z0-9]+(-[a-z0-9]+)*$ &&
            -z "$extra" ]] || fail "Invalid signed recipe subject."
        digest="sha256:$checksum"
        [[ "$(resolve "$repository:$source")" == "$digest" ]] ||
            fail "Source tag does not match the signed digest: $repository:$source"
        tag_digest "$repository" "$digest" "$version" false check-only
    done <"$subjects"

    while read -r checksum repository || [[ -n "$checksum$repository" ]]; do
        tag_digest "$repository" "sha256:$checksum" "$version" false
    done <"$subjects"
}

promote() {
    local version="$1" subjects="$2" channel="${3:-}"
    local checksum repository extra digest tags stable newest alias
    local -a aliases=(latest)
    [[ "$version" =~ ^${STABLE_VERSION}$ ]] ||
        fail "Alias promotion requires a stable full version."
    [[ -s "$subjects" ]] || fail "No verified recipe subjects were supplied."
    if [[ -n "$channel" ]]; then
        [[ "$channel" == "${version%.*}" ]] || fail "Channel does not match version."
        aliases=("$channel" latest)
    fi

    while read -r checksum repository extra || [[ -n "$checksum$repository$extra" ]]; do
        [[ "$checksum" =~ ^[0-9a-f]{64}$ && "$repository" =~ ^[a-z0-9][a-z0-9./:_-]+$ &&
            -z "$extra" ]] || fail "Invalid recipe subject."
        digest="sha256:$checksum"
        [[ "$(resolve "$repository:$version")" == "$digest" ]] ||
            fail "Full-version digest changed: $repository:$version"
        tags="$(oras repo tags "$repository" --format json)"
        jq -e '.tags | type == "array" and all(.[]; type == "string")' <<<"$tags" >/dev/null ||
            fail "Invalid registry tag listing for $repository."
        stable="$(jq -r --arg pattern "^${STABLE_VERSION}$" \
            '.tags[] | select(test($pattern))' <<<"$tags")"
        for alias in "${aliases[@]}"; do
            newest="$(printf '%s\n' "$stable" "$version" |
                if [[ "$alias" == latest ]]; then
                    LC_ALL=C sort -V
                else
                    grep -E "^${channel//./\\.}\\." | LC_ALL=C sort -V
                fi | tail -n 1)"
            if [[ "$newest" != "$version" ]]; then
                echo "Keeping $repository:$alias unchanged; newer version $newest exists." >&2
                continue
            fi
            tag_digest "$repository" "$digest" "$alias" true
        done
    done <"$subjects"
}

readonly RECIPE_IMAGE='^ghcr\.io/radius-project/[a-z0-9-]+-recipes/[a-z0-9]+(-[a-z0-9]+)*$'

# Succeeds when a successful tag listing includes `latest`, returns 1 when it
# doesn't, and fails the run when the listing fails.
has_latest() {
    local repository="$1" tags
    [[ "$repository" =~ $RECIPE_IMAGE ]] || fail "Not a repository Recipe image: $repository"
    tags="$(oras repo tags "$repository" --format json)" ||
        fail "Could not list tags for $repository. No latest tags were created."
    jq -e '.tags | type == "array" and all(.[]; type == "string")' <<<"$tags" >/dev/null ||
        fail "Invalid registry tag listing for $repository. No latest tags were created."
    jq -e '.tags | any(. == "latest")' <<<"$tags" >/dev/null
}

# Print the repositories whose tag listing has no `latest`.
missing_latest() {
    local repository
    (($# > 0)) || fail "At least one recipe repository is required."
    for repository in "$@"; do
        if has_latest "$repository"; then
            echo "keep          $repository:latest (already exists)" >&2
        else
            printf '%s\n' "$repository"
        fi
    done
}

bootstrap_latest() {
    local dry_run=false source subjects repository signed digest status entry
    local -a planned=()
    if [[ "${1:-}" == --dry-run ]]; then
        dry_run=true
        shift
    fi
    (($# >= 3)) || fail "Usage: bootstrap-latest [--dry-run] <source-sha> <subjects-file> <repository>..."
    source="$1"
    subjects="$2"
    shift 2
    [[ "$source" =~ ^[0-9a-f]{40}$ ]] || fail "A full source commit SHA is required."
    [[ -s "$subjects" ]] || fail "No signed recipe subjects were supplied."

    # Decide for every image before the first write, so a failed listing or an
    # unverified source tag leaves every image as it was. Only a successful
    # listing without `latest` allows a write, and only of the digest that
    # Publish Bicep Recipes signed for the source commit.
    for repository in "$@"; do
        if has_latest "$repository"; then
            echo "keep          $repository:latest (already exists)"
            continue
        fi
        signed="$(awk -v repository="$repository" '$2 == repository && NF == 2 { print $1 }' "$subjects")"
        [[ "$signed" =~ ^[0-9a-f]{64}$ ]] ||
            fail "$repository has no signed digest for $source. No latest tags were created."
        status=0
        digest="$(resolve "$repository:$source")" || status=$?
        [[ "$status" != 10 ]] ||
            fail "$repository:$source does not exist. Publish Bicep Recipes tags every main commit; wait for its run on $source to finish, then retry. No latest tags were created."
        [[ "$status" == 0 ]] ||
            fail "Could not resolve $repository:$source. No latest tags were created."
        [[ "$digest" == "sha256:$signed" ]] ||
            fail "$repository:$source is $digest, not the signed digest sha256:$signed. No latest tags were created."
        planned+=("$repository $digest")
    done

    for entry in "${planned[@]}"; do
        read -r repository digest <<<"$entry"
        if [[ "$dry_run" == true ]]; then
            echo "would create  $repository:latest -> $source ($digest)"
            continue
        fi
        # Re-checks `latest` right before the write and never replaces one that
        # appeared since the listing.
        tag_digest "$repository" "$digest" latest false
        echo "created       $repository:latest -> $source ($digest)"
    done
}

case "${1:-}" in
publish)
    (($# >= 5)) || fail "Usage: $0 publish <file> <repository> <sha> <tag>..."
    shift
    publish "$@"
    ;;
tag-version)
    (($# == 4)) || fail "Usage: $0 tag-version <source-sha> <version> <subjects-file>"
    shift
    tag_version "$@"
    ;;
promote)
    (($# == 3 || $# == 4)) || fail "Usage: $0 promote <version> <subjects-file> [channel]"
    shift
    promote "$@"
    ;;
missing-latest)
    shift
    missing_latest "$@"
    ;;
bootstrap-latest)
    shift
    bootstrap_latest "$@"
    ;;
*) fail "Expected publish, tag-version, promote, missing-latest or bootstrap-latest." ;;
esac
