mock_provider "kubernetes" {
  mock_data "kubernetes_secret" {
    defaults = {
      data = {
        password = "fixture @:/?#[]%&+ password"
      }
    }
  }
}

variables {
  context = {
    application = null
    environment = null
    runtime     = { kubernetes = { namespace = "mongo-test" } }
    resource = {
      id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Data/mongoDatabases/mongo"
      name       = "mongo"
      type       = "Radius.Data/mongoDatabases"
      properties = {}
    }
  }
}

run "generated_credentials" {
  command = apply

  assert {
    condition     = length(random_password.mongo[0].result) == 32 && kubernetes_secret.credentials[0].data.password == random_password.mongo[0].result
    error_message = "Generate a random password and store it in the Kubernetes Secret."
  }
  assert {
    condition     = tonumber(kubernetes_deployment.mongo.spec[0].replicas) == 1 && kubernetes_deployment.mongo.spec[0].strategy[0].type == "Recreate" && kubernetes_persistent_volume_claim.data.wait_until_bound == false
    error_message = "Use one database process and allow delayed volume binding."
  }
  assert {
    condition     = kubernetes_deployment.mongo.spec[0].template[0].spec[0].container[0].env[1].value_from[0].secret_key_ref[0].name == "mongo-mongodb-credentials" && kubernetes_deployment.mongo.spec[0].template[0].spec[0].volume[0].persistent_volume_claim[0].claim_name == "mongo-mongodb-data"
    error_message = "Wire the password Secret and persistent data volume into the Pod."
  }
  assert {
    condition = output.result.values == {
      database = "mongo_db"
      endpoint = "mongodb://mongo-mongodb.mongo-test.svc.cluster.local:27017"
    } && startswith(output.result.secrets.connectionString, "mongodb://radius:") && endswith(output.result.secrets.connectionString, "/mongo_db?authSource=admin")
    error_message = "Return the schema's public properties and an authenticated connection string."
  }
  assert {
    condition = toset(output.result.resources) == toset([
      "/planes/kubernetes/local/namespaces/mongo-test/providers/core/Secret/mongo-mongodb-credentials",
      "/planes/kubernetes/local/namespaces/mongo-test/providers/core/PersistentVolumeClaim/mongo-mongodb-data",
      "/planes/kubernetes/local/namespaces/mongo-test/providers/apps/Deployment/mongo-mongodb",
      "/planes/kubernetes/local/namespaces/mongo-test/providers/core/Service/mongo-mongodb"
    ])
    error_message = "Track all four Kubernetes objects for Radius cleanup."
  }
  assert {
    condition     = kubernetes_deployment.mongo.metadata[0].namespace == "mongo-test" && kubernetes_secret.credentials[0].metadata[0].namespace == "mongo-test" && kubernetes_persistent_volume_claim.data.metadata[0].namespace == "mongo-test" && kubernetes_service.mongo.metadata[0].namespace == "mongo-test"
    error_message = "Use the context namespace for every object."
  }
}

run "redeployment" {
  command = apply

  assert {
    condition     = output.result.secrets.connectionString == run.generated_credentials.result.secrets.connectionString
    error_message = "An unchanged deployment must retain its generated password."
  }
}

run "existing_secret_and_database" {
  command = apply

  variables {
    mongoCredentialsSecretName = "operator-mongo-credentials"
    context = {
      runtime = { kubernetes = { namespace = "other-namespace" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Data/mongoDatabases/orders"
        name       = "orders"
        type       = "Radius.Data/mongoDatabases"
        properties = { database = "orders-v2" }
      }
    }
  }

  assert {
    condition     = length(random_password.mongo) == 0 && length(kubernetes_secret.credentials) == 0 && data.kubernetes_secret.credentials[0].metadata[0].namespace == "other-namespace"
    error_message = "Read the operator Secret without creating credentials."
  }
  assert {
    condition     = length(output.result.resources) == 3 && !contains(output.result.resources, "/planes/kubernetes/local/namespaces/other-namespace/providers/core/Secret/operator-mongo-credentials") && kubernetes_deployment.mongo.spec[0].template[0].spec[0].container[0].env[1].value_from[0].secret_key_ref[0].name == "operator-mongo-credentials"
    error_message = "Use the operator Secret but never delete it with the recipe."
  }
  assert {
    condition     = output.result.secrets.connectionString == "mongodb://radius:fixture%20%40%3A%2F%3F%23%5B%5D%25%26%2B%20password@orders-mongodb.other-namespace.svc.cluster.local:27017/orders-v2?authSource=admin"
    error_message = "Encode URI delimiters and spaces without changing the actual password."
  }
}

run "reject_empty_secret_name" {
  command = plan
  variables {
    mongoCredentialsSecretName = ""
  }
  expect_failures = [var.mongoCredentialsSecretName]
}

run "mixed_case_names" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "mongo-test" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Data/mongoDatabases/OrdersDb"
        name       = "OrdersDb"
        type       = "Radius.Data/mongoDatabases"
        properties = {}
      }
    }
  }
  assert {
    condition     = can(regex("^[a-z][a-z0-9-]*[a-z0-9]$", kubernetes_service.mongo.metadata[0].name)) && startswith(kubernetes_service.mongo.metadata[0].name, "ordersdb-") && kubernetes_service.mongo.metadata[0].name != "ordersdb-mongodb"
    error_message = "Normalize mixed-case names without merging their identity with a lowercase resource."
  }
}

run "long_names" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "mongo-test" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Data/mongoDatabases/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        name       = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        type       = "Radius.Data/mongoDatabases"
        properties = {}
      }
    }
  }
  assert {
    condition     = length(kubernetes_service.mongo.metadata[0].name) <= 63 && length(kubernetes_secret.credentials[0].metadata[0].name) <= 63 && length(kubernetes_persistent_volume_claim.data.metadata[0].name) <= 63 && length(kubernetes_deployment.mongo.metadata[0].name) <= 63
    error_message = "Bound every generated Kubernetes name, including the credential Secret."
  }
  assert {
    condition     = kubernetes_deployment.mongo.metadata[0].name == kubernetes_service.mongo.metadata[0].name && kubernetes_deployment.mongo.spec[0].template[0].spec[0].volume[0].persistent_volume_claim[0].claim_name == kubernetes_persistent_volume_claim.data.metadata[0].name && kubernetes_deployment.mongo.spec[0].template[0].spec[0].container[0].env[1].value_from[0].secret_key_ref[0].name == kubernetes_secret.credentials[0].metadata[0].name
    error_message = "Use bounded names consistently in workload references."
  }
}

run "distinct_long_names" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "mongo-test" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Data/mongoDatabases/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab"
        name       = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab"
        type       = "Radius.Data/mongoDatabases"
        properties = {}
      }
    }
  }
  assert {
    condition     = output.result.values.endpoint != run.long_names.result.values.endpoint
    error_message = "Long resource names with a common prefix must have distinct service names."
  }
}
