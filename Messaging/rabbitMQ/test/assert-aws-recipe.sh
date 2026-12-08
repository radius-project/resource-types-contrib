#!/bin/bash

# CI deploys no AWS Recipes, so evaluate the AWS RabbitMQ Recipe for sample
# inputs and check what a deploy would send. The checks evaluate the compiled
# template, so they hold however the Bicep is written.

set -euo pipefail

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../../.." && pwd)"
BICEP="$HOME/.rad/bin/bicep"
RECIPE_PATH="$TEST_DIR/../recipes/aws/bicep/aws-mq-rabbitmq.bicep"
PACK_PATH="$REPO_ROOT/recipe-packs/aws-eks/aws-eks.bicep"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rabbitmq-aws-recipe-XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

# `extension aws` needs a bicepconfig.json next to the file, so compile a copy.
cp "$RECIPE_PATH" "$WORK_DIR/recipe.bicep"
cat >"$WORK_DIR/bicepconfig.json" <<'EOF'
{
  "experimentalFeaturesEnabled": {"ociEnabled": true},
  "extensions": {
    "aws": "br:ghcr.io/radius-project/bicep-types-aws:edge",
    "radius": "br:ghcr.io/radius-project/bicep-types-radius:edge"
  }
}
EOF
TEMPLATE=$("$BICEP" build --stdout "$WORK_DIR/recipe.bicep")

fail() {
    echo "$*" >&2
    exit 1
}

# Same connection values as the Kubernetes Recipe. The password stays in the
# developer's secret, and Radius deletes the queue Pod with the resource.
jq -e '
  .outputs.result.value |
  (has("secrets") | not) and
  (.values | keys | sort) == ["host", "port", "username"] and
  ([.. | strings | select(test("password"; "i"))] | length) == 0 and
  .resources == ["[format(\u0027/planes/kubernetes/local/namespaces/{0}/providers/core/Pod/{1}\u0027, variables(\u0027namespace\u0027), variables(\u0027queuePodName\u0027))]"]
' <<<"$TEMPLATE" >/dev/null ||
    fail "AWS RabbitMQ Recipe must return host, port, and username, no secrets, and the queue Pod"
jq -e '.resources.queuePod.properties.metadata.name == "[variables(\u0027queuePodName\u0027)]"' <<<"$TEMPLATE" >/dev/null ||
    fail "AWS RabbitMQ Recipe must return the ID of the queue Pod it deploys"
# Amazon MQ returns endpoints like amqps://b-1234.mq.us-west-2.on.aws:5671,
# and the live test checks the values. Here, check that host and port come from
# the broker's AMQP endpoint.
jq -e '
  "split(split(reference(\u0027broker\u0027).properties.AmqpEndpoints[0], \u0027://\u0027)[1], \u0027:\u0027)" as $address |
  .outputs.result.value.values.host == "[\($address)[0]]" and
  .outputs.result.value.values.port == "[int(\($address)[1])]"
' <<<"$TEMPLATE" >/dev/null ||
    fail "AWS RabbitMQ Recipe must return the host and port of the broker's AMQP endpoint"

ID=/planes/radius/local/resourceGroups/test/providers/Radius.Messaging/rabbitMQ/mq
SECRET_ID=/planes/radius/local/resourceGroups/test/providers/Radius.Security/secrets/mq-credentials

# Writes a parameters file for the given region, cluster, namespace, resource
# ID, resource properties (Bicep object body), and subnetIds.
write_params() {
    local region="$1" cluster="$2" namespace="$3" resource_id="$4" properties="$5" subnets="${6:-subnet-0def, subnet-0abc}"
    cat >"$WORK_DIR/recipe.bicepparam" <<EOF
using './recipe.bicep'
param context = {
  application: null
  environment: { id: '/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test' }
  runtime: { kubernetes: { namespace: '$namespace' } }
  aws: { region: '$region', account: '123456789012' }
  resource: {
    id: '$resource_id'
    name: 'mq'
    type: 'Radius.Messaging/rabbitMQ'
    properties: { $properties }
  }
}
param eksClusterName = '$cluster'
param subnetIds = '$subnets'
EOF
}

# Prints the resources a deploy would send, keyed by resource type, or fails
# and prints the error.
snapshot() {
    write_params "$@"
    rm -f "$WORK_DIR/recipe.snapshot.json"
    "$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite 2>&1 >/dev/null | grep -v -e 'experimental Bicep features' -e ': Warning ' >&2 || true
    [[ -f "$WORK_DIR/recipe.snapshot.json" ]] || return 1
    jq -c '.predictedResources | map({key: (.type | sub("@.*$"; "")), value: .properties}) | from_entries' \
        "$WORK_DIR/recipe.snapshot.json"
}

# Prints the snapshot error for inputs the Recipe must reject.
rejection() {
    local output
    write_params "$@"
    rm -f "$WORK_DIR/recipe.snapshot.json"
    output="$("$BICEP" snapshot "$WORK_DIR/recipe.bicepparam" --mode Overwrite 2>&1 || true)"
    [[ ! -f "$WORK_DIR/recipe.snapshot.json" ]] || fail "AWS RabbitMQ Recipe accepted properties { $5 }"
    echo "$output"
}

expect_messages() {
    local output="$1" message
    shift
    for message in "Invalid Radius.Messaging/rabbitMQ properties for Amazon MQ" \
        "This deploy didn't create or change any AWS resources" "$@"; do
        grep -qF -- "$message" <<<"$output" || fail "Expected '$message' in: $output"
    done
}

broker_name() {
    local resources
    resources="$(snapshot "$@")" || return 1
    jq -r '."AWS.AmazonMQ/Broker".alias' <<<"$resources"
}

DEFAULTS="password: '$SECRET_ID'"
resources="$(snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS")"
name="$(jq -r '."AWS.AmazonMQ/Broker".alias' <<<"$resources")"

# A different name makes the next deploy create a new broker and leave the old
# one, so existing names must not change.
[[ "$name" == rabbitmq-vcp6u42q7r4ya ]] ||
    fail "AWS RabbitMQ Recipe names changed to $name, which would replace existing brokers"

# A private single-instance broker in the cluster security group, with the
# developer's user, tagged with the Radius resource. AWS can't move a broker to
# another subnet, so the subnet must not depend on the order of subnetIds.
jq -e --arg name "$name" --arg id "$ID" '
  ."AWS.AmazonMQ/Broker" |
  .alias == $name and
  .properties.BrokerName == $name and
  .properties.EngineType == "RABBITMQ" and
  .properties.EngineVersion == "4.3" and
  .properties.HostInstanceType == "mq.m7g.medium" and
  .properties.DeploymentMode == "SINGLE_INSTANCE" and
  .properties.PubliclyAccessible == false and
  .properties.AutoMinorVersionUpgrade == true and
  .properties.SubnetIds == ["subnet-0abc"] and
  .properties.SecurityGroups == ["[reference(\u0027eksCluster\u0027).properties.ClusterSecurityGroupId]"] and
  (.properties.Users | length) == 1 and
  .properties.Users[0].Username == "radius" and
  (.properties.Users[0].Password | contains("reference(\u0027passwordSecret\u0027)")) and
  (.properties.Tags | from_entries."radapp.io/resource") == $id
' <<<"$resources" >/dev/null ||
    fail "AWS RabbitMQ Recipe must create a private single-instance broker in the cluster security group: $resources"
for subnets in 'subnet-0abc,subnet-0def' '["subnet-0def", "subnet-0abc"]' ' subnet-0def ,, subnet-0abc '; do
    other="$(snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS" "$subnets")"
    jq -e '."AWS.AmazonMQ/Broker".properties.SubnetIds == ["subnet-0abc"]' <<<"$other" >/dev/null ||
        fail "AWS RabbitMQ Recipe must use the first subnet in sorted order for subnetIds '$subnets'"
    [[ "$(jq -c '."core/Pod"' <<<"$other")" == "$(jq -c '."core/Pod"' <<<"$resources")" ]] ||
        fail "The queue Pod must not depend on the order of subnetIds"
done

# The Recipe reads the password from the Kubernetes Secret of the
# Radius.Security/secrets resource, which has the resource's name.
jq -e '.resources.passwordSecret | .existing == true and .properties.metadata.namespace == "[variables(\u0027namespace\u0027)]"' <<<"$TEMPLATE" >/dev/null ||
    fail "AWS RabbitMQ Recipe must read the password Secret in the Environment namespace"

# Radius resource IDs repeat across installations, so names must also hash the
# region, the cluster, and the Environment's Kubernetes namespace. Cluster
# names and namespaces can contain `-`, so moving one across the boundary must
# change the name too.
expect_other_name() {
    local other
    other="$(broker_name "$1" "$2" "$3" "$4" "$DEFAULTS")"
    [[ "$other" != "$name" ]] ||
        fail "AWS RabbitMQ Recipe names must hash the region, cluster, namespace, and resource ID: $* also gives $name"
}
expect_other_name us-east-1 cluster-a ns-a "$ID"
expect_other_name us-west-2 cluster-b ns-a "$ID"
expect_other_name us-west-2 cluster-a ns-b "$ID"
expect_other_name us-west-2 cluster-a ns-a "${ID}2"
expect_other_name us-west-2 cluster a-ns-a "$ID"
expect_other_name us-west-2 cluster-a-ns a "$ID"
[[ "$(broker_name us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, queue: 'other', username: 'app'")" == "$name" ]] ||
    fail "AWS RabbitMQ Recipe broker names must not depend on the queue or username"

# The queue Pod declares the queue through the management API as the broker
# user, with the password from the developer's secret. Kubernetes refuses
# runAsNonRoot for an image whose user isn't numeric, so the user is numeric.
# Kubernetes can't change most of a Pod's spec, so any change to it must
# change the Pod name. Radius can delete Pods but not Jobs. A deadline would
# leave a failed Pod that an unchanged deploy doesn't replace, so it has none.
jq -e --arg name "$name" '
  ."core/Pod" as $queue_pod | $queue_pod.spec as $pod |
  ($pod.containers[0].env | map({key: .name, value: .}) | from_entries) as $vars |
  ($queue_pod.metadata.name | startswith($name + "-queue-")) and
  ($queue_pod.metadata.name | length) <= 63 and
  $queue_pod.metadata.namespace == "ns-a" and
  $pod.restartPolicy == "OnFailure" and
  ($pod | has("activeDeadlineSeconds") | not) and
  $pod.automountServiceAccountToken == false and
  $pod.securityContext.runAsNonRoot == true and
  ($pod.securityContext.runAsUser | type) == "number" and
  $pod.securityContext.runAsUser > 0 and
  $vars.QUEUE_PATH.value == "/api/queues/%2F/jobs" and
  $vars.RABBITMQ_USERNAME.value == "radius" and
  $vars.RABBITMQ_PASSWORD.valueFrom.secretKeyRef == {name: "mq-credentials", key: "password"} and
  $vars.MANAGEMENT_URL.value == "[reference(\u0027broker\u0027).properties.ConsoleURLs[0]]"
' <<<"$resources" >/dev/null ||
    fail "The queue Pod must declare the queue as the broker user: $resources"
pod_name() {
    local other
    other="$(snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, $1")" || return 1
    jq -r '."core/Pod".metadata.name' <<<"$other"
}
pod="$(jq -r '."core/Pod".metadata.name' <<<"$resources")"
[[ "$(pod_name "queue: 'jobs', username: 'radius'")" == "$pod" ]] ||
    fail "Omitted queue and username must use the defaults"
for change in "queue: 'other'" "username: 'app'" \
    "password: '/planes/radius/local/resourceGroups/test/providers/Radius.Security/secrets/other'"; do
    other_props="$DEFAULTS, $change"
    [[ "$change" == password:* ]] && other_props="$change"
    other="$(snapshot us-west-2 cluster-a ns-a "$ID" "$other_props")"
    [[ "$(jq -r '."core/Pod".metadata.name' <<<"$other")" != "$pod" ]] ||
        fail "A change to the queue Pod ($change) must change its name"
done
other="$(snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, queue: 'my q/ü'")"
jq -e '."core/Pod".spec.containers[0].env[0].value == "/api/queues/%2F/my%20q%2F%C3%BC"' <<<"$other" >/dev/null ||
    fail "The queue Pod must encode the queue name in the management API path"

# Run the Pod script with a stand-in curl, after kubelet turns `$$` into `$`,
# and check the request it sends. The password must reach curl only on stdin.
script="$(jq -r '."core/Pod".spec.containers[0].command[2]' <<<"$resources")"
[[ "${script//\$\$/}" != *\$* ]] || fail "The queue Pod script must double every \$ for kubelet"
mkdir -p "$WORK_DIR/bin"
cat >"$WORK_DIR/bin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$CURL_ARGS"
cat >"$CURL_STDIN"
EOF
chmod +x "$WORK_DIR/bin/curl"
password="P\"a\\s\$\$(x) w0rd'!$(printf 'y%.0s' {1..80})"
PATH="$WORK_DIR/bin:$PATH" CURL_ARGS="$WORK_DIR/args" CURL_STDIN="$WORK_DIR/stdin" \
    MANAGEMENT_URL=https://b-1.mq.us-west-2.on.aws/ QUEUE_PATH=/api/queues/%2F/jobs \
    RABBITMQ_USERNAME=radius RABBITMQ_PASSWORD="$password" sh -c "${script//\$\$/\$}"
grep -qxF 'https://b-1.mq.us-west-2.on.aws/api/queues/%2F/jobs' "$WORK_DIR/args" ||
    fail "The queue Pod must PUT the queue to the management URL: $(cat "$WORK_DIR/args")"
grep -qxF '{"durable":true,"auto_delete":false,"arguments":{}}' "$WORK_DIR/args" ||
    fail "The queue Pod must declare a durable queue"
# The management API creates queues with PUT. Without --path-as-is, curl
# removes queue names `.` and `..` from the path.
grep -A1 -xF -- '-X' "$WORK_DIR/args" | grep -qxF PUT && grep -qxF -- '--path-as-is' "$WORK_DIR/args" ||
    fail "The queue Pod must PUT the queue path as it is: $(cat "$WORK_DIR/args")"
# Retrying a 401 or 400 can't succeed and delays the Pod's failure.
! grep -qxF -- '--retry-all-errors' "$WORK_DIR/args" ||
    fail "The queue Pod must not retry permanent HTTP errors"
! grep -qF "$password" "$WORK_DIR/args" ||
    fail "The queue Pod must not pass the password in curl arguments"
auth="$(sed -n 's/^header = "Authorization: Basic \(.*\)"$/\1/p' "$WORK_DIR/stdin")"
[[ "$(printf '%s' "$auth" | base64 -d)" == "radius:$password" ]] ||
    fail "The queue Pod must authenticate as the broker user: $(cat "$WORK_DIR/stdin")"

# Invalid properties fail before any AWS resource, with every problem at once.
output="$(rejection us-west-2 cluster-a ns-a "$ID" "username: 'guest', queue: 'amq.jobs'")"
expect_messages "$output" "password is required" "username can't be guest" "queue 'amq.jobs' must be 1 to 255 bytes"
output="$(rejection us-west-2 cluster-a ns-a "$ID" "password: '/planes/radius/local/resourceGroups/test/providers/Radius.Data/redisCaches/x', username: 'a~b'")"
expect_messages "$output" "password must be the ID of a Radius.Security/secrets resource" "username 'a~b' must be 2 to 100 characters"
# A developer may set the password itself. The error must not show it.
for not_id in 'S3cret-Passw0rd' '/x/providers/Radius.Security/secrets/S3cret-Passw0rd' \
    '/planes/radius/local/resourceGroups/test/providers/Radius.Security/secrets/'; do
    output="$(rejection us-west-2 cluster-a ns-a "$ID" "password: '$not_id'")"
    expect_messages "$output" "password must be the ID of a Radius.Security/secrets resource"
    ! grep -qF -- 'S3cret-Passw0rd' <<<"$output" || fail "The error output contains the password property"
done
long="$(printf 'q%.0s' {1..256})"
output="$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, username: 'a', queue: '$long'")"
expect_messages "$output" "username 'a' must be 2 to 100" "queue '$long' must be 1 to 255 bytes"
# RabbitMQ counts UTF-8 bytes: é is two.
long="$(printf 'é%.0s' {1..128})"
expect_messages "$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, queue: '$long'")" "queue '$long' must be 1 to 255 bytes"
expect_messages "$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, queue: 'a\\nb'")" "must be 1 to 255 bytes in UTF-8, without line breaks"
output="$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, username: '$(printf 'u%.0s' {1..101})'")"
expect_messages "$output" "must be 2 to 100 characters"
output="$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, username: 'Guest'")"
expect_messages "$output" "username can't be guest"
output="$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, queue: ''")"
expect_messages "$output" "queue '' must be 1 to 255 bytes"
# The longest and shortest values Amazon MQ and RabbitMQ accept.
snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, username: 'a.', queue: '$(printf 'q%.0s' {1..255})'" >/dev/null ||
    fail "AWS RabbitMQ Recipe must accept a 2-character username and a 255-character queue"
snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, username: 'A-z_0.$(printf 'u%.0s' {1..94})', queue: 'amqjobs'" >/dev/null ||
    fail "AWS RabbitMQ Recipe must accept a 100-character username and queues that don't start with amq."
# RabbitMQ reserves only lowercase amq.
snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS, queue: 'AMQ.jobs$(printf 'é%.0s' {1..123})a'" >/dev/null ||
    fail "AWS RabbitMQ Recipe must accept AMQ. and a queue name of 255 UTF-8 bytes"

# Radius reads the password during the deploy, so the Recipe checks it where
# the broker uses it. Evaluate those checks with the value in place of the
# Secret's data.
SOURCE_LINE="var encodedPassword = passwordSecret.?data.?password ?? ''"
grep -qxF "$SOURCE_LINE" "$WORK_DIR/recipe.bicep" ||
    fail "Update the password checks in assert-aws-recipe.sh: the Recipe no longer has: $SOURCE_LINE"
with_password() {
    # json() hides the value from the type checker, like a value read at deploy time.
    awk -v line="$SOURCE_LINE" -v value="$1" \
        '$0 == line { print "var encodedPassword = string(json(\047\"" value "\"\047))"; next } { print }' \
        "$RECIPE_PATH" >"$WORK_DIR/recipe.bicep"
}
for valid in 'abcdabcdabcd' 'aAbBaAbBaAbB' "P'ss~!#\$%^&*()_+-{}[]|\\;<>.?\`\"/@ x"; do
    with_password "$(printf '%s' "$valid" | base64 | tr -d '\n')"
    other="$(snapshot us-west-2 cluster-a ns-a "$ID" "$DEFAULTS")" || fail "AWS RabbitMQ Recipe must accept the password '$valid'"
    [[ "$(jq -r '."AWS.AmazonMQ/Broker".properties.Users[0].Password' <<<"$other")" == "$valid" ]] ||
        fail "AWS RabbitMQ Recipe must send the password from the Secret"
done
for invalid in 'abcdabcdabc' 'aaaaaaaaabbbccc' 'abcdabcdabcd,' 'abcdabcdabcd:' 'abcdabcdabcd='; do
    with_password "$(printf '%s' "$invalid" | base64 | tr -d '\n')"
    output="$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS")"
    expect_messages "$output" "password must be at least 12 characters with at least 4 different characters"
    ! grep -qF -- "$invalid" <<<"$output" || fail "The error output contains the password"
done
with_password ''
output="$(rejection us-west-2 cluster-a ns-a "$ID" "$DEFAULTS")"
expect_messages "$output" "the Radius.Security/secrets resource 'mq-credentials' has no password key"
cp "$RECIPE_PATH" "$WORK_DIR/recipe.bicep"

# The aws-eks pack must pass every required Recipe parameter and nothing the
# Recipe does not declare.
# shellcheck source=.github/scripts/lib-recipe-packs.sh
source "$REPO_ROOT/.github/scripts/lib-recipe-packs.sh"
PACK_TEMPLATE=$(rtc_build_recipe_pack "$PACK_PATH")
rtc_check_recipe_pack_params "$PACK_TEMPLATE" "Radius.Messaging/rabbitMQ" "$TEMPLATE"

echo "AWS RabbitMQ Recipe and pack parameter contract test passed"
