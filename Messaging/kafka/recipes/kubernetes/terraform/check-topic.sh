#!/usr/bin/env bash
set -euo pipefail

# Kafka treats --describe --topic as a regular expression. Compare names literally.
topics=$(/opt/kafka/bin/kafka-topics.sh --bootstrap-server 127.0.0.1:19092 \
    --command-config <(printf 'request.timeout.ms=5000\ndefault.api.timeout.ms=5000\n') --list)
while IFS= read -r topic; do
    if [[ "$topic" == "$RADIUS_KAFKA_TOPIC" ]]; then
        exit 0
    fi
done <<< "$topics"
echo "Error: requested Kafka topic does not exist." >&2
exit 1
