#!/bin/bash

# ------------------------------------------------------------
# Copyright 2026 The Radius Authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ------------------------------------------------------------

# Checks rtc_check_rds_root_cas, which guards the Amazon RDS CA bundles that
# the AWS database Recipes ship, with generated certificates: a self-signed CA
# passes, and a certificate that isn't a CA, has a broken self-signature, or
# names another Region fails. Also checks every checked-in bundle. Requires
# openssl.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=.github/scripts/lib-rds-ca.sh
source "${REPO_ROOT}/.github/scripts/lib-rds-ca.sh"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rds-ca-checks-XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

# Writes a self-signed certificate. Arguments: the file, the common name, and
# the basicConstraints value.
certificate() {
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -keyout "${WORK_DIR}/key.pem" \
        -subj "/CN=$2" -addext "basicConstraints=critical,$3" -out "$1" 2>/dev/null
}

expect_pass() {
    rtc_check_rds_root_cas us-east-2 "$1" >/dev/null 2>&1 || fail "$2 must pass"
}

expect_fail() {
    if rtc_check_rds_root_cas us-east-2 "$1" >/dev/null 2>&1; then
        fail "$2 must fail"
    fi
}

certificate "${WORK_DIR}/ca.pem" "Amazon RDS us-east-2 Root CA RSA2048 G1" "CA:TRUE"
expect_pass "${WORK_DIR}/ca.pem" "a self-signed CA for the Region"

certificate "${WORK_DIR}/leaf.pem" "Amazon RDS us-east-2 Root CA RSA2048 G1" "CA:FALSE"
expect_fail "${WORK_DIR}/leaf.pem" "a certificate that isn't a CA"
cat "${WORK_DIR}/ca.pem" "${WORK_DIR}/leaf.pem" >"${WORK_DIR}/mixed.pem"
expect_fail "${WORK_DIR}/mixed.pem" "a bundle with one certificate that isn't a CA"

certificate "${WORK_DIR}/other.pem" "Amazon RDS us-west-2 Root CA RSA2048 G1" "CA:TRUE"
expect_fail "${WORK_DIR}/other.pem" "a CA for another Region"

# Flip a byte of the signature, at the end of the DER encoding.
openssl x509 -in "${WORK_DIR}/ca.pem" -outform DER -out "${WORK_DIR}/ca.der"
size="$(wc -c <"${WORK_DIR}/ca.der")"
offset=$((size - 5))
byte="$(od -An -tu1 -j "${offset}" -N1 "${WORK_DIR}/ca.der" | tr -d ' ')"
{
    head -c "${offset}" "${WORK_DIR}/ca.der"
    printf '%b' "\\$(printf '%03o' $(( byte ^ 255 )))"
    tail -c 4 "${WORK_DIR}/ca.der"
} >"${WORK_DIR}/bad.der"
openssl x509 -inform DER -in "${WORK_DIR}/bad.der" -out "${WORK_DIR}/badsig.pem"
expect_fail "${WORK_DIR}/badsig.pem" "a CA with a broken self-signature"

: >"${WORK_DIR}/empty.pem"
[[ "$(rtc_check_rds_root_cas us-east-2 "${WORK_DIR}/empty.pem")" == 0 ]] || fail "an empty file must have no certificates"

for bundle in "${REPO_ROOT}"/Data/shared/aws-rds-ca/bundles/*-bundle.pem; do
    region="$(basename "${bundle}" -bundle.pem)"
    count="$(rtc_check_rds_root_cas "${region}" "${bundle}")" || fail "the ${region} bundle must hold only ${region} root CAs"
    (( count > 0 )) || fail "the ${region} bundle is empty"
done

echo "RDS CA checks passed"
