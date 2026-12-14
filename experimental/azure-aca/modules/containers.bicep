@description('Radius container context and resolved connections.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment.')
param acaLocation string

@description('Full Radius Container ID selected for direct external ingress. Empty keeps every app internal.')
param externalIngressContainerId string = ''

var props = context.resource.properties
var workloads = items(props.containers)
var singleReplica = (props.?replicas ?? 1) == 1 && (props.?restartPolicy ?? 'Always') == 'Always' && props.?autoScaling == null
var workload = length(workloads) == 1 && singleReplica && empty(props.?extensions ?? {}) && empty(props.?platformOptions ?? {})
  ? workloads[0]
  : fail('ACA supports one always-running container and replica without scaling, extensions or platform options.')
var container = workload.value
var spec = container.?initContainer != true && container.?workingDir == null && container.?livenessProbe == null && container.?readinessProbe == null
  ? container
  : fail('ACA requires an ordinary container without workingDir or custom probes.')
var ports = items(spec.?ports ?? {})
var port = length(ports) == 1 && (ports[?0].?value.?protocol ?? 'TCP') == 'TCP'
  ? ports[0].value.containerPort
  : fail('ACA requires one HTTP port using TCP.')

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
var secret = secrets[?0]
var disk = disks[?0]
var credentials = secret.?resource.?properties.?status.?computedValues ?? {}
var storage = disk.?resource.?properties.?status.?computedValues ?? {}

var env = items(spec.?env ?? {})
var envNames = map(env, e => e.key)
var secretKeyRef = { secretName: secret.?resource.?name, key: credentials.?secretKey }
var explicitEnv = map(env, e => e.value.?valueFrom == null && e.value.?value != null
  ? { name: e.key, value: e.value.value }
  : secret != null && e.value.?value == null && e.value.?valueFrom.?secretKeyRef == secretKeyRef
    ? { name: e.key, secretRef: 'credential' }
    : fail('Each environment variable requires a plain value or a matching connected secretKeyRef.'))
var defaultSecretName = toUpper('CONNECTION_${secret.?alias ?? ''}_${credentials.?secretKey ?? ''}')
var secretEnv = secret.?defaults == true && !contains(envNames, defaultSecretName)
  ? [{ name: defaultSecretName, secretRef: 'credential' }]
  : []
var diskEnv = disk.?defaults == true ? map(filter(items(disk.resource.properties), p =>
  contains(['sizeInGib', 'allowedAccessModes'], p.key) && p.value != null && !contains(envNames, toUpper('CONNECTION_${disk.alias}_${p.key}'))
), p => { name: toUpper('CONNECTION_${disk.alias}_${p.key}'), value: string(p.value) }) : []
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
var useSecret = !empty(filter(environmentVariables, e => e.?secretRef != null))
var identityId = credentials.?userAssignedIdentityId ?? ''
var validCredentials = !empty(identityId) && !empty(credentials.?keyVaultUrl ?? '') && !empty(credentials.?secretKey ?? '')

var volumes = items(props.?volumes ?? {})
var mounts = spec.?volumeMounts ?? []
var volume = volumes[?0]
var pv = volume.?value.?persistentVolume
var validVolume = (pv.?accessMode ?? 'ReadWriteMany') == 'ReadWriteMany' && volume.?value.?emptyDir == null && volume.?value.?secretName == null
var validMount = length(volumes) == 1 && length(mounts) == 1 && mounts[?0].?volumeName == volume.?key
var validBinding = (pv.?resourceId ?? '') =~ (disk.?resource.?id ?? '') && (storage.?acaEnvironmentId ?? '') =~ acaEnvironmentId && !empty(storage.?storageName ?? '')
var mount = disk == null && empty(volumes) && empty(mounts) ? null
  : validVolume && validMount && validBinding ? mounts[0]
  : fail('Connect and mount one matching ReadWriteMany volume bound to this ACA environment.')

resource app 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'ca-${context.azure.resourceNameHash}'
  location: acaLocation
  identity: useSecret ? {
    type: 'UserAssigned'
    userAssignedIdentities: { '${identityId}': {} }
  } : { type: 'None' }
  properties: {
    environmentId: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
      ? acaEnvironmentId
      : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: !empty(externalIngressContainerId) && externalIngressContainerId =~ context.resource.id
        allowInsecure: false
        transport: 'auto'
        targetPort: port >= 1 && port <= 65535 ? port : fail('The HTTP port must be between 1 and 65535.')
      }
      secrets: useSecret ? [
        {
          name: 'credential'
          keyVaultUrl: validCredentials ? credentials.keyVaultUrl : fail('The connected secret must provide the ACA Key Vault reference and identity.')
          identity: identityId
        }
      ] : []
    }
    template: {
      scale: { minReplicas: 1, maxReplicas: 1 }
      containers: [
        {
          name: toLower(workload.key)
          image: spec.image
          command: spec.?command
          args: spec.?args
          resources: allocation
          env: length(links) == length(secrets) + length(disks) + length(peers) && length(secrets) <= 1 && length(disks) <= 1
            ? length(union(names, [])) == length(names) ? environmentVariables : fail('Connection environment variable names collide.')
            : fail('ACA supports container peers, at most one secret and one persistent volume connection.')
          volumeMounts: mount != null ? [
            { volumeName: 'data', mountPath: mount.mountPath }
          ] : []
        }
      ]
      volumes: mount != null ? [
        { name: 'data', storageType: 'AzureFile', storageName: storage.storageName }
      ] : []
    }
  }
}

output result object = {
  resources: [app.id]
  values: {
    hosts: {
      '${workload.key}': app.properties.configuration.ingress.fqdn
    }
  }
}
