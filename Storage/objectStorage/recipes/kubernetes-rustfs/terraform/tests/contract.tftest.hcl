mock_provider "kubernetes" {}
variables {
  context = {
    resource = {
      id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Storage/objectStorage/store"
      name       = "store"
      properties = { containerName = "data" }
    }
    runtime = { kubernetes = { namespace = "existing-test-namespace" } }
  }
}

run "create" {
  command = apply
  assert {
    condition     = output.result.values.protocol == "s3" && output.result.values.forcePathStyle && output.result.values.region == "us-east-1"
    error_message = "The output must expose the explicit S3 contract."
  }
  assert {
    condition     = toset(keys(output.result.secrets)) == toset(["secretAccessKey"]) && !can(output.result.values.accountName) && !can(output.result.secrets.connectionString)
    error_message = "S3 must not expose dummy Blob values."
  }
  assert {
    condition     = length(output.result.resources) == 4 && length(kubernetes_secret_v1.credentials.data.secretAccessKey) == 48
    error_message = "All owned resources and a persistent secret must be returned."
  }
  assert {
    condition     = kubernetes_deployment_v1.store.spec[0].strategy[0].type == "Recreate" && kubernetes_deployment_v1.store.spec[0].replicas == "1"
    error_message = "A single writer must own the RWO volume."
  }
  assert {
    condition     = kubernetes_deployment_v1.store.spec[0].selector[0].match_labels == kubernetes_service_v1.store.spec[0].selector
    error_message = "The Service must use the exact resource-ID-scoped selector."
  }
  assert {
    condition     = strcontains(kubernetes_deployment_v1.store.spec[0].template[0].spec[0].container[0].command[2], "$$(request")
    error_message = "Pod arguments must escape kubelet command substitution."
  }
}

run "redeploy" {
  command = apply
  assert {
    condition     = output.result.secrets.secretAccessKey == run.create.result.secrets.secretAccessKey && output.result.values.accessKeyId == run.create.result.values.accessKeyId
    error_message = "Unchanged Terraform state must retain credentials."
  }
}

run "isolate_same_display_name" {
  command = plan
  variables {
    context = {
      resource = {
        id         = "/planes/radius/local/resourceGroups/another/providers/Radius.Storage/objectStorage/store"
        name       = "store"
        properties = {}
      }
      runtime = { kubernetes = { namespace = "existing-test-namespace" } }
    }
  }
  assert {
    condition     = output.result.values.endpoint != run.create.result.values.endpoint && output.result.values.accessKeyId != run.create.result.values.accessKeyId
    error_message = "Equal display names under different full Radius IDs must not collide."
  }
}

run "invalid_bucket" {
  command = plan
  variables {
    context = {
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Storage/objectStorage/store"
        name       = "store"
        properties = { containerName = "bad..bucket" }
      }
      runtime = { kubernetes = { namespace = "existing-test-namespace" } }
    }
  }
  expect_failures = [var.context]
}
