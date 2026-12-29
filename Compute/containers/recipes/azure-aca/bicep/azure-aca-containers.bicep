// Azure Container Apps Recipe for Radius.Compute/containers.
// One Radius containers resource becomes one Container App. Its containers run
// together in every replica, and at most one HTTP port gets internal ingress.
// Exposure to clients outside the environment goes through Radius.Compute/routes.

@description('Radius containers context and resolved connections.')
@secure()
param context object

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment. Leave empty to use the region of the Azure provider resource group.')
param acaLocation string = ''

var props = context.resource.properties
var appName = 'ca-${context.azure.resourceNameHash}'

// items() sorts by key, so container order doesn't depend on JSON property order.
var declared = items(props.containers)
var containerNames = map(declared, item => toLower(item.key))

func containerUnsupported(name string, spec object) array => map(filter([
  { field: 'initContainer', set: spec.?initContainer == true }
  { field: 'workingDir', set: spec.?workingDir != null }
  { field: 'resources.limits', set: spec.?resources.?limits != null }
  { field: 'volumeMounts', set: !empty(spec.?volumeMounts ?? []) }
], f => f.set), f => 'containers.${name}.${f.field}')

var unsupported = concat(map(filter([
  { field: 'restartPolicy other than Always', set: (props.?restartPolicy ?? 'Always') != 'Always' }
  { field: 'autoScaling', set: props.?autoScaling != null }
  { field: 'extensions', set: !empty(props.?extensions ?? {}) }
  { field: 'volumes', set: !empty(props.?volumes ?? {}) }
  { field: 'platformOptions', set: !empty(props.?platformOptions ?? {}) }
], f => f.set), f => f.field), flatten(map(declared, item => containerUnsupported(item.key, item.value))))

// Radius applies a resource's recipe.parameters on top of the Recipe Pack's
// parameters, so an app could otherwise replace the platform's settings.
// Every parameter this Recipe takes from the pack belongs in this list.
var packParameters = ['acaenvironmentid', 'acalocation']
var overrides = filter(map(items(props.?recipe.?parameters ?? {}), p => p.key), key => contains(packParameters, toLower(key)))

var checkedName = !empty(overrides)
  ? fail('The resource cannot override Recipe Pack parameters: ${join(overrides, ', ')}. A platform engineer sets them in the Recipe Pack.')
  : !empty(unsupported)
  ? fail('The Azure Container Apps Recipe does not support: ${join(unsupported, ', ')}.')
  : empty(declared) || length(union(containerNames, [])) != length(declared)
    ? fail('Declare at least one container. Container names must be unique without regard to case.')
    : appName

// ACA ingress has one target port, so the single declared port is the HTTP listener.
var ports = flatten(map(declared, item => map(items(item.value.?ports ?? {}), port => {
  containerName: item.key
  targetPort: port.value.containerPort
  protocol: port.value.?protocol ?? 'TCP'
})))
var listener = length(ports) > 1
  ? fail('Azure Container Apps supports one HTTP port per containers resource. Declare at most one port, or no ports for a headless app.')
  : !empty(ports) && (ports[0].protocol != 'TCP' || ports[0].targetPort < 1 || ports[0].targetPort > 65535)
    ? fail('The port must use TCP and be between 1 and 65535.')
    : ports[?0]

var replicas = props.?replicas ?? 1
var scale = replicas >= 1 && replicas <= 1000
  ? { minReplicas: replicas, maxReplicas: replicas }
  : fail('replicas must be between 1 and 1000. Scale to zero needs autoscaling, which this Recipe does not support.')

func bounded(field string, value int, low int, high int) int =>
  value >= low && value <= high ? value : fail('Probe ${field} must be between ${low} and ${high}.')

func probeHandler(check object) object =>
  check.?exec != null || (check.?httpGet == null) == (check.?tcpSocket == null)
    ? fail('Specify exactly one httpGet or tcpSocket probe. Azure Container Apps does not support exec probes.')
    : check.?httpGet != null ? {
        httpGet: {
          port: bounded('port', check.httpGet.port, 1, 65535)
          path: startsWith(check.httpGet.?path ?? '', '/') ? check.httpGet.path : fail('HTTP probes require an absolute path.')
          scheme: toUpper(check.httpGet.?scheme ?? 'http')
          ...(!empty(check.httpGet.?httpHeaders ?? []) ? {
            httpHeaders: map(check.httpGet.httpHeaders, header => !empty(trim(header.?name ?? '')) && header.?value != null
              ? { name: header.name, value: header.value }
              : fail('Azure Container Apps HTTP probe headers require both name and value.'))
          } : {})
        }
      } : {
        tcpSocket: { port: bounded('port', check.tcpSocket.port, 1, 65535) }
      }

func probe(kind string, check object) object => {
  type: kind
  ...probeHandler(check)
  periodSeconds: bounded('periodSeconds', check.?periodSeconds ?? 10, 1, 240)
  timeoutSeconds: bounded('timeoutSeconds', check.?timeoutSeconds ?? 1, 1, 240)
  failureThreshold: bounded('failureThreshold', check.?failureThreshold ?? 3, 1, 10)
  successThreshold: bounded('successThreshold', check.?successThreshold ?? 1, 1, kind == 'Liveness' ? 1 : 10)
  ...(check.?initialDelaySeconds != null ? {
    initialDelaySeconds: bounded('initialDelaySeconds', check.initialDelaySeconds, 0, 60)
  } : {})
  ...(check.?terminationGracePeriodSeconds != null ? {
    terminationGracePeriodSeconds: kind == 'Liveness'
      ? bounded('terminationGracePeriodSeconds', check.terminationGracePeriodSeconds, 0, 3600)
      : fail('Readiness probes cannot set terminationGracePeriodSeconds.')
  } : {})
}

func probes(spec object) array => concat(
  spec.?readinessProbe != null ? [probe('Readiness', spec.readinessProbe)] : [],
  spec.?livenessProbe != null ? [probe('Liveness', spec.livenessProbe)] : []
)

// Check the decimal text first. Otherwise json() could round an invalid CPU request to a multiple of 0.25.
func decimalCpu(parts array) string =>
  length(parts) == 1 ? '${parts[0]}.00'
  : length(parts) == 2 && !empty(parts[1]) && empty(replace(skip(parts[1], 2), '0', ''))
    ? '${parts[0]}.${take('${parts[1]}0', 2)}'
    : fail('Specify CPU as a decimal in 0.25 CPU increments.')

// Consumption pairs CPU and memory: 0.25 CPU with 512 MiB, up to 2 CPU with 4096 MiB.
func allocation(cpu string, mib int) object =>
  mib > 0 && mib == (indexOf(['0.25', '0.50', '0.75', '1.00', '1.25', '1.50', '1.75', '2.00'], cpu) + 1) * 512
    ? { cpu: json(cpu), memory: '${mib / 1024}${mib % 1024 == 0 ? '' : '.5'}Gi' }
    : fail('Specify matching CPU and memory requests in 0.25 CPU / 512 MiB increments up to 2 CPU, for example cpu 0.5 with memoryInMib 1024.')

func requests(spec object) object => spec.?resources.?requests ?? { cpu: '0.25', memoryInMib: 512 }

var totalMiB = reduce(declared, 0, (total, item) => total + (requests(item.value).?memoryInMib ?? 0))

// Each connection must resolve to the resource it declares, regardless of its alias.
var resolved = context.resource.?connections ?? {}
var links = map(items(props.?connections ?? {}), link => {
  alias: link.key
  source: link.value.source
  enabled: link.value.?disableDefaultEnvVars != true
  resource: (resolved[?link.key].?id ?? '') =~ link.value.source
    ? resolved[link.key]
    : fail('Connection ${link.key} did not resolve to its declared source.')
})

// A peer that no longer declares a port can still report hosts from its previous revision.
func peerHosts(properties object) object =>
  properties.?containers != null && empty(flatten(map(items(properties.?containers ?? {}), c => items(c.value.?ports ?? {}))))
    ? {}
    : properties.?hosts ?? properties.?status.?computedValues.?hosts ?? {}

func plainEnv(alias string, values array) array =>
  map(values, p => { name: toUpper('CONNECTION_${alias}_${p.key}'), value: string(p.value) })

// Other resources follow the Kubernetes Recipe: top-level scalars and nested
// properties become CONNECTION_<ALIAS>_<PROPERTY>, and a nested property wins
// over a top-level one with the same name. Values Radius marks sensitive are
// redacted to null and skipped. Secret material (Radius.Security/secrets,
// producer secret references and secretName) needs Key Vault-backed ACA
// secrets, which this Recipe doesn't create, so it is left out. A property
// that shares its name with a producer secret reference is left out too,
// because the Kubernetes Recipe replaces it with the secret.
func keepTopLevel(p object, hidden array) bool => p.value != null && !contains(hidden, toUpper(p.key)) && !contains(['recipe', 'secrets', 'status', 'provisioningState', 'awsIamPolicy', 'properties', 'secretName'], p.key)

func keepNested(p object, hidden array) bool => p.value != null && !contains(hidden, toUpper(p.key)) && !contains(['recipe', 'secrets', 'status', 'provisioningState', 'awsIamPolicy', 'secretName'], p.key)

func upperKeys(values object) array => map(items(values), n => toUpper(n.key))

func resourceEnv(alias string, resource object) array => concat(
  plainEnv(alias, filter(items(resource), p => keepTopLevel(p, concat(upperKeys(resource.?properties ?? {}), upperKeys(resource.?secrets ?? {}))))),
  plainEnv(alias, filter(items(resource.?properties ?? {}), p => keepNested(p, upperKeys(resource.?secrets ?? {}))))
)

func connectionEnv(alias string, source string, resource object) array =>
  (resource.?type ?? '') =~ 'Radius.Compute/containers'
    ? [{ name: toUpper('CONNECTION_${alias}_HOSTS'), value: string(peerHosts(resource.properties)) }]
    : (resource.?type ?? '') =~ 'Radius.Security/secrets' || contains(toLower(source), '/radius.security/secrets/')
      ? []
      : resourceEnv(alias, resource)

var generatedEnv = flatten(map(filter(links, link => link.enabled), link => connectionEnv(link.alias, link.source, link.resource)))
var checkedGeneratedEnv = length(union(map(generatedEnv, e => e.name), [])) == length(generatedEnv)
  ? generatedEnv
  : fail('Connection environment variable names collide after uppercasing. Rename a connection or set disableDefaultEnvVars on one of them.')

// Explicit environment variables take precedence over generated connection variables.
func environment(env array, generated array) array => concat(
  map(env, e => e.value.?valueFrom == null && e.value.?value != null
    ? { name: e.key, value: e.value.value }
    : fail('Environment variable ${e.key}: the Azure Container Apps Recipe supports only literal values.')),
  filter(generated, g => !contains(map(env, e => e.key), g.name))
)

var containers = map(declared, item => {
  name: toLower(item.key)
  image: item.value.image
  command: item.value.?command
  args: item.value.?args
  resources: allocation(decimalCpu(split(requests(item.value).?cpu ?? '', '.')), requests(item.value).?memoryInMib ?? 0)
  env: environment(items(item.value.?env ?? {}), checkedGeneratedEnv)
  probes: probes(item.value)
})

resource app 'Microsoft.App/containerApps@2025-01-01' = {
  name: checkedName
  location: empty(acaLocation) ? resourceGroup().location : acaLocation
  tags: {
    'radapp.io-resource': context.resource.name
    'radapp.io-application': context.application.?name ?? ''
    'radapp.io-environment': context.environment.?name ?? ''
  }
  properties: {
    environmentId: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
      ? acaEnvironmentId
      : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: listener == null ? null : {
        external: false
        allowInsecure: false
        transport: 'auto'
        targetPort: listener!.targetPort
      }
    }
    template: {
      scale: scale
      containers: totalMiB <= 4096
        ? containers
        : fail('The containers together must not request more than 2 CPU and 4096 MiB per replica.')
    }
  }
}

output result object = {
  resources: [app.id]
  values: {
    hosts: listener == null ? {} : { '${listener!.containerName}': app.properties.configuration.ingress.fqdn }
  }
}
