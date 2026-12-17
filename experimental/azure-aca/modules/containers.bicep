import { componentIdentities, redisBinding, validDaprAppId, validLabelCharacters } from './dapr.bicep'
import { TcpBinding, tcpBindingFor, tcpEndpoint, tcpMappings } from './ingress.bicep'

@description('Radius container context and resolved connections.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment.')
param acaLocation string

@description('Full Radius container ID to expose through direct external ingress. Leave it empty to keep all apps internal.')
param externalIngressContainerId string = ''

@description('Platform-approved internal TCP workloads and exposed ports.')
param tcpIngress TcpBinding[] = []

@description('Optional ACR login server for workload images, without a scheme or repository path.')
param acrLoginServer string = ''

@description('Full ARM ID of an existing user-assigned identity with pull access to the workload registry.')
param acrPullIdentityId string = ''

@description('Optional platform binding for an ACA Dapr secret store backed by Azure Key Vault.')
param daprStore object = {}

@description('Optional platform binding for an ACA Dapr state store backed by Azure Managed Redis.')
param daprStateStore object = {}

@description('Optional platform binding for an ACA Dapr configuration store backed by Azure Managed Redis.')
param daprConfigurationStore object = {}

@description('Optional platform binding for an ACA Dapr pub/sub broker that uses Service Bus topics.')
param daprPubSub object = {}

@description('Approved Dapr Blob output bindings and their scoped consumers.')
param daprBlobBindings array = []

var props = context.resource.properties
var appName = 'ca-${context.azure.resourceNameHash}'

// items() sorts the keys, so JSON property order does not affect the order of init containers.
var declared = items(props.containers)
var containerNames = map(declared, item => toLower(item.key))
var workloads = (props.?restartPolicy ?? 'Always') != 'Always' || !empty(props.?platformOptions ?? {})
  ? fail('ACA requires restartPolicy Always and no platform options.')
  : length(union(containerNames, [])) != length(declared) || contains(containerNames, '')
    ? fail('Container names must be nonempty and unique after lowercasing.')
    : declared
var regular = filter(workloads, item => item.value.?initContainer != true)
var init = filter(workloads, item => item.value.?initContainer == true)
var invalidInit = filter(init, item => !empty(item.value.?ports ?? {}) || item.value.?readinessProbe != null || item.value.?livenessProbe != null)

func httpListeners(containers array) array =>
  filter(containers, item => item.value.?initContainer != true && !empty(items(item.value.?ports ?? {})))

var binding = empty(tcpIngress) ? {} : tcpBindingFor(tcpIngress, context.resource.id, context.application.id, context.environment.id)
var httpPrimary = binding.?httpPrimary
var incoming = empty(tcpIngress)
  ? (empty(context.resource.?incomingReferences ?? []) ? [] : fail('TCP delegation is not enabled.'))
  : context.resource.?incomingReferences ?? fail('An accepting recipe requires incomingReferences, including [] when there are no routes.')
var listeners = empty(binding) ? httpListeners(workloads)
  : httpPrimary == null ? [] : filter(regular, workload => workload.key == httpPrimary.containerName)
var owner = empty(regular) ? fail('ACA requires at least one regular container.')
  : !empty(invalidInit) ? fail('Init containers cannot declare ports or probes.')
  : httpPrimary != null && empty(listeners) ? fail('The HTTP primary must identify a regular workload.')
  : length(listeners) > 1 ? fail('Declare at most one HTTP port across all regular containers.')
  : listeners[?0]
var ports = filter(items(owner.?value.?ports ?? {}), entry => httpPrimary == null || entry.value.containerPort == httpPrimary.targetPort)
var port = owner == null ? null
  : length(ports) != 1 || (ports[?0].?value.?protocol ?? 'TCP') != 'TCP'
    ? fail('ACA requires one HTTP port using TCP.')
    : ports[0].value.?containerPort ?? fail('A declared HTTP port requires containerPort.')
var external = !empty(externalIngressContainerId) && externalIngressContainerId =~ context.resource.id
  ? (empty(binding) ? true : fail('Delegated TCP ingress must be internal.'))
  : false

var extensions = props.?extensions ?? {}
var daprSidecar = empty(filter(items(extensions), entry => entry.key != 'daprSidecar'))
  ? extensions.?daprSidecar
  : fail('ACA supports only the daprSidecar extension.')
var unsupportedSettings = filter(items(daprSidecar ?? {}), setting => !contains(['appId', 'appPort'], setting.key))
var daprAppId = daprSidecar.?appId ?? appName
var daprAppPort = daprSidecar.?appPort ?? port
var reservedPorts = [3500, 50001]

var tcpPorts = !empty(binding) ? flatten(map(regular, workload => map(items(workload.value.?ports ?? {}), entry =>
  (entry.value.?protocol ?? 'TCP') == 'TCP' ? { containerName: workload.key, targetPort: entry.value.containerPort }
    : fail('A TCP app cannot declare UDP ports.')))) : []
var declaredTcp = union(tcpPorts, [])
var endpoints = map(incoming, route => tcpEndpoint(route, binding, declaredTcp))
var mappings = length(union(map(declaredTcp, p => p.targetPort), [])) != length(declaredTcp)
  ? fail('Regular workloads cannot share a TCP target port.')
  : tcpMappings(union(endpoints, []), daprSidecar == null ? [] : reservedPorts, httpPrimary != null)
var tcpHosts = union(map(endpoints, endpoint => endpoint.containerName), [])

// Explicitly disable Dapr on the next deployment if the app no longer declares the extension.
var dapr = daprSidecar == null ? { enabled: false }
  : !empty(unsupportedSettings) ? fail('ACA daprSidecar supports only appId and appPort, not a named Dapr config or other settings.')
  : {
      enabled: true
      appId: validDaprAppId(daprAppId)
        ? daprAppId
        : fail('Dapr appId must be 1-32 lowercase letters, digits or single hyphens, starting with a letter and ending with a letter or digit.')
      ...(daprAppPort != null ? {
        appPort: contains(reservedPorts, port ?? 0) || contains(reservedPorts, daprAppPort)
          ? fail('Dapr reserves ports 3500 and 50001. Choose other ingress and app ports.')
          : daprAppPort >= 1 && daprAppPort <= 65535 ? daprAppPort : fail('Dapr appPort must be between 1 and 65535.')
      } : {})
      appProtocol: 'http'
    }

func resourceTarget(target object) object =>
  (target.?averageUtilization ?? 0) >= 1 && (target.?averageUtilization ?? 0) <= 100
    ? { type: 'Utilization', value: string(target.averageUtilization) }
    : (target.?averageValue ?? 0) > 0
      ? { type: 'AverageValue', value: string(target.averageValue) }
      : fail('CPU and memory require averageUtilization from 1 to 100 or a positive averageValue.')

func scaleRule(metric object) object =>
  length(items(metric.?target ?? {})) != 1
    ? fail('Specify exactly one scaling target per metric.')
    : contains(['cpu', 'memory'], metric.kind) && metric.?customMetric == null ? {
        name: metric.kind
        custom: { type: metric.kind, metadata: resourceTarget(metric.target) }
      }
      : metric.kind == 'custom' && metric.?customMetric == 'httpConcurrency' && (metric.target.?averageValue ?? 0) > 0 ? {
          name: 'http'
          http: { metadata: { concurrentRequests: string(metric.target.averageValue) } }
        }
        : fail('Use cpu, memory or custom httpConcurrency with a positive averageValue.')

var autoscaling = props.?autoScaling
var replicas = props.?replicas ?? 1
var ceiling = autoscaling == null ? replicas : (autoscaling.?maxReplicas ?? 10)
var metrics = autoscaling.?metrics ?? []
var kinds = map(metrics, metric => metric.kind)
var rules = autoscaling == null ? []
  : empty(metrics) || length(union(kinds, [])) != length(kinds)
  ? fail('Specify at least one scaling metric and at most one of each kind.')
  : port == null && (replicas == 0 || !empty(filter(metrics, metric => metric.?customMetric == 'httpConcurrency')))
    ? fail('HTTP concurrency and scale to zero require an HTTP listener.')
  : replicas == 0 && kinds != ['custom']
    ? fail('Only HTTP concurrency can scale to zero. CPU and memory need at least one replica.')
    : map(metrics, metric => scaleRule(metric))
var scale = !empty(binding) && replicas == 0 ? fail('A TCP workload requires at least one replica.')
  : replicas < 0 || ceiling < 1 || ceiling > 1000 || replicas > ceiling
  ? fail('ACA requires 0 <= replicas <= maxReplicas and a maximum of 1 to 1000.')
  : {
      minReplicas: replicas
      maxReplicas: ceiling
      ...(autoscaling != null ? { rules: rules } : {})
    }

func bounded(field string, value int, low int, high int) int =>
  value >= low && value <= high ? value : fail('ACA probe ${field} must be between ${low} and ${high}.')

func probeHandler(check object) object =>
  check.?exec != null || (check.?httpGet == null) == (check.?tcpSocket == null)
    ? fail('Specify exactly one HTTP GET or TCP socket probe. ACA does not support exec.')
    : check.?httpGet != null ? {
        httpGet: {
          port: bounded('port', check.httpGet.port, 1, 65535)
          path: startsWith(check.httpGet.?path ?? '', '/') ? check.httpGet.path : fail('HTTP probes require an absolute path.')
          scheme: contains(['http', 'https'], check.httpGet.?scheme ?? 'http')
            ? toUpper(check.httpGet.?scheme ?? 'http')
            : fail('HTTP probe scheme must be http or https.')
          ...(!empty(check.httpGet.?httpHeaders ?? []) ? {
            httpHeaders: map(check.httpGet.httpHeaders, header => !empty(trim(header.?name ?? '')) && header.?value != null
              ? { name: header.name, value: header.value }
              : fail('ACA HTTP probe headers require both name and value.'))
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
    initialDelaySeconds: bounded('initialDelaySeconds', check.initialDelaySeconds, 1, 60)
  } : {})
  ...(check.?terminationGracePeriodSeconds != null ? {
    terminationGracePeriodSeconds: kind == 'Liveness'
      ? bounded('terminationGracePeriodSeconds', check.terminationGracePeriodSeconds, 0, 3600)
      : fail('Readiness probes cannot set terminationGracePeriodSeconds.')
  } : {})
}

func healthChecks(spec object) object =>
  spec.?readinessProbe == null && spec.?livenessProbe == null ? {} : {
    probes: concat(
      spec.?readinessProbe != null ? [probe('Readiness', spec.readinessProbe)] : [],
      spec.?livenessProbe != null ? [probe('Liveness', spec.livenessProbe)] : []
    )
  }

// Check the decimal text first. Otherwise, json() could round an invalid CPU request to a multiple of 0.25.
func decimalCpu(parts array) string =>
  length(parts) == 1 ? '${parts[0]}.00'
  : length(parts) == 2 && !empty(parts[1]) && empty(replace(skip(parts[1], 2), '0', ''))
    ? '${parts[0]}.${take('${parts[1]}0', 2)}'
    : fail('Specify CPU as a decimal in 0.25 CPU increments.')

func allocation(cpu string, mib int) object =>
  mib > 0 && mib == (indexOf(['0.25', '0.50', '0.75', '1.00', '1.25', '1.50', '1.75', '2.00'], cpu) + 1) * 512
    ? { cpu: json(cpu), memory: '${mib / 1024}${mib % 1024 == 0 ? '' : '.5'}Gi' }
    : fail('Specify matching CPU and memory requests in 0.25 CPU / 512 MiB increments up to 2 CPU.')

func requests(spec object) object =>
  spec.?resources.?limits == null && spec.?workingDir == null
    ? (spec.?resources.?requests ?? { cpu: '0.25', memoryInMib: 512 })
    : fail('ACA does not support limits or workingDir.')

// CPU and memory increase together, so the memory total covers both limits. Init containers run one at a time.
var concurrentMiB = reduce(regular, 0, (total, item) => total + (requests(item.value).?memoryInMib ?? 0))

// Check that each connection resolves to its declared Radius resource, regardless of the alias.
var resolved = context.resource.?connections ?? {}
var links = map(items(props.?connections ?? {}), link => {
  alias: link.key
  defaults: link.value.?disableDefaultEnvVars != true
  resource: (resolved[?link.key].?id ?? '') =~ link.value.source
    ? resolved[link.key]
    : fail('ACA requires each connection to resolve to its declared source.')
})
var secrets = filter(links, link => link.resource.type =~ 'Radius.Security/secrets')
var disks = filter(links, link => link.resource.type =~ 'Radius.Compute/persistentVolumes')
var peers = filter(links, link => link.resource.type =~ 'Radius.Compute/containers')
var secretStores = filter(links, link => link.resource.type =~ 'Radius.Dapr/secretStores')
var stateStores = filter(links, link => link.resource.type =~ 'Radius.Dapr/stateStores')
var configurationStores = filter(links, link => link.resource.type =~ 'Radius.Dapr/configurationStores')
var brokers = filter(links, link => link.resource.type =~ 'Radius.Dapr/pubSubBrokers')
var blobs = filter(links, link => link.resource.type =~ 'Radius.Dapr/blobBindings')
var components = concat(secretStores, stateStores, brokers, configurationStores, blobs)
var overrides = items(props.?recipe.?parameters ?? {})
var platformKeys = ['daprstore', 'daprstatestore', 'daprconfigurationstore', 'daprpubsub', 'daprblobbindings', 'acaenvironmentid', 'acrpullidentityid', 'acrloginserver', 'externalingresscontainerid']
var enabledAppId = daprSidecar == null ? '' : daprAppId
var blobIds = map(daprBlobBindings, binding => toLower(binding.bindingId))
var blobIdentities = length(union(blobIds, [])) != length(blobIds) || !empty(filter(blobs, link => !contains(blobIds, toLower(link.resource.id))))
  ? fail('Connect only distinct platform-approved Blob bindings.')
  : flatten(map(daprBlobBindings, binding => componentIdentities(binding, filter(blobs, link => link.resource.id =~ binding.bindingId), enabledAppId, context, acaEnvironmentId)))
var daprIdentities = !empty(filter(overrides, entry => contains(platformKeys, toLower(entry.key))))
  ? fail('The resource cannot override platform identity, registry or Dapr component parameters.')
  : concat(
      componentIdentities(daprStore, secretStores, enabledAppId, context, acaEnvironmentId),
      componentIdentities(redisBinding(daprStateStore, 'Radius.Dapr/stateStores'), stateStores, enabledAppId, context, acaEnvironmentId),
      componentIdentities(redisBinding(daprConfigurationStore, 'Radius.Dapr/configurationStores'), configurationStores, enabledAppId, context, acaEnvironmentId),
      componentIdentities(daprPubSub, brokers, enabledAppId, context, acaEnvironmentId),
      blobIdentities
    )
var componentEnv = map(filter(components, link => link.defaults), link => {
  name: toUpper('CONNECTION_${link.alias}_COMPONENTNAME')
  value: link.resource.properties.?componentName ?? fail('Missing or mismatched Dapr component name.')
})

func secretUrls(outputs object) object =>
  !empty(outputs.?keyVaultUrls ?? {}) ? outputs.keyVaultUrls
    : !empty(outputs.?secretKey ?? '') && !empty(outputs.?keyVaultUrl ?? '') ? { '${outputs.secretKey}': outputs.keyVaultUrl }
    : fail('A connected secret must provide Key Vault references.')

var credentials = map(secrets, link => {
  alias: link.alias
  defaults: link.defaults
  id: toLower(link.resource.id)
  name: link.resource.name
  outputs: link.resource.properties.?status.?computedValues ?? {}
})
var secretNames = map(credentials, secret => toLower(secret.name))
// Keep the ACA name "credential" with its original source when adding keys or connections.
var legacyKey = credentials[?0].?outputs.?secretKey ?? ''
var initialRef = length(credentials) == 1 && !empty(legacyKey) ? uniqueString(credentials[0].id, legacyKey) : ''
var legacyRef = props.?status.?computedValues.?legacyRef ?? initialRef
var bindings = flatten(map(credentials, secret => map(items(secretUrls(secret.outputs)), entry => {
  source: { secretName: secret.name, key: entry.key }
  defaultName: secret.defaults ? toUpper('CONNECTION_${secret.alias}_${entry.key}') : ''
  ref: uniqueString(secret.id, entry.key)
  keyVaultUrl: entry.value
  identity: secret.outputs.?userAssignedIdentityId ?? ''
})))
var refs = map(bindings, binding => binding.ref == legacyRef ? 'credential' : 's-${binding.ref}')
var sources = map(bindings, binding => binding.source)

func explicitEnv(env array, sources array, refs array) array => map(env, e => e.value.?valueFrom == null && e.value.?value != null
  ? { name: e.key, value: e.value.value }
  : e.value.?value == null && contains(sources, e.value.?valueFrom.?secretKeyRef ?? {})
    ? { name: e.key, secretRef: refs[indexOf(sources, e.value.valueFrom.secretKeyRef)] }
    : fail('Each environment variable requires a plain value or a matching connected secretKeyRef.'))

var indices = range(0, length(bindings))
var secretEnv = map(filter(indices, i => !empty(bindings[i].defaultName)), i => { name: bindings[i].defaultName, secretRef: refs[i] })
var diskEnv = flatten(map(filter(disks, disk => disk.defaults), disk => map(filter(items(disk.resource.properties), p =>
  contains(['sizeInGib', 'allowedAccessModes'], p.key) && p.value != null
), p => { name: toUpper('CONNECTION_${disk.alias}_${p.key}'), value: string(p.value) })))

// After a listener is removed, a peer may still report hosts from the previous revision.
func peerHosts(properties object) object =>
  properties.?containers != null && empty(httpListeners(items(properties.?containers ?? {})))
    ? {}
    : (properties.?hosts ?? properties.?status.?computedValues.?hosts ?? {})

var peerDefaults = map(filter(peers, peer => peer.defaults), peer => {
  name: toUpper('CONNECTION_${peer.alias}_HOSTS')
  hosts: peerHosts(peer.resource.properties)
})
var defaults = length(links) == length(secrets) + length(disks) + length(peers) + length(components)
  ? concat(secretEnv, diskEnv, peerDefaults, componentEnv)
  : fail('ACA supports only containers, secrets, persistent volumes and configured Dapr components.')

func inheritedEnv(defaults array, names array) array => map(filter(defaults, e => !contains(names, e.name)), e =>
  e.?hosts == null ? e : {
    name: e.name
    value: length(items(e.hosts)) == 1 && !empty(items(e.hosts)[?0].?value ?? '')
      ? string(e.hosts)
      : fail('A connected ACA container must return one nonempty host.')
  })

func checkedEnv(env array) array =>
  length(union(map(env, e => e.name), [])) == length(env) ? env : fail('Connection environment variable names collide.')

var declaredEnvs = map(workloads, item => items(item.value.?env ?? {}))
var environments = map(declaredEnvs, env => checkedEnv(concat(
  explicitEnv(env, sources, refs),
  inheritedEnv(defaults, map(env, e => e.key))
)))
var usedRefs = map(flatten(environments), e => e.?secretRef ?? '')
// Environment variables that use the same key share one ACA reference.
var appSecrets = map(filter(indices, i => contains(usedRefs, refs[i])), i => {
  name: refs[i]
  keyVaultUrl: !empty(bindings[i].keyVaultUrl) && !empty(bindings[i].identity)
    ? bindings[i].keyVaultUrl
    : fail('A referenced key requires its Key Vault URL and managed identity.')
  identity: bindings[i].identity
})

// Match the exact registry host so a repository path or similar DNS suffix cannot select the identity.
var server = toLower(acrLoginServer)
var label = first(split(server, '.'))
var validLabel = length(label) >= 5 && length(label) <= 63 && !startsWith(label, '-') && !endsWith(label, '-') && validLabelCharacters(label)
var validServer = validLabel && server == '${label}.azurecr.io'
var identityParts = split(acrPullIdentityId, '/')
var validIdentity = length(identityParts) == 9 && !empty(identityParts[?2] ?? '') && !empty(identityParts[?4] ?? '') && !empty(last(identityParts))
  ? acrPullIdentityId =~ '/subscriptions/${identityParts[2]}/resourceGroups/${identityParts[4]}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/${identityParts[8]}'
  : false
var matchingImages = filter(workloads, item => contains(item.value.image, '/') && first(split(item.value.image, '/')) =~ server)
var pullFromAcr = empty(server) && empty(acrPullIdentityId) ? false
  : validServer && validIdentity ? !empty(matchingImages)
  : fail('Provide an ACR login server and the full ARM ID of its user-assigned pull identity together.')
var vaultIdentities = union(map(appSecrets, secret => secret.identity), [])
var appIdentities = reduce(daprIdentities, vaultIdentities, (ids, id) => contains(map(ids, existing => toLower(existing)), toLower(id)) ? ids : concat(ids, [id]))
var pullIdentity = filter(appIdentities, id => id =~ acrPullIdentityId)[?0] ?? acrPullIdentityId
var identities = union(appIdentities, pullFromAcr ? [pullIdentity] : [])

var volumes = items(props.?volumes ?? {})
var mounts = map(workloads, item => item.value.?volumeMounts ?? [])
var mounted = map(flatten(mounts), mount => mount.volumeName)
var diskIds = map(disks, disk => toLower(disk.resource.id))
var volumeIds = map(volumes, volume => toLower(volume.value.?persistentVolume.?resourceId ?? ''))
var volumeKeys = map(volumes, volume => volume.key)
var volumeNames = map(volumeKeys, key => key == 'data' ? 'data' : 'v-${uniqueString(key)}')

func storageName(storage object, environmentId string) string =>
  (storage.?acaEnvironmentId ?? '') =~ environmentId && !empty(storage.?storageName ?? '')
    ? storage.storageName
    : fail('The Azure Files binding must belong to this ACA environment.')

func readWriteMany(volume object) bool =>
  (volume.?persistentVolume.?accessMode ?? 'ReadWriteMany') == 'ReadWriteMany' && volume.?emptyDir == null && volume.?secretName == null

var storageNames = map(disks, disk => (disk.resource.properties.?allowedAccessModes ?? 'ReadWriteMany') == 'ReadWriteMany'
  ? storageName(disk.resource.properties.?status.?computedValues ?? {}, acaEnvironmentId)
  : fail('Only ReadWriteMany Azure Files shares are supported.'))
var uniqueDisks = length(union(diskIds, [])) == length(diskIds) && length(union(storageNames, [])) == length(storageNames)
var unusedDisks = filter(diskIds, id => !contains(volumeIds, id))
var appVolumes = map(volumes, (volume, i) => {
  name: volumeNames[i]
  storageType: 'AzureFile'
  storageName: contains(diskIds, volumeIds[i]) && contains(mounted, volume.key) && readWriteMany(volume.value)
    ? storageNames[indexOf(diskIds, volumeIds[i])]
    : fail('Connect and mount a matching ReadWriteMany persistent volume for each declaration.')
})

func absolutePath(path string) bool =>
  startsWith(path, '/') && !endsWith(path, '/') && !contains(path, '//') && !contains(split(path, '/'), '.') && !contains(split(path, '/'), '..')

func validPath(path string, paths array) bool =>
  absolutePath(path) && length(filter(paths, other => other == path || startsWith(other, '${path}/'))) == 1

func containerMounts(mounts array, volumeKeys array, volumeNames array) array => map(mounts, mount => {
  volumeName: contains(volumeKeys, mount.volumeName)
    ? volumeNames[indexOf(volumeKeys, mount.volumeName)]
    : fail('Each mount must name a declared volume.')
  mountPath: validPath(mount.mountPath, map(mounts, m => m.mountPath)) ? mount.mountPath : fail('Use distinct, non-overlapping absolute mount paths.')
})

var specs = map(workloads, (item, i) => {
  init: item.value.?initContainer ?? false
  container: {
    name: toLower(item.key)
    image: item.value.image
    command: item.value.?command
    args: item.value.?args
    resources: allocation(decimalCpu(split(requests(item.value).?cpu ?? '', '.')), requests(item.value).?memoryInMib ?? 0)
    env: environments[i]
    volumeMounts: containerMounts(mounts[i], volumeKeys, volumeNames)
    ...(item.value.?initContainer == true ? {} : healthChecks(item.value))
  }
})
var containers = map(filter(specs, s => !s.init), s => s.container)
var initContainers = map(filter(specs, s => s.init), s => s.container)

resource app 'Microsoft.App/containerApps@2025-01-01' = {
  name: appName
  location: acaLocation
  identity: !empty(identities) ? {
    type: 'UserAssigned'
    userAssignedIdentities: toObject(identities, id => id, id => {})
  } : { type: 'None' }
  properties: {
    environmentId: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
      ? acaEnvironmentId
      : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
    configuration: {
      activeRevisionsMode: 'Single'
      dapr: dapr
      registries: pullFromAcr ? [{ server: server, identity: pullIdentity }] : []
      identitySettings: contains(identities, pullIdentity) ? [{ identity: pullIdentity, lifecycle: 'None' }] : []
      ingress: port != null ? {
        external: external
        allowInsecure: false
        transport: 'auto'
        targetPort: port >= 1 && port <= 65535 ? port : fail('The HTTP port must be between 1 and 65535.')
        ...(httpPrimary != null ? { additionalPortMappings: mappings } : {})
      } : !empty(mappings) ? {
        transport: 'tcp'
        external: external
        targetPort: mappings[0].targetPort
        exposedPort: mappings[0].exposedPort
        additionalPortMappings: skip(mappings, 1)
      } : external ? fail('Direct external ingress requires an HTTP listener.') : null
      secrets: length(union(secretNames, [])) == length(secretNames) && length(union(refs, [])) == length(refs)
        ? appSecrets
        : fail('Ambiguous secret names or references.')
    }
    template: {
      scale: scale
      containers: concurrentMiB <= 4096 ? containers : fail('Regular containers together must not exceed 2 CPU and 4096 MiB per replica.')
      initContainers: initContainers
      volumes: uniqueDisks && empty(unusedDisks) && length(union(volumeNames, [])) == length(volumeNames)
        ? appVolumes
        : fail('Each matching ReadWriteMany volume connection must be unique and mounted.')
    }
  }
}

var ingressHost = owner == null && empty(mappings) ? '' : app.properties.configuration.ingress.fqdn

output result object = {
  resources: [app.id]
  values: {
    legacyRef: legacyRef
    hosts: toObject(union(tcpHosts, owner == null ? [] : [owner.key]), key => key, key => ingressHost)
  }
  ...(!empty(tcpIngress) ? {
    delegatedOutputs: map(incoming, (route, i) => {
      id: route.id
      revision: route.revision
      values: {
        listener: { hostname: ingressHost, port: endpoints[i].exposedPort, protocol: 'TCP' }
      }
    })
  } : {})
}
