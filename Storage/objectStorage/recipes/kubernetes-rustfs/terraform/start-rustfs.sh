#!/bin/sh
set -eu
export LC_ALL=C

fail() {
  echo "$1" >&2
  exit 1
}

case "$BUCKET_NAME" in
  *[!a-z0-9.-]*) fail 'Invalid S3 bucket name' ;;
esac
case "$RUSTFS_ACCESS_KEY:$RUSTFS_SECRET_KEY" in
  *[!A-Za-z0-9:]*|*:*:*) fail 'Invalid S3 credentials' ;;
esac
if ! printf '%s' "$BUCKET_NAME" | grep -Eq '^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$' ||
  printf '%s' "$BUCKET_NAME" | grep -Eq '\.\.|\.-|-\.|^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$|^xn--|^sthree-|^amzn-s3-demo-|-(s3alias|ext-s3|table-s3)$|--(ol-s3|x-s3)$|^rustfs$'; then
  fail 'Invalid S3 bucket name'
fi
if ! printf '%s' "$RUSTFS_ACCESS_KEY" | grep -Eq '^[A-Za-z0-9]{8,128}$' ||
  ! printf '%s' "$RUSTFS_SECRET_KEY" | grep -Eq '^[A-Za-z0-9]{32,128}$' ||
  [ "$RUSTFS_ACCESS_KEY" = rustfsadmin ]; then
  fail 'Invalid S3 credentials: use a non-default alphanumeric ID (8-128) and secret (32-128)'
fi

rm -f /tmp/radius-bucket-ready
/entrypoint.sh rustfs &
server=$!
stop_server() {
  kill -TERM "$server" 2>/dev/null || :
  wait "$server" 2>/dev/null || :
}
trap stop_server EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

request() {
  curl --silent --output /dev/null --write-out '%{http_code}' \
    --connect-timeout 1 --max-time 3 --aws-sigv4 'aws:amz:us-east-1:s3' \
    --user "$RUSTFS_ACCESS_KEY:$RUSTFS_SECRET_KEY" "$@" \
    "http://127.0.0.1:9000/$BUCKET_NAME"
}

attempt=0
while [ "$attempt" -lt 30 ]; do
  kill -0 "$server" 2>/dev/null || fail 'RustFS exited before bucket initialization'
  code=$(request --head) || code=000
  if [ "$code" = 404 ]; then
    code=$(request --request PUT) || code=000
  fi
  case "$code" in
    200|204)
      touch /tmp/radius-bucket-ready
      break
      ;;
    000|408|409|429|5??) ;;
    *) fail "S3 bucket initialization failed: HTTP $code" ;;
  esac
  attempt=$((attempt + 1))
  sleep 2
done
[ -f /tmp/radius-bucket-ready ] || fail 'S3 bucket initialization timed out'
wait "$server"
