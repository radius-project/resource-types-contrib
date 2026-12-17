@sealed()
type HttpPrimary = {
  containerName: string
  targetPort: int
}

@sealed()
type TcpPort = {
  containerName: string
  targetPort: int
  exposedPort: int?
}

@export()
@sealed()
type TcpBinding = {
  environmentId: string
  applicationId: string
  containerId: string
  ports: TcpPort[]
  httpPrimary: HttpPrimary?
}

func scopedId(id string, resourceType string) bool =>
  length(split(id, '/')) == 10 && startsWith(toLower(id), '/planes/radius/') && split(id, '/')[4] =~ 'resourceGroups' && !contains(id, '//') && !endsWith(id, '/') && endsWith(toLower(id), '/providers/${resourceType}/${last(split(toLower(id), '/'))}')

func validPort(port int) bool => port >= 1 && port <= 65535 && port != 36985

@export()
func validTcpBinding(b object) bool => !contains([
  scopedId(b.containerId, 'radius.compute/containers')
  scopedId(b.applicationId, 'radius.core/applications')
  scopedId(b.environmentId, 'radius.core/environments')
  first(split(toLower(b.containerId), '/providers/')) == first(split(toLower(b.applicationId), '/providers/'))
  split(b.environmentId, '/')[?3] =~ split(b.containerId, '/')[?3]
  !empty(b.ports)
  b.?httpPrimary == null || (!empty(b.httpPrimary.containerName) && validPort(b.httpPrimary.targetPort))
  empty(filter(b.ports, p => empty(p.containerName) || p.targetPort == b.?httpPrimary.?targetPort || !validPort(p.targetPort) || !validPort(p.?exposedPort ?? p.targetPort) || contains([80, 443], p.?exposedPort ?? p.targetPort)))
  length(union(map(b.ports, p => p.targetPort), [])) == length(b.ports)
  length(union(map(b.ports, p => p.?exposedPort ?? p.targetPort), [])) == length(b.ports)
], false)

// The port protocol alone cannot distinguish a private HTTP app from a TCP app with no routes.
@export()
func tcpBindingFor(bindings array, id string, applicationId string, environmentId string) object =>
  reduce(filter(bindings, b => b.containerId =~ id), {}, (previous, b) =>
    !empty(previous) || !validTcpBinding(b) || b.applicationId !~ applicationId || b.environmentId !~ environmentId
      ? fail('Expected one TCP binding with unique, non-reserved ports for this Radius container, application and environment.')
      : b)

func checkedRule(rule object, firstDestination object, origin string, binding object, declared array) int =>
  rule.?matches == null || !empty(rule.matches) ? fail('${origin} requires matches: [] for TCP.')
  : rule.destinationContainer.resourceId !~ binding.containerId ? fail('${origin} targets another Radius container.')
  : rule.destinationContainer.containerName != firstDestination.containerName || rule.destinationContainer.containerPort != firstDestination.containerPort
    ? fail('${origin} selects a different TCP endpoint. Use one route per endpoint.')
  : !contains(declared, { containerName: rule.destinationContainer.containerName, targetPort: rule.destinationContainer.containerPort })
    ? fail('${origin} must select a declared TCP port on a regular workload.')
  : rule.destinationContainer.containerPort

func mappedPort(ports array, name string, port int, origin string) object =>
  length(ports) != 1 ? fail('${origin} requires exactly one approved TCP mapping.')
    : { containerName: name, targetPort: port, exposedPort: ports[0].?exposedPort ?? port }

func selectPort(binding object, name string, port int, origin string) object =>
  mappedPort(filter(binding.ports, p => p.containerName == name && p.targetPort == port), name, port, origin)

@export()
func tcpEndpoint(route object, binding object, declared array) object =>
  empty(binding) ? fail('TCP route ${route.id} has no approved target binding.')
  : empty(route.?revision ?? '') || empty(route.?apiVersion ?? '') || !scopedId(route.id, 'radius.compute/routes') || first(split(toLower(route.id), '/providers/')) != first(split(toLower(binding.containerId), '/providers/'))
    ? fail('Route ${route.id} requires a revision, API version and an ID in the target Radius group.')
  : route.type !~ 'Radius.Compute/routes' || route.properties.?kind != 'TCP' || !empty(route.properties.?hostnames ?? []) || empty(route.properties.?rules ?? [])
    ? fail('Route ${route.id} requires nonempty TCP rules without hostnames.')
  : route.properties.application !~ binding.applicationId || route.properties.environment !~ binding.environmentId
    ? fail('Route ${route.id} must belong to the target application and environment.')
  : selectPort(binding, route.properties.rules[0].destinationContainer.containerName, first(map(route.properties.rules, (rule, i) =>
      checkedRule(rule, route.properties.rules[0].destinationContainer, 'Route ${route.id} rules[${i}]', binding, declared)
    ))!, 'Route ${route.id} rules[0]')

@export()
func tcpMappings(endpoints array, reserved array, mixed bool) array =>
  mixed && length(endpoints) > 5 ? fail('ACA supports at most five extra TCP ports alongside HTTP.')
  : length(endpoints) > 6 ? fail('ACA supports at most six distinct TCP ports per app.')
  : !empty(filter(endpoints, p => contains(reserved, p.targetPort) || contains(reserved, p.exposedPort)))
    ? fail('TCP endpoints cannot use reserved Dapr ports.')
  : map(sort(endpoints, (a, b) => a.targetPort < b.targetPort), p => {
      targetPort: p.targetPort
      exposedPort: p.exposedPort
      external: false
    })
