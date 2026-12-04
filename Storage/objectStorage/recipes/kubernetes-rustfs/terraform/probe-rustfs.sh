#!/bin/sh
set -eu
test -f /tmp/radius-bucket-ready
exec curl --fail --silent --output /dev/null --head --connect-timeout 1 --max-time 3 \
  --aws-sigv4 'aws:amz:us-east-1:s3' --user "$RUSTFS_ACCESS_KEY:$RUSTFS_SECRET_KEY" \
  "http://127.0.0.1:9000/$BUCKET_NAME"
