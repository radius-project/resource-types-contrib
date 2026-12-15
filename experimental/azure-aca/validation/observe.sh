#!/bin/bash
# Wait for a specific test revision without sending traffic that would wake a scaled-down app.
set -euo pipefail

: "${SUBSCRIPTION:?}" "${AZURE_RG:?}" "${ACA_ENV:?}" "${APP_ID:?}"
if [[ $# != 4 || ! $1 =~ ^(primary|peer)$ || ! $3 =~ ^(ready|headless|restarted|unready|0|1|2)$ ]]; then
    echo "Usage: observe.sh primary|peer MARKER ready|headless|restarted|unready|0|1|2 IMAGE" >&2
    exit 2
fi
base="/subscriptions/$SUBSCRIPTION/resourceGroups/$AZURE_RG/providers/Microsoft.App"
app_name=${APP_ID##*/}
if [[ ${APP_ID,,} != "${base,,}/containerapps/$app_name" || ! $app_name =~ ^ca-[a-z0-9]+$ ]]; then
    echo 'Expected the recorded ACA app ID in the selected Azure resource group.' >&2
    exit 1
fi

read_aca() {
    timeout 30s az rest --subscription "$SUBSCRIPTION" --method get --only-show-errors \
        --url "$APP_ID$1?api-version=2025-01-01" -o json
}

while ((SECONDS < 600)); do
    app=$(read_aca '' | jq -ce --arg env "$base/managedEnvironments/$ACA_ENV" '
        .properties | select(((.environmentId // .managedEnvironmentId) | ascii_downcase) == ($env | ascii_downcase))
        | select(.configuration.ingress == null or .configuration.ingress.external == false)
        | {latestRevisionName, latestReadyRevisionName, headless:(.configuration.ingress == null)}')
    revision=$(jq -er '.latestRevisionName | select(test("^[a-z0-9-]+$"))' <<<"$app")
    status=$(read_aca "/revisions/$revision" | jq -ce --arg target "$1" --arg marker "$2" --arg image "$4" '
        .properties | .template.containers[] as $c | select($c.name=="web")
        | {active, replicas, healthState, runningState, matches:($c.image == $image
            and any($c.env[]; .name=="TARGET" and .value==$target)
            and any($c.env[]; .name=="MARKER" and .value==$marker))}')
    if jq -e '.matches' <<<"$status" >/dev/null; then
        if [[ $3 == restarted ]]; then
            restarts=$(read_aca "/revisions/$revision/replicas" | jq -er '[.value[].properties.containers[] | select(.name=="web") | .restartCount] | max // 0')
            if ((restarts > 0)); then
                echo "Observed $restarts restart(s) for $revision" >&2
                break
            fi
        elif jq -e --arg want "$3" --argjson app "$app" '
            if $want=="unready" then
                $app.latestRevisionName != $app.latestReadyRevisionName and (.healthState=="Unhealthy" or .runningState=="Failed")
            else
                .active and $app.latestRevisionName==$app.latestReadyRevisionName and $app.headless==($want=="headless")
                and (if $want=="0" then .replicas==0
                     else .healthState=="Healthy" and (if $want=="1" or $want=="2" then .replicas==($want|tonumber) else .replicas>0 end) end)
            end' <<<"$status" >/dev/null; then
            break
        fi
    fi
    sleep 5
done
if ((SECONDS >= 600)); then
    echo "Timed out waiting for $1 ($3). Last revision: ${revision:-unknown}, ${status:-unknown}" >&2
    exit 1
fi
printf '%s\n' "$revision"
