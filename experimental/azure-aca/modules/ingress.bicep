@export()
@sealed()
type TcpPort = {
  targetPort: int
  exposedPort: int?
}

func scopedId(id string, resourceType string) bool =>
  length(split(id, '/')) == 10 && startsWith(toLower(id), '/planes/radius/') && split(id, '/')[4] =~ 'resourceGroups' && !contains(id, '//') && !endsWith(id, '/') && endsWith(toLower(id), '/providers/${resourceType}/${last(split(toLower(id), '/'))}')

func validPort(port int) bool => port >= 1 && port <= 65535 && port != 36985

@export()
func validTcpPolicy(ports array) bool => !contains([
  empty(filter(ports, p => !validPort(p.targetPort) || !validPort(p.?exposedPort ?? p.targetPort) || contains([80, 443], p.?exposedPort ?? p.targetPort)))
  length(union(map(ports, p => p.targetPort), [])) == length(ports)
], false)

// Both HTTP and raw TCP use TCP transport. Route removal must never change a port's application protocol.
@export()
func workloadPorts(workloads array, explicitHttp bool) array =>
  flatten(map(filter(workloads, w => w.value.?initContainer != true), w => map(items(w.value.?ports ?? {}), p => {
    containerName: w.key
    targetPort: p.value.?containerPort ?? fail('A declared port requires containerPort.')
    transport: p.value.?protocol ?? 'TCP'
    http: (p.value.?appProtocol ?? (explicitHttp ? '' : 'http')) == 'http'
  })))

func checkedRule(rule object, firstDestination object, origin string, ownerId string, declared array) int =>
  rule.?matches == null || !empty(rule.matches) ? fail('${origin} requires matches: [] for TCP.')
  : rule.destinationContainer.resourceId !~ ownerId ? fail('${origin} targets another Radius container.')
  : rule.destinationContainer.containerName != firstDestination.containerName || rule.destinationContainer.containerPort != firstDestination.containerPort
    ? fail('${origin} selects a different TCP endpoint. Use one route per endpoint.')
  : !contains(declared, { containerName: rule.destinationContainer.containerName, targetPort: rule.destinationContainer.containerPort, transport: 'TCP', http: false })
    ? fail('${origin} must select a declared TCP port on a regular workload, not its HTTP port.')
  : rule.destinationContainer.containerPort

func mappedPort(ports array, name string, port int, origin string) object =>
  length(ports) != 1 ? fail('${origin} target port ${port} is not allowed by the environment TCP policy.')
    : { containerName: name, targetPort: port, exposedPort: ports[0].?exposedPort ?? port }

func selectPort(policy array, name string, port int, origin string) object =>
  mappedPort(filter(policy, p => p.targetPort == port), name, port, origin)

@export()
func tcpEndpoint(route object, owner object, policy array, declared array) object =>
  empty(route.?revision ?? '') || empty(route.?apiVersion ?? '') || !scopedId(route.id, 'radius.compute/routes') || !scopedId(owner.id, 'radius.compute/containers') || first(split(toLower(route.id), '/providers/')) != first(split(toLower(owner.id), '/providers/'))
    ? fail('Route ${route.id} requires a revision, API version and an ID in the target Radius group.')
  : route.type !~ 'Radius.Compute/routes' || route.properties.?kind != 'TCP' || !empty(route.properties.?hostnames ?? []) || empty(route.properties.?rules ?? [])
    ? fail('Route ${route.id} requires nonempty TCP rules without hostnames.')
  : !scopedId(owner.application, 'radius.core/applications') || !scopedId(owner.environment, 'radius.core/environments') || route.properties.application !~ owner.application || route.properties.environment !~ owner.environment
    ? fail('Route ${route.id} must belong to the target application and environment.')
  : selectPort(policy, route.properties.rules[0].destinationContainer.containerName, first(map(route.properties.rules, (rule, i) =>
      checkedRule(rule, route.properties.rules[0].destinationContainer, 'Route ${route.id} rules[${i}]', owner.id, declared)
    ))!, 'Route ${route.id} rules[0]')

@export()
func tcpMappings(endpoints array, reserved array, mixed bool) array =>
  mixed && length(endpoints) > 5 ? fail('ACA supports at most five extra TCP ports alongside HTTP.')
  : length(endpoints) > 6 ? fail('ACA supports at most six distinct TCP ports per app.')
  : length(union(map(endpoints, p => p.exposedPort), [])) != length(endpoints)
    ? fail('Active TCP endpoints on one Container App must have unique exposed ports.')
  : !empty(filter(endpoints, p => contains(reserved, p.targetPort) || contains(reserved, p.exposedPort)))
    ? fail('TCP endpoints cannot use reserved Dapr ports.')
  : map(sort(endpoints, (a, b) => a.targetPort < b.targetPort), p => {
      targetPort: p.targetPort
      exposedPort: p.exposedPort
      external: false
    })
