// Azure Container Apps Recipe for Radius.Compute/routes.
// Each route owns one environment-level HTTP route configuration, which gives
// the environment a public hostname and forwards literal path prefixes to the
// internal ingress of the destination Container Apps.

extension radius

@description('Radius routes context.')
param context object

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Allow HTTP routes. Routes expose internal apps through the environment\'s public endpoint, so this is off by default.')
param allowHttpRoutes bool = false

var props = context.resource.properties

// Radius applies a resource's recipe.parameters on top of the Recipe Pack's
// parameters, so an app could otherwise enable routes or pick another environment.
// Every parameter this Recipe takes from the pack belongs in this list.
var packParameters = ['acaenvironmentid', 'allowhttproutes']
var overrides = filter(map(items(props.?recipe.?parameters ?? {}), p => p.key), key => contains(packParameters, toLower(key)))

var rules = !empty(overrides)
  ? fail('The resource cannot override Recipe Pack parameters: ${join(overrides, ', ')}. A platform engineer sets them in the Recipe Pack.')
  : !allowHttpRoutes
  ? fail('HTTP routes are disabled for this Azure Container Apps environment. A platform engineer can enable them with the Recipe Pack parameter allowHttpRoutes.')
  : (props.?kind ?? 'HTTP') != 'HTTP' || !empty(props.?hostnames ?? []) || empty(props.?rules ?? [])
    ? fail('The Azure Container Apps Recipe supports kind HTTP with at least one rule and no hostnames.')
    : props.rules

func pathPrefix(match object, origin string) string =>
  empty(match.?httpHeaders ?? []) && match.?httpMethod == null && empty(match.?httpQueryParams ?? [])
    ? trim(match.?httpPath ?? '/')
    : fail('${origin} does not support header, method or query parameter matches.')

func normalize(path string, origin string) string =>
  startsWith(path, '/') && !contains(path, '//') && !contains(path, '?') && !contains(path, '#') && !contains(path, '*') && !contains(path, ' ')
    ? (path != '/' && endsWith(path, '/') ? take(path, length(path) - 1) : path)
    : fail('${origin} requires an absolute, literal HTTP path.')

// ACA uses the first matching rule, so order longer paths first.
// Ties keep the order the route declares them in.
var origins = map(rules, (rule, index) => 'Route ${context.resource.name} rules[${index}]')
var entries = flatten(map(rules, (rule, index) => map(!empty(rule.?matches ?? []) ? rule.matches : fail('${origins[index]} requires matches.'), match => {
  order: index
  path: normalize(pathPrefix(match, origins[index]), origins[index])
  destination: rule.destinationContainer
})))
var paths = map(entries, entry => entry.path)
var ordered = length(union(paths, [])) != length(paths)
  ? fail('Route ${context.resource.name} declares the same path more than once.')
  : sort(entries, (a, b) => length(a.path) == length(b.path) ? a.order < b.order : length(a.path) > length(b.path))
var targetIds = map(ordered, entry => entry.destination.resourceId)
var ids = union(targetIds, [])

resource environment 'Microsoft.App/managedEnvironments@2025-07-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
    ? last(split(acaEnvironmentId, '/'))
    : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
}

// Route destinations aren't connections, so look up each destination container
// in this Radius resource group and validate it before routing to it.
resource destinations 'Radius.Compute/containers@2025-08-01-preview' existing = [for id in ids: {
  name: last(split(id, '/'))
}]

func appName(host string, domain string, origin string) string =>
  startsWith(host, 'ca-') && host =~ '${first(split(host, '.'))}.internal.${domain}'
    ? first(split(host, '.'))
    : fail('${origin} requires a destination with internal ingress in the configured Container Apps environment.')

func listeners(containers object) array =>
  flatten(map(items(containers), c => map(items(c.value.?ports ?? {}), p => {
    containerName: c.key
    containerPort: p.value.containerPort
  })))

// Exported so the offline tests can evaluate destination checks without Azure.
@export()
func resolveApp(dest object, id string, target object, application string, environmentId string, domain string, origin string) string =>
  id =~ dest.resourceId && target.application =~ application && target.environment =~ environmentId
    ? listeners(target.containers) == [{ containerName: dest.containerName, containerPort: dest.containerPort }]
      ? appName(target.?hosts[?dest.containerName] ?? '', domain, origin)
      : fail('${origin} must name the destination\'s container and its one port.')
    : fail('${origin} must target a container in the same Radius resource group, application and environment.')

resource route 'Microsoft.App/managedEnvironments/httpRouteConfigs@2025-07-01' = {
  parent: environment
  name: 'route-${context.azure.resourceNameHash}'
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
            destinations[indexOf(ids, targetIds[i])].id,
            destinations[indexOf(ids, targetIds[i])].properties,
            context.application.id,
            context.environment.id,
            environment.properties.defaultDomain,
            origins[entry.order]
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
