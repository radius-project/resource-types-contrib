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

# Checks for the Amazon RDS CA bundles in Data/shared/aws-rds-ca. Requires
# openssl.

# Fails unless every certificate in a PEM file is a self-signed Amazon RDS
# root CA for the Region: named for the Region, a CA, and with a valid
# self-signature. OpenSSL skips a trust anchor's self-signature without
# -check_ss_sig, and a matching subject and issuer don't prove one. Prints the
# number of certificates. Arguments: the Region and the PEM file.
rtc_check_rds_root_cas() {
    local region="$1" file="$2" dir cert subject count=0
    dir="$(mktemp -d "${TMPDIR:-/tmp}/rds-ca-XXXXXX")"
    awk -v dir="${dir}" '/BEGIN CERTIFICATE/ { n++ } n { print > (dir "/" n ".pem") }' "${file}"
    for cert in "${dir}"/*.pem; do
        [[ -f "${cert}" ]] || continue
        subject="$(openssl x509 -in "${cert}" -noout -subject -nameopt RFC2253)"
        if [[ "${subject}" != *"CN=Amazon RDS ${region} Root CA "* ]] ||
            ! openssl x509 -in "${cert}" -noout -ext basicConstraints | grep -q 'CA:TRUE' ||
            ! openssl verify -x509_strict -check_ss_sig -no_check_time -CAfile "${cert}" "${cert}" >/dev/null; then
            echo "Error: a certificate for ${region} isn't a self-signed ${region} root CA: ${subject}" >&2
            rm -rf "${dir}"
            return 1
        fi
        count=$((count + 1))
    done
    rm -rf "${dir}"
    echo "${count}"
}
