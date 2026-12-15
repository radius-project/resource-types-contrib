import { matchesScopes, storeComponentName, storeScopes, validDaprAppId, validLabelCharacters } from './dapr.bicep'

@description('Radius container context and resolved connections.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment.')
param acaLocation string

@description('Full Radius Container ID selected for direct external ingress. Empty keeps every app internal.')
param externalIngressContainerId string = ''

@description('Optional ACR login server for workload images, without a scheme or repository path.')
param acrLoginServer string = ''

@description('Full ARM ID of an existing user-assigned identity with pull access to the workload registry.')
param acrPullIdentityId string = ''

@description('Optional platform binding for the ACA Dapr Key Vault secret store.')
param daprStore object = {}

var props = context.resource.properties
var appName = 'ca-${context.azure.resourceNameHash}'

// items() orders the keys, so init order does not depend on JSON property order.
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
var listeners = filter(regular, item => !empty(item.value.?ports ?? {}))
var owner = empty(regular) ? fail('ACA requires at least one regular container.')
  : !empty(invalidInit) ? fail('Init containers cannot declare ports or probes.')
  : length(listeners) == 1 ? listeners[0] : fail('Declare one HTTP port across all regular containers.')
var ports = items(owner.value.ports)
var port = length(ports) == 1 && (ports[?0].?value.?protocol ?? 'TCP') == 'TCP'
  ? ports[0].value.containerPort
  : fail('ACA requires one HTTP port using TCP.')

var extensions = props.?extensions ?? {}
var daprSidecar = empty(filter(items(extensions), entry => entry.key != 'daprSidecar'))
  ? extensions.?daprSidecar
  : fail('ACA supports only the daprSidecar extension.')
var unsupportedSettings = filter(items(daprSidecar ?? {}), setting => !contains(['appId', 'appPort'], setting.key))
var daprAppId = daprSidecar.?appId ?? appName
var daprAppPort = daprSidecar.?appPort ?? port
var reservedPorts = [3500, 50001]

// Send an explicit disable on redeploy when the extension is removed.
var dapr = daprSidecar == null ? { enabled: false }
  : !empty(unsupportedSettings) ? fail('ACA daprSidecar supports only appId and appPort, not a named Dapr config or other settings.')
  : {
      enabled: true
      appId: validDaprAppId(daprAppId)
        ? daprAppId
        : fail('Dapr appId must be 1-32 lowercase letters, digits or single hyphens, starting with a letter and ending with a letter or digit.')
      appPort: contains(reservedPorts, port) || contains(reservedPorts, daprAppPort)
        ? fail('Dapr reserves ports 3500 and 50001. Choose other ingress and app ports.')
        : daprAppPort >= 1 && daprAppPort <= 65535 ? daprAppPort : fail('Dapr appPort must be between 1 and 65535.')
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
  : replicas == 0 && kinds != ['custom']
    ? fail('Only HTTP concurrency can scale to zero. CPU and memory need at least one replica.')
    : map(metrics, metric => scaleRule(metric))
var scale = replicas < 0 || ceiling < 1 || ceiling > 1000 || replicas > ceiling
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

func allocation(cpu string, mib int) object =>
  mib > 0 && mib == (indexOf(['0.25', '0.5', '0.75', '1', '1.25', '1.5', '1.75', '2'], cpu) + 1) * 512
    ? { cpu: json(cpu), memory: '${mib / 1024}${mib % 1024 == 0 ? '' : '.5'}Gi' }
    : fail('Specify matching CPU and memory requests in 0.25 CPU / 512 MiB increments up to 2 CPU.')

func requests(spec object) object =>
  spec.?resources.?limits == null && spec.?workingDir == null
    ? (spec.?resources.?requests ?? { cpu: '0.25', memoryInMib: 512 })
    : fail('ACA does not support limits or workingDir.')

// The fixed CPU/memory ratio lets one sum enforce both caps. Init containers run one at a time.
var concurrentMiB = reduce(regular, 0, (total, item) => total + (requests(item.value).?memoryInMib ?? 0))

// Match declarations to resolved Radius resources, not to a fixed connection alias.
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
var stores = filter(links, link => link.resource.type =~ 'Radius.Dapr/secretStores')

// App IDs alone are chosen by the workload author. Pin the consumer's Radius ID as well.
var overrides = items(props.?recipe.?parameters ?? {})
var platformKeys = ['daprstore', 'acaenvironmentid', 'acrpullidentityid', 'acrloginserver']
var approved = !empty(filter(overrides, entry => contains(platformKeys, toLower(entry.key))))
  ? fail('The resource cannot override platform identity, registry or Dapr store parameters.')
  : empty(daprStore) ? [] : storeScopes(daprStore)
var reservedAppId = daprSidecar != null && contains(approved, daprAppId)
var store = stores[?0].?resource
var storeProps = store.?properties ?? {}
var storeValues = storeProps.?status.?computedValues ?? {}
var componentName = storeValues.?componentName ?? ''
var readerId = empty(daprStore) ? '' : resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', daprStore.identityName)
var storeAccess = empty(stores) && !reservedAppId ? false
  : !reservedAppId || (daprStore.?consumers[?daprAppId] ?? '') !~ context.resource.id
    ? fail('A Dapr store requires an enabled sidecar and a platform-approved app and container ID.')
  : length(stores) != 1 || (store.?id ?? '') !~ daprStore.storeId
    ? fail('Connect exactly one approved Dapr secret store.')
  : context.application.id !~ daprStore.applicationId || context.environment.id !~ daprStore.environmentId
    ? fail('The consumer must belong to the approved Radius application and environment.')
  : (storeProps.?application ?? '') !~ daprStore.applicationId || (storeProps.?environment ?? '') !~ daprStore.environmentId
    ? fail('The store must belong to the approved Radius application and environment.')
  : (storeValues.?acaEnvironmentId ?? '') !~ acaEnvironmentId || (storeValues.?userAssignedIdentityId ?? '') !~ readerId || storeValues.?vaultName != daprStore.vaultName
    ? fail('The deployed Dapr store must match the ACA environment, identity and vault.')
  : storeProps.?componentName != componentName || componentName != storeComponentName(daprStore, acaEnvironmentId)
    ? fail('Missing or mismatched Dapr component name.')
  : !matchesScopes(storeValues.?scopes ?? [], approved) || !matchesScopes(storeProps.?scopes ?? [], approved)
    ? fail('The declared and deployed Dapr scopes must match the approved consumers.')
  : true
var storeEnv = map(filter(stores, link => link.defaults), link => {
  name: toUpper('CONNECTION_${link.alias}_COMPONENTNAME')
  value: componentName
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
// Reserve the old ACA "credential" name for its original source, even when adding keys or connections.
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
// As on Kubernetes, hosts is a JSON map keyed by container name. Never forward peer configuration.
var peerDefaults = map(filter(peers, peer => peer.defaults), peer => {
  name: toUpper('CONNECTION_${peer.alias}_HOSTS')
  hosts: peer.resource.properties.?hosts ?? peer.resource.properties.?status.?computedValues.?hosts ?? {}
})
var defaults = length(links) == length(secrets) + length(disks) + length(peers) + length(stores)
  ? concat(secretEnv, diskEnv, peerDefaults, storeEnv)
  : fail('ACA supports only container, secret, persistent volume and Dapr secret store connections.')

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
// Build one ACA reference per used key, not per environment variable.
var appSecrets = map(filter(indices, i => contains(usedRefs, refs[i])), i => {
  name: refs[i]
  keyVaultUrl: !empty(bindings[i].keyVaultUrl) && !empty(bindings[i].identity)
    ? bindings[i].keyVaultUrl
    : fail('A referenced key requires its Key Vault URL and managed identity.')
  identity: bindings[i].identity
})

// Compare the registry component only. A repository path or lookalike DNS suffix must not select this identity.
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
var storeIdentity = filter(vaultIdentities, id => id =~ readerId)[?0] ?? readerId
var appIdentities = union(vaultIdentities, storeAccess ? [storeIdentity] : [])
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
    resources: allocation(requests(item.value).?cpu ?? '', requests(item.value).?memoryInMib ?? 0)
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
      ingress: {
        external: !empty(externalIngressContainerId) && externalIngressContainerId =~ context.resource.id
        allowInsecure: false
        transport: 'auto'
        targetPort: port >= 1 && port <= 65535 ? port : fail('The HTTP port must be between 1 and 65535.')
      }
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

output result object = {
  resources: [app.id]
  values: {
    legacyRef: legacyRef
    hosts: {
      '${owner.key}': app.properties.configuration.ingress.fqdn
    }
  }
}
