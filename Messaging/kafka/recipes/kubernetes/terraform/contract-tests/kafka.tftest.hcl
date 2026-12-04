mock_provider "kubernetes" {}

variables {
  context = {
    application = null
    environment = null
    runtime     = { kubernetes = { namespace = "kafka-test" } }
    resource = {
      id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Messaging/kafka/broker"
      name       = "broker"
      type       = "Radius.Messaging/kafka"
      properties = {}
    }
  }
}

run "defaults" {
  command = plan

  assert {
    condition = (
      local.broker_environment.RADIUS_KAFKA_TOPIC == "events" &&
      local.resource_name == "kafka-6f58dbd3557b573992d840841d809113" &&
      local.broker_environment.KAFKA_ADVERTISED_LISTENERS == "PLAINTEXT://${local.host}:9092,INTERNAL://127.0.0.1:19092" &&
      output.result.values.host == "${local.resource_name}.kafka-test.svc.cluster.local" &&
      output.result.secrets.connectionString == "${local.host}:9092"
    )
    error_message = "Use native Kafka bootstrap addresses and the default topic, not Event Hubs settings."
  }
  assert {
    condition = (
      kubernetes_deployment_v1.kafka.spec[0].replicas == "1" &&
      kubernetes_deployment_v1.kafka.spec[0].strategy[0].type == "Recreate" &&
      kubernetes_deployment_v1.kafka.spec[0].template[0].spec[0].volume[0].persistent_volume_claim[0].claim_name == "${local.resource_name}-data" &&
      kubernetes_persistent_volume_claim_v1.data.spec[0].resources[0].requests.storage == "1Gi" &&
      !kubernetes_persistent_volume_claim_v1.data.wait_until_bound &&
      kubernetes_service_v1.kafka.spec[0].publish_not_ready_addresses != true
    )
    error_message = "Retain data across single-broker updates, allow storage scheduling, and expose only ready endpoints."
  }
  assert {
    condition = (
      length(output.result.resources) == 3 &&
      contains(output.result.resources, "/planes/kubernetes/local/namespaces/kafka-test/providers/core/PersistentVolumeClaim/${local.resource_name}-data") &&
      contains(output.result.resources, "/planes/kubernetes/local/namespaces/kafka-test/providers/core/Service/${local.resource_name}") &&
      contains(output.result.resources, "/planes/kubernetes/local/namespaces/kafka-test/providers/apps/Deployment/${local.resource_name}")
    )
    error_message = "Track every created resource, including the PVC, for Radius cleanup."
  }
  assert {
    condition = (
      kubernetes_deployment_v1.kafka.metadata[0].name == local.resource_name &&
      kubernetes_service_v1.kafka.metadata[0].name == local.resource_name &&
      kubernetes_persistent_volume_claim_v1.data.metadata[0].name == "${local.resource_name}-data" &&
      kubernetes_deployment_v1.kafka.spec[0].selector[0].match_labels["radapp.io/kafka-id"] == local.resource_name &&
      kubernetes_service_v1.kafka.spec[0].selector["radapp.io/kafka-id"] == local.resource_name &&
      kubernetes_deployment_v1.kafka.spec[0].template[0].metadata[0].labels["radapp.io/kafka-id"] == local.resource_name &&
      !kubernetes_deployment_v1.kafka.spec[0].template[0].spec[0].enable_service_links
    )
    error_message = "Use one full-ID identity for objects and selectors, and exclude Service-generated Kafka settings."
  }
  assert {
    condition = (
      kubernetes_deployment_v1.kafka.spec[0].template[0].spec[0].container[0].lifecycle[0].post_start[0].exec[0].command[2] == file("${path.module}/create-topic.sh") &&
      kubernetes_deployment_v1.kafka.spec[0].template[0].spec[0].container[0].readiness_probe[0].exec[0].command[2] == file("${path.module}/check-topic.sh") &&
      local.broker_environment.KAFKA_LISTENERS == "PLAINTEXT://:9092,INTERNAL://127.0.0.1:19092,CONTROLLER://127.0.0.1:9093" &&
      local.broker_environment.KAFKA_CONTROLLER_QUORUM_VOTERS == "1@127.0.0.1:9093" &&
      local.broker_environment.KAFKA_INTER_BROKER_LISTENER_NAME == "INTERNAL" &&
      local.broker_environment.KAFKA_LISTENER_SECURITY_PROTOCOL_MAP == "CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT,INTERNAL:PLAINTEXT" &&
      strcontains(file("${path.module}/create-topic.sh"), "--bootstrap-server 127.0.0.1:19092") &&
      length(kubernetes_service_v1.kafka.spec[0].port) == 1 &&
      kubernetes_service_v1.kafka.spec[0].port[0].port == 9092
    )
    error_message = "Startup and readiness must use loopback metadata before the Pod IP is published; expose only the client listener."
  }
  assert {
    condition = (
      local.cluster_id == "b1jb01V7VzmS2ECEHYCREw" &&
      tonumber(local.broker_environment.KAFKA_LOG_SEGMENT_BYTES) < tonumber(local.broker_environment.KAFKA_LOG_RETENTION_BYTES) &&
      tonumber(local.broker_environment.KAFKA_LOG_RETENTION_BYTES) + 2 * tonumber(local.broker_environment.KAFKA_LOG_SEGMENT_BYTES) + tonumber(local.broker_environment.KAFKA_METADATA_MAX_RETENTION_BYTES) < 536870912 &&
      local.broker_environment.KAFKA_OFFSETS_TOPIC_NUM_PARTITIONS == "1" &&
      local.broker_environment.KAFKA_TRANSACTION_STATE_LOG_NUM_PARTITIONS == "1"
    )
    error_message = "Use a resource-specific valid Kafka UUID and bounded logs with headroom on the 1 GiB claim."
  }
}

run "custom_topic" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "other" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Messaging/kafka/custom"
        name       = "custom"
        type       = "Radius.Messaging/kafka"
        properties = { topic = "order.events-1" }
      }
    }
  }
  assert {
    condition = (
      local.broker_environment.RADIUS_KAFKA_TOPIC == "order.events-1" &&
      local.broker_environment.KAFKA_ADVERTISED_LISTENERS == "PLAINTEXT://${local.resource_name}.other.svc.cluster.local:9092,INTERNAL://127.0.0.1:19092" &&
      local.labels["radapp.io/application"] == ""
    )
    error_message = "Honor the requested topic and namespace when optional application context is absent."
  }
}

run "same_name_other_group" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "kafka-test" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/other/providers/Radius.Messaging/kafka/broker"
        name       = "broker"
        type       = "Radius.Messaging/kafka"
        properties = {}
      }
    }
  }
  assert {
    condition     = output.result.values.host != run.defaults.result.values.host && can(regex("^kafka-[a-f0-9]{32}$", local.resource_name)) && local.cluster_id != "b1jb01V7VzmS2ECEHYCREw"
    error_message = "Same-name resources in different Radius groups must have distinct bounded identities."
  }
}

run "long_name" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "kafka-test" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Messaging/kafka/${join("", [for i in range(100) : "b"])}"
        name       = join("", [for i in range(100) : "b"])
        type       = "Radius.Messaging/kafka"
        properties = {}
      }
    }
  }
  assert {
    condition = (
      length(kubernetes_service_v1.kafka.metadata[0].name) <= 63 &&
      length(kubernetes_deployment_v1.kafka.metadata[0].name) <= 63 &&
      length(kubernetes_persistent_volume_claim_v1.data.metadata[0].name) <= 63 &&
      can(regex("^kafka-[a-f0-9]{32}$", local.resource_name)) &&
      kubernetes_service_v1.kafka.spec[0].selector["radapp.io/kafka-id"] == local.resource_name &&
      kubernetes_deployment_v1.kafka.spec[0].selector[0].match_labels["radapp.io/kafka-id"] == local.resource_name &&
      kubernetes_deployment_v1.kafka.spec[0].template[0].metadata[0].labels["radapp.io/kafka-id"] == local.resource_name
    )
    error_message = "Long developer names must not exceed Kubernetes name or selector limits."
  }
}

run "case_insensitive_identity" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "kafka-test" } }
      resource = {
        id         = "/PLANES/RADIUS/LOCAL/RESOURCEGROUPS/TEST/PROVIDERS/RADIUS.MESSAGING/KAFKA/BROKER"
        name       = "BROKER"
        type       = "Radius.Messaging/kafka"
        properties = {}
      }
    }
  }
  assert {
    condition     = output.result.values.host == run.defaults.result.values.host && local.cluster_id == "b1jb01V7VzmS2ECEHYCREw"
    error_message = "Changing Radius ID casing must not replace Kafka objects."
  }
}
run "null_topic" {
  command = plan
  variables {
    context = {
      runtime = { kubernetes = { namespace = "other" } }
      resource = {
        id         = "/planes/radius/local/resourceGroups/test/providers/Radius.Messaging/kafka/broker"
        name       = "broker"
        type       = "Radius.Messaging/kafka"
        properties = { topic = null }
      }

    }
  }
  assert {
    condition     = local.broker_environment.RADIUS_KAFKA_TOPIC == "events"
    error_message = "A null optional topic must use the same default as the Bicep recipe."
  }
}

run "valid_underscore_prefix" {
  command = plan
  variables {
    context = merge(var.context, {
      resource = merge(var.context.resource, { properties = { topic = "__orders" } })
    })
  }
  assert {
    condition     = local.broker_environment.RADIUS_KAFKA_TOPIC == "__orders"
    error_message = "Allow valid user topics with a double underscore prefix."
  }
}

run "reject_kubelet_expansion" {
  command = plan
  variables {
    context = merge(var.context, {
      resource = merge(var.context.resource, { properties = { topic = "$(KAFKA_NODE_ID)" } })
    })
  }
  expect_failures = [var.context]
}

run "reject_reserved_internal" {
  command = plan
  variables {
    context = merge(var.context, {
      resource = merge(var.context.resource, { properties = { topic = "__consumer_offsets" } })
    })
  }
  expect_failures = [var.context]
}

run "reject_invalid_syntax" {
  command = plan
  variables {
    context = merge(var.context, {
      resource = merge(var.context.resource, { properties = { topic = "bad topic" } })
    })
  }
  expect_failures = [var.context]
}

run "reject_too_long" {
  command = plan
  variables {
    context = merge(var.context, {
      resource = merge(var.context.resource, { properties = { topic = join("", [for i in range(250) : "a"]) } })
    })
  }
  expect_failures = [var.context]
}
