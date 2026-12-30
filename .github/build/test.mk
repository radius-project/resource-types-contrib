# ------------------------------------------------------------
# Copyright 2025 The Radius Authors.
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

##@ Testing

RESOURCE_TYPE_ROOT ?=$(shell pwd)
ENVIRONMENT ?= default
WORKSPACE ?= default
RECIPE_TYPE ?= all

.PHONY: build
build: ## Build all resource types and recipes
	@./.github/scripts/build-all.sh "$(RESOURCE_TYPE_ROOT)"

.PHONY: build-kubernetes-recipes
build-kubernetes-recipes: ## Build Kubernetes recipes only
	@RECIPE_PLATFORM_FILTER=kubernetes ./.github/scripts/build-all.sh "$(RESOURCE_TYPE_ROOT)"

.PHONY: build-azure-recipes
build-azure-recipes: ## Build Azure recipes only
	@RECIPE_PLATFORM_FILTER=azure ./.github/scripts/build-all.sh "$(RESOURCE_TYPE_ROOT)"

.PHONY: build-azure-aca-recipes
build-azure-aca-recipes: ## Build Azure Container Apps recipes only
	@RECIPE_PLATFORM_FILTER=azure-aca ./.github/scripts/build-all.sh "$(RESOURCE_TYPE_ROOT)"

.PHONY: test-azure-aca test-azure-aca-containers test-azure-aca-routes test-azure-aca-secrets test-azure-aca-persistent-volumes test-azure-aca-dapr test-aca-e2e
test-azure-aca: test-azure-aca-containers test-azure-aca-routes test-azure-aca-secrets test-azure-aca-persistent-volumes test-azure-aca-dapr ## Offline ACA checks: compile, snapshot and reject invalid inputs (requires Radius Bicep and Node)

test-azure-aca-containers: ## Offline checks for the ACA containers Recipe, the ACA Recipe Pack and the ACA test apps
	@node --test ./.github/scripts/tests/test-azure-aca-containers.js

test-azure-aca-routes: ## Offline checks for the ACA routes Recipe and its test app
	@node --test ./.github/scripts/tests/test-azure-aca-routes.js

test-azure-aca-secrets: ## Offline checks for the ACA secrets Recipe and the shared secrets test app
	@node --test ./.github/scripts/tests/test-azure-aca-secrets.js

test-azure-aca-persistent-volumes: ## Offline checks for the ACA persistent volumes Recipe and its test app
	@node --test ./.github/scripts/tests/test-azure-aca-persistent-volumes.js

test-azure-aca-dapr: ## Offline checks for ACA Dapr Recipes and the shared Dapr test apps
	@node --test ./.github/scripts/tests/test-azure-aca-dapr.js

test-aca-e2e: ## Live ACA test in a new resource group, deleted on exit (requires AZURE_* env vars; KEEP_RESOURCES=1 keeps it)
	@bash ./.github/scripts/test-aca-e2e.sh

.PHONY: build-resource-type
build-resource-type: ## Validate a resource type by running the 'rad resource-type create' and 'bicep publish-extension' commands (requires TYPE_FOLDER parameter)
ifndef TYPE_FOLDER
	$(error TYPE_FOLDER parameter is required. Usage: make build-resource-type TYPE_FOLDER=<resource-type-folder>)
endif
	@./.github/scripts/build-resource-type.sh "$(TYPE_FOLDER)"
	./.github/scripts/update-bicepconfig.sh

.PHONY: test-resource-type-extensions
test-resource-type-extensions: ## Test local extension paths and config references without a cluster
	@bash ./.github/scripts/tests/test-resource-type-extensions.sh

.PHONY: build-bicep-recipe
build-bicep-recipe: ## Build a Bicep recipe at the specified path (requires RECIPE_PATH parameter)
ifndef RECIPE_PATH
	$(error RECIPE_PATH parameter is required. Usage: make build-bicep-recipe RECIPE_PATH=<path-to-bicep-recipe>)
endif
	@echo -e "$(ARROW) Building Bicep recipe at $(RECIPE_PATH)..."
	@./.github/scripts/build-bicep-recipe.sh "$(RECIPE_PATH)"

.PHONY: build-terraform-recipe
build-terraform-recipe: ## Build a Terraform recipe at the specified path (requires RECIPE_PATH parameter)
ifndef RECIPE_PATH
	$(error RECIPE_PATH parameter is required. Usage: make build-terraform-recipe RECIPE_PATH=<path-to-terraform-recipe-directory>)
endif
	@./.github/scripts/build-terraform-recipe.sh "$(RECIPE_PATH)"

.PHONY: generate-recipe-pack
generate-recipe-pack: ## Generate a recipe pack Bicep template from available recipes (set PACK_NAME and OUTPUT_FILE to override defaults)
	@./.github/scripts/generate-recipe-pack.sh "$(RESOURCE_TYPE_ROOT)" "$(PACK_NAME)" "$(OUTPUT_FILE)"

.PHONY: test-generate-recipe-pack-empty
test-generate-recipe-pack-empty: ## Test empty Recipe Pack output cleanup (no live environment needed)
	@bash ./.github/scripts/tests/test-generate-recipe-pack-empty.sh
	@bash ./.github/scripts/tests/test-sqlserver-eula.sh

.PHONY: deploy-recipe-pack
deploy-recipe-pack: ## Deploy a recipe pack using a Bicep template (requires BICEP_FILE parameter)
ifndef BICEP_FILE
	$(error BICEP_FILE parameter is required. Usage: make deploy-recipe-pack BICEP_FILE=<path-to-bicep-file>)
endif
	@./.github/scripts/deploy-recipe-pack.sh "$(BICEP_FILE)" "$(RESOURCE_GROUP)"

.PHONY: validate-recipe-packs
validate-recipe-packs: ## Verify checked-in recipe packs contain only Recipe Pack resources
	@./.github/scripts/validate-recipe-packs.sh
	@node --test ./.github/scripts/tests/test-default-kubernetes-pack.js
	@./.github/scripts/tests/test-validate-recipe-packs.sh
	@./.github/scripts/tests/test-recipe-pack-lib.sh
	@./.github/scripts/tests/test-deploy-all-checked-in-recipe-packs.sh

.PHONY: test-kubernetes-terraform-pack
test-kubernetes-terraform-pack: ## Compile and check the opt-in Terraform Recipe Pack (requires Radius Bicep)
	@node --test ./.github/scripts/tests/test-kubernetes-terraform-pack.js

.PHONY: validate-direct-module-mappings
validate-direct-module-mappings: ## Check direct-module Radius property references and enum comparison literals
	@./.github/scripts/validate-direct-module-mappings.sh
	@./.github/scripts/tests/test-validate-direct-module-mappings.sh

.PHONY: test-direct-module-recipes
test-direct-module-recipes: ## Deploy test apps for every direct-module Recipe Pack entry on a platform group (requires PLATFORM_GROUP; set WORKSPACE/ENVIRONMENT to override defaults)
ifndef PLATFORM_GROUP
	$(error PLATFORM_GROUP parameter is required. Usage: make test-direct-module-recipes PLATFORM_GROUP=<platform-group>)
endif
	@./.github/scripts/test-all-direct-module-recipes.sh "$(PLATFORM_GROUP)" "$(WORKSPACE)" "$(ENVIRONMENT)"

.PHONY: test-recipe-pack-entries
test-recipe-pack-entries: ## Deploy test apps for all runnable checked-in Recipe Pack entries on a platform group (requires PLATFORM_GROUP; set WORKSPACE/ENVIRONMENT to override defaults)
ifndef PLATFORM_GROUP
	$(error PLATFORM_GROUP parameter is required. Usage: make test-recipe-pack-entries PLATFORM_GROUP=<platform-group>)
endif
	@./.github/scripts/test-all-recipe-pack-entries.sh "$(PLATFORM_GROUP)" "$(WORKSPACE)" "$(ENVIRONMENT)"

.PHONY: test-direct-module-recipes-unit
test-direct-module-recipes-unit: test-recipe-pack-entries-unit ## Compatibility alias for the Recipe Pack entry unit test suite

.PHONY: test-redis-connection-integration
test-redis-connection-integration: ## Test the Redis probe with real local TLS Redis (requires Docker and OpenSSL)
	@bash ./.github/scripts/tests/test-redis-connection-integration.sh

.PHONY: test-redis-cluster-commands
test-redis-cluster-commands: ## Test the Redis Cluster command rules the AWS Redis Recipe documents, against a local Valkey cluster (requires Docker and OpenSSL)
	@bash ./.github/scripts/tests/test-redis-cluster-commands.sh

.PHONY: test-recipe-pack-entries-unit
test-recipe-pack-entries-unit: ## Run fixture-based unit tests for all Recipe Pack entry test scripts (no live environment needed)
	@bash ./.github/scripts/tests/test-azure-cli-with-refresh.sh
	@node --test ./.github/scripts/tests/test-azure-test-diagnostics.js
	@bash ./.github/scripts/tests/test-azure-diagnostics-integration.sh
	@./.github/scripts/tests/test-mysql-transport.sh
	@bash ./.github/scripts/tests/test-redis-connection.sh
	@./.github/scripts/tests/test-postgresql-transport.sh
	@./.github/scripts/tests/test-recipe-test-lib.sh
	@bash ./.github/scripts/tests/test-azure-lock-inventory.sh
	@bash ./.github/scripts/tests/test-aci-quota-recovery.sh
	@bash ./.github/scripts/tests/test-openai-isolation.sh
	@bash ./.github/scripts/tests/test-openai-cleanup.sh
	@./.github/scripts/tests/test-test-direct-module-recipe.sh
	@./.github/scripts/tests/test-test-all-direct-module-recipes.sh
	@./.github/scripts/tests/test-test-all-recipe-pack-entries.sh
	@./.github/scripts/tests/test-probe-azure-postgres-capacity.sh
	@./.github/scripts/tests/test-select-azure-test-location.sh
	@bash ./.github/scripts/tests/test-azure-postgres-test-policy.sh
	@bash ./.github/scripts/tests/test-aca-e2e-cleanup.sh
	@bash ./.github/scripts/tests/test-azure-postgres-workflow.sh

.PHONY: test-recipe-platform-filter
test-recipe-platform-filter: ## Compare build and discovery platform filters using offline fixtures
	@bash ./.github/scripts/tests/test-recipe-platform-filter.sh

.PHONY: test-openai-isolation
test-openai-isolation: ## Check OpenAI test selection and isolated workflows without Azure
	@bash ./.github/scripts/tests/test-openai-isolation.sh
	@bash ./.github/scripts/tests/test-openai-cleanup.sh

.PHONY: test-azure-secret-inputs
test-azure-secret-inputs: ## Run Azure secret input tests in a temporary directory (requires Terraform 1.7+)
	@set -eu; \
	test_dir=$$(mktemp -d "$${TMPDIR:-/tmp}/rtc-azure-secret-inputs-XXXXXX"); \
	trap 'rm -rf "$$test_dir"' EXIT; \
	cp -R Security/secrets/recipes/azure/terraform/. "$$test_dir/"; \
	terraform -chdir="$$test_dir" init -backend=false -input=false; \
	terraform -chdir="$$test_dir" test -no-color

.PHONY: test-objectstorage-contract
test-objectstorage-contract: ## Check Blob snapshots, probe parity, and Secret/consumer helper fixtures
	@node --test ./.github/scripts/tests/test-objectstorage.js
	@bash ./.github/scripts/tests/test-objectstorage-secret.sh
	@bash ./.github/scripts/tests/test-objectstorage-consumer.sh

.PHONY: test-objectstorage-inputs
test-objectstorage-inputs: ## Check Blob Terraform in a temporary module without packaging provider files
	@set -eu; \
	test_dir=$$(mktemp -d "$${TMPDIR:-/tmp}/rtc-objectstorage-inputs-XXXXXX"); \
	trap 'rm -rf "$$test_dir"' EXIT; \
	cp -R Storage/objectStorage/recipes/kubernetes/terraform/. "$$test_dir/"; \
	terraform -chdir="$$test_dir" init -backend=false -input=false; \
	terraform -chdir="$$test_dir" fmt -check -recursive; \
	terraform -chdir="$$test_dir" validate -no-color; \
	terraform -chdir="$$test_dir" test -no-color

.PHONY: test-postgresql-settings
test-postgresql-settings: ## Check PostgreSQL settings, Azure snapshots, and SQL initialization (requires Radius Bicep and Node)
	@node --test ./.github/scripts/tests/test-postgresql-settings.js
	@bash ./.github/scripts/tests/test-postgresql-init.sh
	@bash ./.github/scripts/tests/test-postgresql-features.sh

.PHONY: test-postgresql-inputs
test-postgresql-inputs: ## Test PostgreSQL Kubernetes settings with a mock provider (requires Terraform 1.7+)
	@set -eu; \
	test_dir=$$(mktemp -d "$${TMPDIR:-/tmp}/rtc-postgresql-inputs-XXXXXX"); \
	trap 'rm -rf "$$test_dir"' EXIT; \
	cp -R Data/postgreSqlDatabases/recipes/kubernetes/terraform/. "$$test_dir/"; \
	terraform -chdir="$$test_dir" init -backend=false -input=false; \
	terraform -chdir="$$test_dir" test -no-color

.PHONY: test-sqlserver-inputs
test-sqlserver-inputs: ## Test SQL Server in a temporary module (requires Terraform 1.7+)
	@set -eu; \
	test_dir=$$(mktemp -d "$${TMPDIR:-/tmp}/rtc-sqlserver-inputs-XXXXXX"); \
	trap 'rm -rf "$$test_dir"' EXIT; \
	cp Data/sqlServerDatabases/recipes/kubernetes/terraform/main.tf Data/sqlServerDatabases/recipes/kubernetes/terraform/bootstrap.sh "$$test_dir/"; \
	cp -R Data/sqlServerDatabases/recipes/kubernetes/terraform/tests "$$test_dir/"; \
	terraform -chdir="$$test_dir" init -backend=false -input=false; \
	terraform -chdir="$$test_dir" validate -no-color; \
	terraform -chdir="$$test_dir" test -no-color

.PHONY: test-kafka-inputs
test-kafka-inputs: ## Test Kafka in a temporary module; keep provider files out of Recipe archives (requires Terraform 1.7+)
	@set -eu; \
	test_dir=$$(mktemp -d "$${TMPDIR:-/tmp}/rtc-kafka-inputs-XXXXXX"); \
	trap 'rm -rf "$$test_dir"' EXIT; \
	cp -R Messaging/kafka/recipes/kubernetes/terraform/. "$$test_dir/"; \
	terraform -chdir="$$test_dir" init -backend=false -input=false; \
	terraform -chdir="$$test_dir" validate -no-color; \
	terraform -chdir="$$test_dir" test -no-color -test-directory=contract-tests
	@bash ./.github/scripts/tests/test-kafka-packaging.sh

.PHONY: test-aws-recipe-checks-job
test-aws-recipe-checks-job: ## Check that the AWS Recipe checks job needs every Recipe job and fails unless all succeed (requires yq and jq)
	@bash ./.github/scripts/tests/test-aws-recipe-checks-job.sh

.PHONY: test-bicepconfig
test-bicepconfig: ## Run offline Bicep extension configuration tests
	@./.github/scripts/tests/test-update-bicepconfig.sh

.PHONY: update-rds-ca-bundles
update-rds-ca-bundles: ## Download the Amazon RDS regional CA bundles that the AWS database Recipes use into Data/shared/aws-rds-ca (requires curl and openssl)
	@bash ./.github/scripts/update-rds-ca-bundles.sh

.PHONY: test-rds-ca-checks
test-rds-ca-checks: ## Test the checks that the Amazon RDS CA bundles hold only self-signed root CAs, offline (requires openssl)
	@bash ./.github/scripts/tests/test-rds-ca-checks.sh

.PHONY: check-rds-ca-bundles
check-rds-ca-bundles: ## Fail if the Amazon RDS CA bundles in Data/shared/aws-rds-ca differ from AWS (requires curl and openssl)
	@bash ./.github/scripts/update-rds-ca-bundles.sh --check

.PHONY: update-env-recipe-pack
update-env-recipe-pack: ## Update environment with recipe pack ID (requires RECIPE_PACK_NAME and optionally RESOURCE_GROUP and ENVIRONMENT)
ifndef RECIPE_PACK_NAME
	$(error RECIPE_PACK_NAME parameter is required. Usage: make update-env-recipe-pack RECIPE_PACK_NAME=<pack-name>)
endif
	@RESOURCE_GROUP=$${RESOURCE_GROUP:-default} ENVIRONMENT=$${ENVIRONMENT:-default} && \
	RECIPE_PACK_ID="/planes/radius/local/resourcegroups/$$RESOURCE_GROUP/providers/Radius.Core/recipePacks/$(RECIPE_PACK_NAME)" && \
	echo "==> Updating environment $$ENVIRONMENT with recipe pack ID: $$RECIPE_PACK_ID" && \
	rad env update "$$ENVIRONMENT" --recipe-packs $(RECIPE_PACK_NAME)

.PHONY: test
test: ## Run recipe tests (assumes a Recipe Pack with the recipes is attached to the Environment)
	@./.github/scripts/test-all-recipes.sh "$(RESOURCE_TYPE_ROOT)" "$(ENVIRONMENT)" "$(RECIPE_TYPE)"

.PHONY: test-kubernetes-recipes
test-kubernetes-recipes: ## Run recipe tests for Kubernetes platform only
	@RECIPE_PLATFORM_FILTER=kubernetes ./.github/scripts/test-all-recipes.sh "$(RESOURCE_TYPE_ROOT)"

.PHONY: test-azure-recipes
test-azure-recipes: ## Run recipe tests for Azure platform only (requires Azure configuration)
	@RECIPE_PLATFORM_FILTER=azure ./.github/scripts/test-all-recipes.sh "$(RESOURCE_TYPE_ROOT)"

.PHONY: list-resource-types
list-resource-types: ## List resource type folders under the specified root
	@./.github/scripts/list-resource-type-folders.sh "$(RESOURCE_TYPE_ROOT)"

.PHONY: test-recipe-discovery
test-recipe-discovery: ## Run offline tests for recipe discovery and scan errors
	@bash ./.github/scripts/tests/test-recipe-discovery.sh

.PHONY: list-recipes
list-recipes: ## List all recipe folders (Bicep and Terraform) under the specified root
	@./.github/scripts/list-recipe-folders.sh "$(RESOURCE_TYPE_ROOT)"
