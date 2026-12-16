#!/bin/bash
# Share the revision checks with the competing clients.
set -euo pipefail
exec node "$(dirname "$0")/observe.js" "$@"
