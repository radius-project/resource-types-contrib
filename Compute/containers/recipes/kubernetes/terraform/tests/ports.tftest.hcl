mock_provider "kubernetes" {}

run "service_port_intent" {
  command = plan
  variables {
    context = {
      runtime     = { kubernetes = { namespace = "demo" } }
      application = { name = "first" }
      resource = {
        name = "first-server"
        properties = {
          environment = "/planes/radius/local/resourceGroups/test/providers/Radius.Core/environments/test"
          containers = {
            api = {
              image = "example.invalid/server:v1"
              ports = {
                web    = { containerPort = 8080, appProtocol = "http" }
                events = { containerPort = 9000, protocol = "TCP" }
              }
            }
          }
        }
      }
    }
  }
  assert {
    condition = alltrue([
      for p in kubernetes_service.services["api"].spec[0].port :
      p.protocol == "TCP" && (p.port == 8080 ? p.app_protocol == "http" : p.app_protocol == null)
    ]) && length(kubernetes_service.services["api"].spec[0].port) == 2
    error_message = "Only the HTTP Service port should have an application protocol hint. Both ports use TCP."
  }
}
