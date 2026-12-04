terraform {
  required_version = ">= 1.7"
  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.37"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}

locals {
  namespace     = var.context.runtime.kubernetes.namespace
  resource_name = "s3-${substr(sha256(lower(var.context.resource.id)), 0, 32)}"
  labels        = { "radapp.io/objectstorage-id" = local.resource_name }
  access_key_id = "radius${substr(sha256(lower(var.context.resource.id)), 0, 24)}"
  image         = "rustfs/rustfs:1.0.0@sha256:8cc9801755448b71a786705ce76692c77e14936cccd87cf2fc31842e58f4d1ff"
}

# No keepers: an unchanged resource retains its credentials across redeployments.
resource "random_password" "secret" {
  length  = 48
  special = false
}

resource "kubernetes_secret_v1" "credentials" {
  metadata {
    name      = local.resource_name
    namespace = local.namespace
    labels    = local.labels
  }
  data = {
    accessKeyId     = local.access_key_id
    secretAccessKey = random_password.secret.result
  }
}

resource "kubernetes_persistent_volume_claim_v1" "data" {
  metadata {
    name      = local.resource_name
    namespace = local.namespace
    labels    = local.labels
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = var.objectStorageS3StorageClassName
    resources {
      requests = { storage = var.objectStorageS3StorageSize }
    }
  }
}

resource "kubernetes_deployment_v1" "store" {
  metadata {
    name      = local.resource_name
    namespace = local.namespace
    labels    = local.labels
  }
  spec {
    replicas = 1
    strategy { type = "Recreate" }
    selector { match_labels = local.labels }
    template {
      metadata {
        labels = local.labels
        annotations = {
          "radapp.io/credential-hash" = sha256("${local.access_key_id}:${random_password.secret.result}")
        }
      }
      spec {
        automount_service_account_token = false
        enable_service_links            = false
        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
        }
        container {
          name    = "rustfs"
          image   = local.image
          command = ["sh", "-c", replace(file("${path.module}/start-rustfs.sh"), "$", "$$")]
          env {
            name = "RUSTFS_ACCESS_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.credentials.metadata[0].name
                key  = "accessKeyId"
              }
            }
          }
          env {
            name = "RUSTFS_SECRET_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.credentials.metadata[0].name
                key  = "secretAccessKey"
              }
            }
          }
          dynamic "env" {
            for_each = {
              BUCKET_NAME              = var.context.resource.properties.containerName
              RUSTFS_VOLUMES           = "/data"
              RUSTFS_ADDRESS           = ":9000"
              RUSTFS_CONSOLE_ENABLE    = "false"
              RUSTFS_CHECK_UPDATE      = "false"
              RUSTFS_OBS_LOG_DIRECTORY = ""
            }
            content {
              name  = env.key
              value = env.value
            }
          }
          port {
            name           = "s3"
            container_port = 9000
          }
          startup_probe {
            exec { command = ["sh", "-c", "test -f /tmp/radius-bucket-ready"] }
            period_seconds    = 5
            failure_threshold = 60
          }
          readiness_probe {
            exec { command = ["sh", "-c", replace(file("${path.module}/probe-rustfs.sh"), "$", "$$")] }
            period_seconds  = 5
            timeout_seconds = 4
          }
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "1Gi" }
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim_v1.data.metadata[0].name
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "store" {
  metadata {
    name      = local.resource_name
    namespace = local.namespace
    labels    = local.labels
  }
  spec {
    type     = "ClusterIP"
    selector = local.labels
    port {
      port        = 9000
      target_port = "s3"
    }
  }
}

output "result" {
  sensitive = true
  value = {
    resources = [
      "/planes/kubernetes/local/namespaces/${local.namespace}/providers/core/Secret/${kubernetes_secret_v1.credentials.metadata[0].name}",
      "/planes/kubernetes/local/namespaces/${local.namespace}/providers/core/PersistentVolumeClaim/${kubernetes_persistent_volume_claim_v1.data.metadata[0].name}",
      "/planes/kubernetes/local/namespaces/${local.namespace}/providers/apps/Deployment/${kubernetes_deployment_v1.store.metadata[0].name}",
      "/planes/kubernetes/local/namespaces/${local.namespace}/providers/core/Service/${kubernetes_service_v1.store.metadata[0].name}"
    ]
    values = {
      protocol       = "s3"
      endpoint       = "http://${local.resource_name}.${local.namespace}.svc.cluster.local:9000"
      accessKeyId    = local.access_key_id
      region         = "us-east-1"
      forcePathStyle = true
    }
    secrets = { secretAccessKey = random_password.secret.result }
  }
}
