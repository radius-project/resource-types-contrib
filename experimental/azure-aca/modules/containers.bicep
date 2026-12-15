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

var props = context.resource.properties
var workloads = items(props.containers)
var workload = length(workloads) == 1 && (props.?restartPolicy ?? 'Always') == 'Always' && empty(props.?extensions ?? {}) && empty(props.?platformOptions ?? {})
  ? workloads[0]
  : fail('ACA supports one container with restartPolicy Always and no extensions or platform options.')
var container = workload.value
var spec = container.?initContainer != true && container.?workingDir == null
  ? container
  : fail('ACA requires an ordinary container without workingDir.')
var ports = items(spec.?ports ?? {})
var port = length(ports) == 1 && (ports[?0].?value.?protocol ?? 'TCP') == 'TCP'
  ? ports[0].value.containerPort
  : fail('ACA requires one HTTP port using TCP.')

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

var probes = concat(
  spec.?readinessProbe != null ? [probe('Readiness', spec.readinessProbe)] : [],
  spec.?livenessProbe != null ? [probe('Liveness', spec.livenessProbe)] : []
)

// Consumption allocations come in 0.25 CPU / 512 MiB increments.
var requests = spec.?resources.?requests ?? { cpu: '0.25', memoryInMib: 512 }
var mib = requests.?memoryInMib ?? 0
var units = indexOf(['0.25', '0.5', '0.75', '1', '1.25', '1.5', '1.75', '2'], requests.?cpu ?? '') + 1
var allocation = units > 0 && mib == units * 512 && spec.?resources.?limits == null
  ? { cpu: json(requests.cpu), memory: '${mib / 1024}${mib % 1024 == 0 ? '' : '.5'}Gi' }
  : fail('Specify matching CPU and memory requests in 0.25 CPU / 512 MiB increments up to 2 CPU, without limits.')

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

var env = items(spec.?env ?? {})
var envNames = map(env, e => e.key)
var explicitEnv = map(env, e => e.value.?valueFrom == null && e.value.?value != null
  ? { name: e.key, value: e.value.value }
  : e.value.?value == null && contains(sources, e.value.?valueFrom.?secretKeyRef ?? {})
    ? { name: e.key, secretRef: refs[indexOf(sources, e.value.valueFrom.secretKeyRef)] }
    : fail('Each environment variable requires a plain value or a matching connected secretKeyRef.'))
var indices = range(0, length(bindings))
var defaults = filter(indices, i => !empty(bindings[i].defaultName) && !contains(envNames, bindings[i].defaultName))
var secretEnv = map(defaults, i => { name: bindings[i].defaultName, secretRef: refs[i] })
var usedRefs = map(concat(explicitEnv, secretEnv), e => e.?secretRef ?? '')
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
var invalidCharacters = filter(range(0, length(label)), i => !contains('abcdefghijklmnopqrstuvwxyz0123456789-', substring(label, i, 1)))
var validLabel = length(label) >= 5 && length(label) <= 63 && !startsWith(label, '-') && !endsWith(label, '-') && empty(invalidCharacters)
var validServer = validLabel && server == '${label}.azurecr.io'
var identityParts = split(acrPullIdentityId, '/')
var validIdentity = length(identityParts) == 9 && !empty(identityParts[?2] ?? '') && !empty(identityParts[?4] ?? '') && !empty(last(identityParts))
  ? acrPullIdentityId =~ '/subscriptions/${identityParts[2]}/resourceGroups/${identityParts[4]}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/${identityParts[8]}'
  : false
var pullFromAcr = empty(server) && empty(acrPullIdentityId) ? false
  : validServer && validIdentity ? contains(spec.image, '/') && first(split(spec.image, '/')) =~ server
  : fail('Provide an ACR login server and the full ARM ID of its user-assigned pull identity together.')
var vaultIdentities = union(map(appSecrets, secret => secret.identity), [])
var pullIdentity = filter(vaultIdentities, id => id =~ acrPullIdentityId)[?0] ?? acrPullIdentityId
var identities = union(vaultIdentities, pullFromAcr ? [pullIdentity] : [])

var diskEnv = flatten(map(filter(disks, disk => disk.defaults), disk => map(filter(items(disk.resource.properties), p =>
  contains(['sizeInGib', 'allowedAccessModes'], p.key) && p.value != null && !contains(envNames, toUpper('CONNECTION_${disk.alias}_${p.key}'))
), p => { name: toUpper('CONNECTION_${disk.alias}_${p.key}'), value: string(p.value) })))
// As on Kubernetes, hosts is a JSON map keyed by container name. Never forward peer configuration.
var peerDefaults = map(filter(peers, peer => peer.defaults && !contains(envNames, toUpper('CONNECTION_${peer.alias}_HOSTS'))), peer => {
  name: toUpper('CONNECTION_${peer.alias}_HOSTS')
  hosts: peer.resource.properties.?hosts ?? peer.resource.properties.?status.?computedValues.?hosts ?? {}
})
var peerEnv = map(peerDefaults, peer => {
  name: peer.name
  value: length(items(peer.hosts)) == 1 && !empty(items(peer.hosts)[?0].?value ?? '')
    ? string(peer.hosts)
    : fail('A connected ACA container must return one nonempty host.')
})
var environmentVariables = concat(explicitEnv, secretEnv, diskEnv, peerEnv)
var names = map(environmentVariables, variable => variable.name)

var volumes = items(props.?volumes ?? {})
var mounts = spec.?volumeMounts ?? []
var mounted = map(mounts, mount => mount.volumeName)
var paths = map(mounts, mount => mount.mountPath)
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

var appMounts = map(mounts, mount => {
  volumeName: contains(volumeKeys, mount.volumeName)
    ? volumeNames[indexOf(volumeKeys, mount.volumeName)]
    : fail('Each mount must name a declared volume.')
  mountPath: validPath(mount.mountPath, paths) ? mount.mountPath : fail('Use distinct, non-overlapping absolute mount paths.')
})

resource app 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'ca-${context.azure.resourceNameHash}'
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
      containers: [
        {
          name: toLower(workload.key)
          image: spec.image
          command: spec.?command
          args: spec.?args
          resources: allocation
          env: length(links) == length(secrets) + length(disks) + length(peers)
            ? length(union(names, [])) == length(names) ? environmentVariables : fail('Connection environment variable names collide.')
            : fail('ACA supports only container, secret and persistent volume connections.')
          volumeMounts: appMounts
          ...(!empty(probes) ? { probes: probes } : {})
        }
      ]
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
      '${workload.key}': app.properties.configuration.ingress.fqdn
    }
  }
}
