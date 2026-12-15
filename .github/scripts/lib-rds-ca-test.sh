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

# Helpers for the contract tests of the AWS database Recipes that create the
# <name>-<engine>-rds-ca Secret with the Amazon RDS CA bundle (Data/shared/aws-rds-ca).
# Requires jq and openssl.

# Copies a Recipe, given by its path from the repository root, and
# Data/shared, which it imports, to a directory with the same layout. Prints
# the path of the copy. Arguments: the repository root, the Recipe path, and
# the directory.
rtc_stage_data_recipe() {
    local root="$1" recipe="$2" dir="$3"
    mkdir -p "${dir}/$(dirname "${recipe}")"
    cp -R "${root}/Data/shared" "${dir}/Data/"
    cp "${root}/${recipe}" "${dir}/${recipe}"
    echo "${dir}/${recipe}"
}

# Fails unless the JSON Secret holds only ca.pem with the bundle for the
# Region, in the given namespace and name, and every certificate in it is a
# self-signed Amazon RDS root CA for the Region. Arguments: the repository
# root, the Secret as JSON, the Secret name, the namespace, and the Region.
rtc_check_rds_ca_secret() {
    local root="$1" secret="$2" name="$3" namespace="$4" region="$5"
    local bundle="${root}/Data/shared/aws-rds-ca/bundles/${region}-bundle.pem"
    local dir subject count=0

    [[ -f "${bundle}" ]] || { echo "no bundle for ${region}" >&2; return 1; }
    jq -e --arg name "${name}" --arg namespace "${namespace}" --rawfile pem "${bundle}" '
      .metadata.name == $name and .metadata.namespace == $namespace and
      .type == "Opaque" and (has("data") | not) and
      (.stringData | keys) == ["ca.pem"] and .stringData["ca.pem"] == $pem
    ' <<<"${secret}" >/dev/null || {
        echo "the CA Secret must be ${namespace}/${name}, Opaque, with only ca.pem holding the ${region} bundle: $(jq -c '.metadata, (.stringData | keys)' <<<"${secret}")" >&2
        return 1
    }

    # Each certificate must verify against the bundle by itself, which holds
    # only for a self-signed root that the bundle trusts.
    dir="$(mktemp -d "${TMPDIR:-/tmp}/rds-ca-XXXXXX")"
    jq -r '.stringData["ca.pem"]' <<<"${secret}" >"${dir}/ca.pem"
    awk -v dir="${dir}" '/BEGIN CERTIFICATE/ { n++ } n { print > (dir "/cert-" n ".pem") }' "${dir}/ca.pem"
    for cert in "${dir}"/cert-*.pem; do
        subject="$(openssl x509 -in "${cert}" -noout -subject -nameopt RFC2253)"
        if [[ "${subject}" != *"CN=Amazon RDS ${region} Root CA "* ]] ||
            ! openssl verify -x509_strict -no_check_time -CAfile "${cert}" "${cert}" >/dev/null; then
            echo "ca.pem has a certificate that isn't a self-signed ${region} root CA: ${subject}" >&2
            rm -rf "${dir}"
            return 1
        fi
        count=$((count + 1))
    done
    rm -rf "${dir}"
    (( count > 0 )) || { echo "ca.pem has no certificates" >&2; return 1; }
}

# Fails unless the Recipe result lists the CA Secret in resources, so that
# deleting the app deletes it, and has no CA in values or secrets, which
# become environment variables. Arguments: the result as JSON, the
# namespace, and the Secret name.
rtc_check_rds_ca_result() {
    local result="$1" namespace="$2" name="$3"
    jq -e --arg id "/planes/kubernetes/local/namespaces/${namespace}/providers/core/Secret/${name}" '
      (.resources | index($id)) != null and
      ([.values, .secrets] | tostring | (contains("BEGIN CERTIFICATE") or contains("rds-ca")) | not)
    ' <<<"${result}" >/dev/null || {
        echo "the result must list Secret ${namespace}/${name} in resources and keep the CA out of values and secrets: $(jq -c . <<<"${result}")" >&2
        return 1
    }
}
