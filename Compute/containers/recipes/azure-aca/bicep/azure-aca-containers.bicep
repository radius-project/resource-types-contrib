// Azure Container Apps Recipe for Radius.Compute/containers.
// One Radius containers resource becomes one Container App. Its containers run
// together in every replica, and at most one HTTP port gets internal ingress.
// Exposure to clients outside the environment goes through Radius.Compute/routes.

import { componentIdentity, validAppId } from '../../../../../Dapr/aca-dapr.bicep'

@description('Radius containers context and resolved connections.')
@secure()
param context object

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment. Leave empty to use the region of the Azure provider resource group.')
param acaLocation string = ''

@description('Login server of the Azure Container Registry for private images, without a scheme or path. Set together with acrPullIdentityId.')
param acrLoginServer string = ''

@description('Full ARM ID of the user-assigned managed identity with pull access to acrLoginServer.')
param acrPullIdentityId string = ''

@description('Platform-approved Dapr state store binding.')
param daprStateStore object = {}

@description('Platform-approved Dapr configuration store binding.')
param daprConfigurationStore object = {}

@description('Platform-approved Dapr secret store binding.')
param daprVault object = {}

@description('Platform-approved Dapr pub/sub binding.')
param daprPubSub object = {}

var props = context.resource.properties
var appName = 'ca-${context.azure.resourceNameHash}'

// items() sorts by key, so container order doesn't depend on JSON property order.
var declared = items(props.containers)
var containerNames = map(declared, item => toLower(item.key))
var workloads = filter(declared, item => item.value.?initContainer != true)
var invalidInit = filter(declared, item => item.value.?initContainer == true && (!empty(item.value.?ports ?? {}) || item.value.?readinessProbe != null || item.value.?livenessProbe != null))

func containerUnsupported(name string, spec object) array => map(filter([
  { field: 'workingDir', set: spec.?workingDir != null }
  { field: 'resources.limits', set: spec.?resources.?limits != null }
], f => f.set), f => 'containers.${name}.${f.field}')

var unsupported = concat(map(filter([
  { field: 'restartPolicy other than Always', set: (props.?restartPolicy ?? 'Always') != 'Always' }
  { field: 'extensions other than daprSidecar', set: !empty(filter(items(props.?extensions ?? {}), e => e.key != 'daprSidecar')) }
  { field: 'platformOptions', set: !empty(props.?platformOptions ?? {}) }
], f => f.set), f => f.field), flatten(map(declared, item => containerUnsupported(item.key, item.value))))

// Radius applies a resource's recipe.parameters on top of the Recipe Pack's
// parameters, so an app could otherwise replace the platform's settings.
// Every parameter this Recipe takes from the pack belongs in this list.
var packParameters = ['acaenvironmentid', 'acalocation', 'acrloginserver', 'acrpullidentityid', 'daprstatestore', 'daprconfigurationstore', 'daprvault', 'daprpubsub']
var overrides = filter(map(items(props.?recipe.?parameters ?? {}), p => p.key), key => contains(packParameters, toLower(key)))

var checkedName = !empty(overrides)
  ? fail('The resource cannot override Recipe Pack parameters: ${join(overrides, ', ')}. A platform engineer sets them in the Recipe Pack.')
  : !empty(unsupported)
  ? fail('The Azure Container Apps Recipe does not support: ${join(unsupported, ', ')}.')
  : empty(declared) || length(union(containerNames, [])) != length(declared)
    ? fail('Declare at least one container. Container names must be unique without regard to case.')
    : empty(workloads) ? fail('Azure Container Apps requires at least one container without initContainer: true.')
    : !empty(invalidInit) ? fail('Init container ${invalidInit[0].key} cannot declare ports or probes.')
    : appName

// ACA ingress has one target port, so the single declared port is the HTTP listener.
var ports = flatten(map(workloads, item => map(items(item.value.?ports ?? {}), port => {
  containerName: item.key
  targetPort: port.value.containerPort
  protocol: port.value.?protocol ?? 'TCP'
})))
var listener = length(ports) > 1
  ? fail('Azure Container Apps supports one HTTP port per containers resource. Declare at most one port, or no ports for a headless app.')
  : !empty(ports) && (ports[0].protocol != 'TCP' || ports[0].targetPort < 1 || ports[0].targetPort > 65535)
    ? fail('The port must use TCP and be between 1 and 65535.')
    : ports[?0]

var sidecar = props.?extensions.?daprSidecar
var daprAppId = sidecar.?appId ?? appName
var daprAppPort = sidecar.?appPort ?? listener.?targetPort
var dapr = sidecar == null ? { enabled: false }
  : !empty(filter(items(sidecar), setting => !contains(['appId', 'appPort'], setting.key)))
    ? fail('ACA daprSidecar supports only appId and appPort.')
    : !validAppId(daprAppId)
      ? fail('Dapr appId must be 1-32 lowercase letters, digits or single hyphens, starting with a letter and ending with a letter or digit.')
      : contains([3500, 50001], daprAppPort ?? 0) || contains([3500, 50001], listener.?targetPort ?? 0)
        ? fail('Dapr reserves ports 3500 and 50001. Choose other ingress and app ports.')
        : daprAppPort != null && (daprAppPort < 1 || daprAppPort > 65535)
          ? fail('Dapr appPort must be between 1 and 65535.')
          : {
              enabled: true
              appId: daprAppId
              ...(daprAppPort == null ? {} : { appPort: daprAppPort, appProtocol: 'http' })
            }

func resourceTarget(target object) object =>
  (target.?averageUtilization ?? 0) >= 1 && (target.?averageUtilization ?? 0) <= 100
    ? { type: 'Utilization', value: string(target.averageUtilization) }
    : (target.?averageValue ?? 0) > 0
      ? { type: 'AverageValue', value: string(target.averageValue) }
      : fail('CPU and memory scaling require averageUtilization from 1 to 100 or a positive averageValue.')

func scaleRule(metric object) object =>
  length(items(metric.?target ?? {})) != 1
    ? fail('Specify exactly one scaling target per metric.')
    : contains(['cpu', 'memory'], metric.kind) && metric.?customMetric == null
      ? { name: metric.kind, custom: { type: metric.kind, metadata: resourceTarget(metric.target) } }
      : metric.kind == 'custom' && metric.?customMetric == 'httpConcurrency' && (metric.target.?averageValue ?? 0) > 0
        ? { name: 'http', http: { metadata: { concurrentRequests: string(metric.target.averageValue) } } }
        : fail('Use cpu, memory, or custom httpConcurrency with a positive averageValue.')

var autoscaling = props.?autoScaling
var replicas = props.?replicas ?? 1
var ceiling = autoscaling == null ? replicas : (autoscaling.?maxReplicas ?? 10)
var rules = map(autoscaling.?metrics ?? [], metric => scaleRule(metric))
var ruleNames = map(rules, rule => rule.name)
var hasHttpRule = contains(ruleNames, 'http')
var scale = replicas < 0 || ceiling < 1 || ceiling > 1000 || replicas > ceiling
  ? fail('Azure Container Apps requires 0 <= replicas <= maxReplicas, with maxReplicas between 1 and 1000. Scale to zero requires HTTP concurrency autoscaling.')
  : autoscaling == null
    ? { minReplicas: replicas, maxReplicas: replicas }
    : empty(rules) || length(union(ruleNames, [])) != length(rules)
      ? fail('Specify at least one scaling metric and at most one rule per metric.')
      : hasHttpRule && listener == null
        ? fail('HTTP concurrency autoscaling requires an HTTP listener.')
        : replicas == 0 && (length(rules) != 1 || !hasHttpRule)
          ? fail('replicas: 0 requires HTTP concurrency autoscaling as the only rule. CPU and memory need at least one replica.')
          : { minReplicas: replicas, maxReplicas: ceiling, rules: rules }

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

// Workloads run together, but init containers run one at a time before them.
var totalMiB = reduce(workloads, 0, (total, item) => total + (requests(item.value).?memoryInMib ?? 0))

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
// redacted to null. Secret-backed names take precedence over plain values.
func keepTopLevel(p object, hidden array) bool => p.value != null && !contains(hidden, toUpper(p.key)) && !contains(['recipe', 'secrets', 'status', 'provisioningState', 'awsIamPolicy', 'properties', 'secretName'], p.key)

func keepNested(p object, hidden array) bool => p.value != null && !contains(hidden, toUpper(p.key)) && !contains(['recipe', 'secrets', 'status', 'provisioningState', 'awsIamPolicy', 'secretName'], p.key)

func upperKeys(values object) array => map(items(values), n => toUpper(n.key))

func resourceEnv(alias string, resource object, secretKeys array) array => concat(
  plainEnv(alias, filter(items(resource), p => keepTopLevel(p, concat(upperKeys(resource.?properties ?? {}), secretKeys)))),
  plainEnv(alias, filter(items(resource.?properties ?? {}), p => keepNested(p, secretKeys)))
)

func isSecret(link object) bool =>
  (link.resource.?type ?? '') =~ 'Radius.Security/secrets' || contains(toLower(link.source), '/radius.security/secrets/')

func daprLinks(links array, resourceType string) array =>
  filter(links, link => (link.resource.?type ?? '') =~ 'Radius.Dapr/${resourceType}')

var enabledAppId = sidecar == null ? '' : daprAppId
var daprIdentities = union(
  componentIdentity(context, daprStateStore, daprLinks(links, 'stateStores'), acaEnvironmentId, enabledAppId),
  componentIdentity(context, daprConfigurationStore, daprLinks(links, 'configurationStores'), acaEnvironmentId, enabledAppId),
  componentIdentity(context, daprVault, daprLinks(links, 'secretStores'), acaEnvironmentId, enabledAppId),
  componentIdentity(context, daprPubSub, daprLinks(links, 'pubSubBrokers'), acaEnvironmentId, enabledAppId)
)

var connectedSecrets = union(map(filter(links, link => isSecret(link)), link => {
  id: toLower(link.source)
  name: last(split(toLower(link.source), '/'))
  outputs: link.resource.?properties.?status.?computedValues ?? {}
}), [])

func lookupSecret(secrets array, id string, name string) object =>
  oneSecret(filter(secrets, secret => empty(id) ? secret.name == toLower(name) : secret.id == toLower(id)), empty(id) ? name : id)

func oneSecret(matches array, source string) object =>
  length(matches) == 1 ? matches[0] : fail('Connect exactly one Key Vault-backed Radius secret matching ${source}.')

func secretUrls(secret object) object =>
  !empty(secret.outputs.?keyVaultUrls ?? {}) ? secret.outputs.keyVaultUrls
    : fail('Connected Radius secret ${secret.name} does not provide ACA Key Vault URLs.')

func secretRef(secret object, key string) string =>
  contains(map(items(secretUrls(secret)), entry => entry.key), key)
    ? 's-${uniqueString(secret.id, key)}'
    : fail('Connected Radius secret ${secret.name} does not have key ${key}.')

func allSecretRefs(secret object) array =>
  map(items(secretUrls(secret)), entry => { key: entry.key, ref: secretRef(secret, entry.key) })

func secretEnv(alias string, refs array) array =>
  map(refs, entry => { name: toUpper('CONNECTION_${alias}_${entry.key}'), secretRef: entry.ref })

// Radius gives the consumer source IDs and keys, not producer secret values.
func producerRefs(link object, secrets array) array =>
  !empty(link.resource.?secrets ?? {})
    ? map(items(link.resource.secrets), entry => {
        key: entry.key
        ref: secretRef(lookupSecret(secrets, entry.value.source, ''), entry.value.key)
      })
    : namedProducerRefs(link, secrets, link.resource.?secretName ?? link.resource.?properties.?secretName ?? link.resource.?properties.?secrets.?secretName ?? '')

func namedProducerRefs(link object, secrets array, name string) array =>
  empty(name) ? [] : allSecretRefs(lookupSecret(secrets, '${split(toLower(link.source), '/providers/')[0]}/providers/radius.security/secrets/${toLower(name)}', ''))

func producerEnv(link object, refs array) array => concat(
  resourceEnv(link.alias, link.resource, map(refs, entry => toUpper(entry.key))),
  secretEnv(link.alias, refs)
)

func connectionEnv(link object, secrets array) array =>
  (link.resource.?type ?? '') =~ 'Radius.Compute/containers'
    ? [{ name: toUpper('CONNECTION_${link.alias}_HOSTS'), value: string(peerHosts(link.resource.properties)) }]
    : isSecret(link)
      ? secretEnv(link.alias, allSecretRefs(lookupSecret(secrets, link.source, '')))
      : contains(['radius.dapr/statestores', 'radius.dapr/configurationstores', 'radius.dapr/secretstores', 'radius.dapr/pubsubbrokers'], toLower(link.resource.?type ?? ''))
        ? [{
            name: toUpper('CONNECTION_${link.alias}_COMPONENTNAME')
            value: link.resource.properties.?status.?computedValues.?componentName ?? fail('The connected ACA Dapr component has no computed name.')
          }]
        : producerEnv(link, producerRefs(link, secrets))

var generatedEnv = flatten(map(filter(links, link => link.enabled), link => connectionEnv(link, connectedSecrets)))
var checkedGeneratedEnv = length(union(map(generatedEnv, e => e.name), [])) == length(generatedEnv)
  ? generatedEnv
  : fail('Connection environment variable names collide after uppercasing. Rename a connection or set disableDefaultEnvVars on one of them.')

// Explicit environment variables take precedence over generated connection variables.
func environment(env array, generated array, secrets array) array => concat(
  map(env, e => e.value.?valueFrom == null && e.value.?value != null
    ? { name: e.key, value: e.value.value }
    : e.value.?value == null && !empty(e.value.?valueFrom.?secretKeyRef.?secretName ?? '') && !empty(e.value.?valueFrom.?secretKeyRef.?key ?? '')
      ? { name: e.key, secretRef: secretRef(lookupSecret(secrets, '', e.value.valueFrom.secretKeyRef.secretName), e.value.valueFrom.secretKeyRef.key) }
      : fail('Environment variable ${e.key}: specify a literal value or a secretKeyRef with secretName and key.')),
  filter(generated, g => !contains(map(env, e => e.key), g.name))
)

func storageBinding(volume object, connections array, environmentId string) string =>
  oneStorage(filter(connections, link => link.source =~ (volume.?resourceId ?? '') && (link.resource.?type ?? '') =~ 'Radius.Compute/persistentVolumes'), environmentId)

func oneStorage(links array, environmentId string) string =>
  length(links) == 1
    ? checkedStorage(links[0].resource.properties.?status.?computedValues ?? {}, environmentId)
    : fail('Connect exactly one persistent volume matching the declared resourceId.')

func checkedStorage(outputs object, environmentId string) string =>
  (outputs.?acaEnvironmentId ?? '') =~ environmentId && !empty(outputs.?storageName ?? '')
    ? outputs.storageName
    : fail('The connected persistent volume must provide an Azure Files binding for this ACA environment.')

func filePath(key string) string =>
  empty(key) || contains(['.', '..'], key) || contains(key, '/') || contains(key, '\\')
    ? fail('Secret volume keys must be flat file names.')
    : key

func appVolume(volume object, connections array, environmentId string, secrets array) object =>
  volume.?emptyDir != null || (volume.?persistentVolume == null) == (volume.?secretName == null)
    ? fail('Volumes must declare either a persistentVolume or a secretName. ACA does not support emptyDir in this Recipe.')
    : volume.?persistentVolume != null
      ? (volume.persistentVolume.?accessMode ?? 'ReadWriteOnce') == 'ReadWriteMany'
        ? { storageType: 'AzureFile', storageName: storageBinding(volume.persistentVolume, connections, environmentId) }
        : fail('ACA persistent volume mounts require accessMode ReadWriteMany.')
      : {
          storageType: 'Secret'
          secrets: map(allSecretRefs(lookupSecret(secrets, '', volume.secretName)), entry => {
            secretRef: entry.ref
            path: filePath(entry.key)
          })
        }

func mountPath(path string, paths array) string =>
  absolutePath(path) && length(filter(paths, other => other == path || startsWith(other, '${path}/'))) == 1
    ? path
    : fail('Mount path ${path} must be absolute, non-root, and must not overlap another mount path.')

func absolutePath(path string) bool =>
  startsWith(path, '/') && !endsWith(path, '/') && !contains(path, '//') && !contains(split(path, '/'), '.') && !contains(split(path, '/'), '..')

func volumeName(key string) string => 'v-${uniqueString(key)}'

func containerMounts(mounts array, declaredVolumes array) array => map(mounts, mount => {
  volumeName: contains(declaredVolumes, mount.volumeName)
    ? volumeName(mount.volumeName)
    : fail('Mount refers to undeclared volume ${mount.volumeName}.')
  mountPath: mountPath(mount.mountPath, map(mounts, entry => entry.mountPath))
})

var volumes = items(props.?volumes ?? {})
var volumeKeys = map(volumes, volume => volume.key)
var mountedKeys = flatten(map(declared, item => map(item.value.?volumeMounts ?? [], mount => mount.volumeName)))
var appVolumes = map(volumes, volume => !contains(mountedKeys, volume.key)
  ? fail('Volume ${volume.key} must be mounted by a container.')
  : { name: volumeName(volume.key), ...appVolume(volume.value, links, acaEnvironmentId, connectedSecrets) })

var specs = map(declared, item => {
  init: item.value.?initContainer == true
  healthProbes: item.value.?initContainer == true ? [] : probes(item.value)
  spec: {
    name: toLower(item.key)
    image: item.value.image
    command: item.value.?command
    args: item.value.?args
    resources: allocation(decimalCpu(split(requests(item.value).?cpu ?? '', '.')), requests(item.value).?memoryInMib ?? 0)
    env: environment(items(item.value.?env ?? {}), checkedGeneratedEnv, connectedSecrets)
    volumeMounts: containerMounts(item.value.?volumeMounts ?? [], volumeKeys)
  }
})
var containers = map(filter(specs, item => !item.init), item => {
  ...item.spec
  probes: item.healthProbes
})
var initContainers = map(filter(specs, item => item.init), item => item.spec)

var usedRefs = concat(
  flatten(map(specs, item => map(item.spec.env, env => env.?secretRef ?? ''))),
  flatten(map(appVolumes, volume => map(volume.?secrets ?? [], entry => entry.secretRef)))
)

func versionlessUrl(url string) string =>
  startsWith(url, 'https://') && length(split(url, '/')) == 5 && split(url, '/')[3] == 'secrets' && !empty(split(url, '/')[2]) && !empty(last(split(url, '/'))) && !contains(url, '?') && !contains(url, '#')
    ? url
    : fail('ACA secrets require versionless HTTPS Key Vault URLs.')

func isUserAssignedIdentity(id string, parts array) bool =>
  length(parts) != 9 ? false
    : !empty(parts[2]) && !empty(parts[4]) && !empty(parts[8]) && id =~ '/subscriptions/${parts[2]}/resourceGroups/${parts[4]}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/${parts[8]}'

func readerIdentity(id string) string =>
  isUserAssignedIdentity(id, split(id, '/')) ? id : fail('ACA Key Vault references require a user-assigned managed identity.')

func keyVaultReferences(secret object, refs array) array => map(
  filter(items(secret.outputs.?keyVaultUrls ?? {}), entry => contains(refs, 's-${uniqueString(secret.id, entry.key)}')),
  entry => {
    name: 's-${uniqueString(secret.id, entry.key)}'
    keyVaultUrl: versionlessUrl(entry.value)
    identity: readerIdentity(secret.outputs.?userAssignedIdentityId ?? '')
  }
)

var appSecrets = flatten(map(connectedSecrets, secret => keyVaultReferences(secret, usedRefs)))
var vaultIdentities = union(map(appSecrets, entry => entry.identity), [])

func validAcrServer(server string, label string) bool =>
  server == '${label}.azurecr.io' && length(label) >= 5 && length(label) <= 63 && !startsWith(label, '-') && !endsWith(label, '-')
    ? empty(filter(range(0, length(label)), i => !contains('abcdefghijklmnopqrstuvwxyz0123456789-', substring(label, i, 1))))
    : false

var registry = toLower(acrLoginServer)
var useRegistry = empty(registry) && empty(acrPullIdentityId) ? false
  : !validAcrServer(registry, first(split(registry, '.'))) || !isUserAssignedIdentity(acrPullIdentityId, split(acrPullIdentityId, '/'))
    ? fail('Set acrLoginServer to an ACR login server (<registry>.azurecr.io) and acrPullIdentityId to its full user-assigned managed identity ARM ID together.')
    : !empty(filter(declared, item => contains(item.value.image, '/') && first(split(item.value.image, '/')) =~ registry))
var connectedIdentities = reduce(daprIdentities, vaultIdentities, (ids, id) =>
  empty(filter(ids, existing => existing =~ id)) ? concat(ids, [id]) : ids)
var pullIdentity = filter(connectedIdentities, id => id =~ acrPullIdentityId)[?0] ?? acrPullIdentityId
var identities = union(connectedIdentities, useRegistry ? [pullIdentity] : [])

resource app 'Microsoft.App/containerApps@2025-01-01' = {
  name: checkedName
  location: empty(acaLocation) ? resourceGroup().location : acaLocation
  identity: empty(identities) ? { type: 'None' } : {
    type: 'UserAssigned'
    userAssignedIdentities: toObject(identities, id => id, id => {})
  }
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
      dapr: dapr
      registries: useRegistry ? [{ server: registry, identity: pullIdentity }] : []
      secrets: length(union(map(appSecrets, entry => entry.name), [])) == length(appSecrets)
        ? appSecrets
        : fail('ACA secret references collide.')
      identitySettings: map(identities, id => {
        identity: id
        lifecycle: empty(filter(daprIdentities, daprIdentity => id =~ daprIdentity)) ? 'None' : 'Main'
      })
      ingress: listener == null ? null : {
        external: false
        allowInsecure: false
        transport: 'auto'
        targetPort: listener!.targetPort
      }
    }
    template: {
      scale: scale
      volumes: length(union(map(appVolumes, volume => volume.name), [])) == length(appVolumes)
        ? appVolumes
        : fail('ACA volume names collide.')
      containers: totalMiB <= 4096
        ? containers
        : fail('The workload containers together must not request more than 2 CPU and 4096 MiB per replica.')
      initContainers: initContainers
    }
  }
}

output result object = {
  resources: [app.id]
  values: {
    hosts: listener == null ? {} : { '${listener!.containerName}': app.properties.configuration.ingress.fqdn }
  }
}
