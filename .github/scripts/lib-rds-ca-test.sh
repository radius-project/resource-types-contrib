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

# shellcheck source=.github/scripts/lib-rds-ca.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib-rds-ca.sh"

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
    local count pem

    [[ -f "${bundle}" ]] || { echo "no bundle for ${region}" >&2; return 1; }
    jq -e --arg name "${name}" --arg namespace "${namespace}" --rawfile pem "${bundle}" '
      .metadata.name == $name and .metadata.namespace == $namespace and
      .type == "Opaque" and (has("data") | not) and
      (.stringData | keys) == ["ca.pem"] and .stringData["ca.pem"] == $pem
    ' <<<"${secret}" >/dev/null || {
        echo "the CA Secret must be ${namespace}/${name}, Opaque, with only ca.pem holding the ${region} bundle: $(jq -c '.metadata, (.stringData | keys)' <<<"${secret}")" >&2
        return 1
    }

    pem="$(mktemp "${TMPDIR:-/tmp}/rds-ca-XXXXXX")"
    jq -r '.stringData["ca.pem"]' <<<"${secret}" >"${pem}"
    count="$(rtc_check_rds_root_cas "${region}" "${pem}")" || count=0
    rm -f "${pem}"
    (( count > 0 )) || { echo "ca.pem must hold only the ${region} root CAs, and at least one" >&2; return 1; }
}

# Fails unless the Recipe result keeps the CA Secret out of resources, so no
# resource owns the Secret that others with the same name and engine in the
# namespace share, and keeps the CA out of values and secrets, which become
# environment variables. Arguments: the result as JSON and the Secret name.
rtc_check_rds_ca_result() {
    local result="$1" name="$2"
    jq -e --arg name "${name}" '
      ([.resources[]? | select(endswith("/providers/core/Secret/" + $name))] | length) == 0 and
      ([.values, .secrets] | tostring | (contains("BEGIN CERTIFICATE") or contains("rds-ca")) | not)
    ' <<<"${result}" >/dev/null || {
        echo "the result must not list Secret ${name} in resources or put the CA in values or secrets: $(jq -c . <<<"${result}")" >&2
        return 1
    }
}

# Fails unless two resources with the same name and engine but different
# Radius resource IDs, in one namespace, get the same CA Secret name and
# content, so either can be deleted without breaking the other. Arguments:
# the two CA Secrets as JSON.
rtc_check_rds_ca_shared() {
    jq -e -n --argjson a "$1" --argjson b "$2" '
      $a.metadata.name == $b.metadata.name and $a.metadata.namespace == $b.metadata.namespace and
      $a.stringData == $b.stringData and $a.type == $b.type
    ' >/dev/null || {
        echo "resources with the same name and engine must share one CA Secret: $(jq -c '.metadata' <<<"$1") $(jq -c '.metadata' <<<"$2")" >&2
        return 1
    }
}
