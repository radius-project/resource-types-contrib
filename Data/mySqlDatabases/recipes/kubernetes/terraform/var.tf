variable "context" {
  description = "Information about the Radius resource that calls this Recipe."
  type        = any

  validation {
    condition     = try(length(var.context.resource.properties.username) > 0 && lower(var.context.resource.properties.username) != "root", false)
    error_message = "MySQL username must be nonempty and must not be root."
  }

  validation {
    condition     = try(length(sensitive(var.context.resource.properties.password)) > 0, false)
    error_message = "MySQL password must be nonempty."
  }

  validation {
    condition     = contains(["5.7", "8.0", "8.4"], coalesce(try(var.context.resource.properties.version, null), "8.4"))
    error_message = "MySQL version must be 5.7, 8.0, or 8.4."
  }

  validation {
    condition     = contains(["required", "optional"], coalesce(try(var.context.resource.properties.tls, null), "required"))
    error_message = "MySQL tls must be required or optional."
  }
}
