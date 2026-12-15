extension radius

@description('Radius HTTP route context.')
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Allow environment-level HTTP routes, which can expose internal apps.')
param allowHttpRoutes bool = false

var props = context.resource.properties
var rules = allowHttpRoutes && (props.?kind ?? 'HTTP') == 'HTTP' && empty(props.?hostnames ?? []) && !empty(props.?rules ?? [])
  ? props.rules
  : fail('ACA requires allowHttpRoutes, HTTP rules and no custom hostnames.')

func pathPrefix(match object) string =>
  empty(match.?httpHeaders ?? []) && match.?httpMethod == null && empty(match.?httpQueryParams ?? [])
    ? trim(match.?httpPath ?? '/')
    : fail('ACA routes do not support header, method or query matches.')

func normalize(path string) string =>
  startsWith(path, '/') && !contains(path, '//') && !contains(path, '?') && !contains(path, '#') && !contains(path, '*') && !contains(path, ' ')
    ? (path != '/' && endsWith(path, '/') ? take(path, length(path) - 1) : path)
    : fail('ACA routes require an absolute, literal HTTP path.')

// ACA stops at the first match, so sort each path separately even when a rule has several paths.
var entries = flatten(map(rules, (rule, index) => map(!empty(rule.?matches ?? []) ? rule.matches : fail('Each rule requires matches.'), match => {
  order: index
  path: normalize(pathPrefix(match))
  destination: rule.destinationContainer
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

func appName(host string, domain string) string =>
  startsWith(host, 'ca-') && host =~ '${first(split(host, '.'))}.internal.${domain}'
    ? first(split(host, '.'))
    : fail('Expected an internal ACA host in the configured managed environment.')

func validatePort(ports array, port int) bool =>
  length(ports) == 1 && ports[?0].?value.?containerPort == port && (ports[?0].?value.?protocol ?? 'TCP') == 'TCP'

func matchesContainer(listeners array, dest object) bool =>
  length(listeners) == 1 && listeners[?0].?value.?initContainer != true && listeners[?0].?key == dest.containerName
    ? validatePort(items(listeners[0].value.ports), dest.containerPort)
    : false

func resolveApp(dest object, id string, target object, application string, environmentId string, domain string) string =>
  id =~ dest.resourceId && target.application =~ application && target.environment =~ environmentId
    ? matchesContainer(filter(items(target.containers), item => !empty(item.value.?ports ?? {})), dest)
      ? appName(target.?hosts[?dest.containerName] ?? '', domain)
      : fail('Route destination must match the container name and HTTP port.')
    : fail('Route destination must be in this Radius group, application and environment.')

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
            environment.properties.defaultDomain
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
