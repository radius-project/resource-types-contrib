#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
recipe="Messaging/kafka/recipes/kubernetes/terraform"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

# Exercise the real publisher and ZIP operation, but never contact a cluster.
mkdir -p "$test_dir/bin" "$test_dir/$recipe"
cp -R "$root/$recipe/." "$test_dir/$recipe/"
cat > "$test_dir/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
    cluster-info|"get namespace "*|"get deployment "*|"rollout restart "*) exit 0 ;;
    "get configmap "*) exit 1 ;;
    "create configmap "*)
        for arg in "$@"; do
            if [[ "$arg" == --from-file=* ]]; then
                cp "${arg#*=*=}" "$ARCHIVE_OUTPUT"
                exit 0
            fi
        done
        ;;
esac
echo "Error: unexpected kubectl call in Kafka packaging test: $*" >&2
exit 1
STUB
chmod +x "$test_dir/bin/kubectl"
export ARCHIVE_OUTPUT="$test_dir/kafka.zip"
(
    cd "$test_dir"
    PATH="$test_dir/bin:$PATH" bash "$root/.github/scripts/build-terraform-recipe.sh" "$recipe"
)
unzip -Z -1 "$ARCHIVE_OUTPUT" > "$test_dir/entries"
for file in main.tf var.tf create-topic.sh check-topic.sh; do
    grep -Fxq "$file" "$test_dir/entries"
done
if grep -Eq '(^|/)\.terraform(/|$)|(^|/)terraform\.tfstate' "$test_dir/entries"; then
    echo "Error: Kafka publication contains Terraform provider or state files." >&2
    exit 1
fi
if [[ "$(wc -c < "$ARCHIVE_OUTPUT")" -ge 1048576 ]]; then
    echo "Error: Kafka ZIP exceeds the ConfigMap size limit." >&2
    exit 1
fi
echo "Kafka ZIP includes both topic scripts, excludes provider/state files, and is below 1 MiB."
