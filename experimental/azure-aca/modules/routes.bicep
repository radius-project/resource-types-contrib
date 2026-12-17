import { TcpBinding, tcpBindingFor } from './ingress.bicep'
extension radius

@description('Radius HTTP route context.')
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Allow environment-level HTTP routes, which can expose internal apps.')
param allowHttpRoutes bool = false

@description('Platform-approved TCP targets that must not be exposed as HTTP backends.')
param tcpIngress TcpBinding[] = []

var props = context.resource.properties
var rules = allowHttpRoutes && (props.?kind ?? 'HTTP') == 'HTTP' && empty(props.?hostnames ?? []) && !empty(props.?rules ?? [])
  ? props.rules
  : fail('ACA requires allowHttpRoutes, HTTP rules and no custom hostnames.')

func pathPrefix(match object, origin string) string =>
  empty(match.?httpHeaders ?? []) && match.?httpMethod == null && empty(match.?httpQueryParams ?? [])
    ? trim(match.?httpPath ?? '/')
    : fail('${origin} does not support header, method or query matches.')

func normalize(path string, origin string) string =>
  startsWith(path, '/') && !contains(path, '//') && !contains(path, '?') && !contains(path, '#') && !contains(path, '*') && !contains(path, ' ')
    ? (path != '/' && endsWith(path, '/') ? take(path, length(path) - 1) : path)
    : fail('${origin} requires an absolute, literal HTTP path.')

// ACA stops at the first match, so sort each path separately even when a rule has several paths.
var origins = map(rules, (rule, index) => 'Route ${context.resource.id} rules[${index}]')
var bindings = map(rules, rule => tcpBindingFor(tcpIngress, rule.destinationContainer.resourceId, context.application.id, context.environment.id))
var entries = flatten(map(rules, (rule, index) => map(!empty(rule.?matches ?? []) ? rule.matches : fail('${origins[index]} requires matches.'), match => {
  order: index
  path: normalize(pathPrefix(match, origins[index]), origins[index])
  destination: !empty(bindings[index]) && bindings[index].?httpPrimary == null
    ? fail('${origins[index]} cannot expose a TCP-only app through an HTTP route.')
    : rule.destinationContainer
})))
var ordered = sort(entries, (a, b) => length(a.path) == length(b.path) ? a.order < b.order : length(a.path) > length(b.path))
var targetIds = map(ordered, entry => entry.destination.resourceId)
var ids = union(targetIds, [])

resource environment 'Microsoft.App/managedEnvironments@2025-07-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
    ? last(split(acaEnvironmentId, '/'))
    : fail('The ACA environment must be in the Azure provider resource group.')
}

// Route destinations are not connections. Look up each container in this Radius group and verify its full ID.
resource apps 'Radius.Compute/containers@2025-08-01-preview' existing = [for id in ids: {
  name: last(split(id, '/'))
}]

func appName(host string, domain string, origin string) string =>
  startsWith(host, 'ca-') && host =~ '${first(split(host, '.'))}.internal.${domain}'
    ? first(split(host, '.'))
    : fail('${origin} requires an internal ACA host in the configured managed environment.')

func validatePort(ports array, port int) bool =>
  length(ports) == 1 && ports[?0].?value.?containerPort == port && (ports[?0].?value.?protocol ?? 'TCP') == 'TCP'

func matchesContainer(listeners array, dest object, binding object) bool =>
  !empty(binding)
    ? binding.httpPrimary.containerName == dest.containerName && binding.httpPrimary.targetPort == dest.containerPort && !empty(filter(listeners, item =>
        item.key == dest.containerName && item.value.?initContainer != true && validatePort(filter(items(item.value.ports), p => p.value.containerPort == dest.containerPort), dest.containerPort)))
  : length(listeners) == 1 && listeners[?0].?value.?initContainer != true && listeners[?0].?key == dest.containerName
    ? validatePort(items(listeners[0].value.ports), dest.containerPort)
    : false

func resolveApp(dest object, id string, target object, application string, environmentId string, domain string, origin string, binding object) string =>
  id =~ dest.resourceId && target.application =~ application && target.environment =~ environmentId
    ? matchesContainer(filter(items(target.containers), item => !empty(item.value.?ports ?? {})), dest, binding)
      ? appName(target.?hosts[?dest.containerName] ?? '', domain, origin)
      : fail('${origin} must match the container name and HTTP port.')
    : fail('${origin} must be in this Radius group, application and environment.')

resource route 'Microsoft.App/managedEnvironments/httpRouteConfigs@2025-07-01' = {
  parent: environment
  name: 'route${context.azure.resourceNameHash}'
  properties: {
    rules: [for (entry, i) in ordered: {
      routes: [
        {
          match: entry.path == '/' ? { prefix: '/' } : { pathSeparatedPrefix: entry.path, caseSensitive: true }
        }
      ]
      targets: [
        {
          containerApp: resolveApp(
            entry.destination,
            apps[indexOf(ids, targetIds[i])].id,
            apps[indexOf(ids, targetIds[i])].properties,
            context.application.id,
            context.environment.id,
            environment.properties.defaultDomain,
            origins[entry.order],
            bindings[entry.order]
          )
        }
      ]
    }]
  }
}

output result object = {
  resources: [route.id]
  values: {
    listener: { hostname: route.properties.fqdn, port: 443, protocol: 'HTTPS' }
  }
}
