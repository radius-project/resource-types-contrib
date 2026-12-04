variable "context" {
  description = "Radius recipe context."
  type = object({
    resource = object({
      id   = string
      name = string
      properties = object({
        containerName = optional(string, "data")
      })
    })
    runtime = object({
      kubernetes = object({ namespace = string })
    })
  })
  validation {
    condition = (
      can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.context.resource.properties.containerName)) &&
      !can(regex("\\.\\.|\\.-|-\\.|^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$|^xn--|^sthree-|^amzn-s3-demo-|-(s3alias|ext-s3|table-s3)$|--(ol-s3|x-s3)$|^rustfs$", var.context.resource.properties.containerName))
    )
    error_message = "containerName must be a valid, non-reserved S3 bucket name."
  }
}

variable "objectStorageS3StorageSize" {
  description = "Persistent volume size. Requires a matching volume provisioner."
  type        = string
  default     = "1Gi"
}

variable "objectStorageS3StorageClassName" {
  description = "Persistent volume storage class. Null uses the cluster default."
  type        = string
  default     = null
}
