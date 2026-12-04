#!/bin/sh
set -eu

signed() {
  curl --fail --silent --show-error --connect-timeout 2 --max-time 10 \
    --aws-sigv4 'aws:amz:us-east-1:s3' --user "$RUSTFS_ACCESS_KEY:$RUSTFS_SECRET_KEY" "$@"
}
url="$STORAGE_ENDPOINT/data"
if [ "$VERIFY_PHASE" = create ]; then
  signed -X PUT --data-binary radius-persistent "$url/radius-test-persistent"
else
  [ "$(signed "$url/radius-test-persistent")" = radius-persistent ]
fi
signed -X PUT --data-binary radius-roundtrip "$url/radius-test-probe"
[ "$(signed "$url/radius-test-probe")" = radius-roundtrip ]
signed "$url?list-type=2" | grep -q '<Key>radius-test-probe</Key>'
for auth in anonymous wrong; do
  if [ "$auth" = anonymous ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$url/radius-test-probe")
  else
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
      --aws-sigv4 aws:amz:us-east-1:s3 --user wrongkey:wrongsecret "$url/radius-test-probe")
  fi
  [ "$code" = 403 ]
done
signed -X DELETE "$url/radius-test-probe"
if [ "$VERIFY_PHASE" = cleanup ]; then
  signed -X DELETE "$url/radius-test-persistent"
fi
echo 'Authenticated S3 create, write, read, list, delete and rejected credentials passed'
