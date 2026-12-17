import { componentName } from './modules/dapr.bicep'
import { TcpBinding, validTcpBinding } from './modules/ingress.bicep'
extension radius

@description('OCI registry and repository prefix for the published modules. Omit br: and the trailing slash.')
param recipeRepository string

@description('Tag shared by all published modules you enable.')
param recipeTag string

@description('Full ARM ID of an existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Azure region of the Container Apps environment.')
param acaLocation string

@description('Allow HTTP routes in the environment to expose selected internal apps without changing app ingress.')
param allowHttpRoutes bool = false

@description('Full Radius container ID to expose directly. Use only for a standalone workload without routes.')
param externalIngressContainerId string = ''

@description('Opt-in internal TCP targets and port remaps. Requires a Radius runtime with conditional delegation.')
param tcpIngress TcpBinding[] = []

@description('Optional ACR login server for workload images, without a scheme or repository path.')
param acrLoginServer string = ''

@description('Full ARM ID of an existing user-assigned identity with pull access to the workload registry.')
param acrPullIdentityId string = ''

@description('Confirm exclusive ownership of this full ACA environment ID before reserving literal Dapr component names.')
param reservedDaprEnvironmentId string = ''

@sealed()
type StoreBinding = {
  environmentId: string
  applicationId: string
  storeId: string
  consumers: { *: string }
  vaultName: string
  identityName: string
  componentName: string?
}

@description('Optional platform binding for one Dapr secret store. Map each Dapr app ID to its approved Radius container ID.')
param daprStore StoreBinding?

@sealed()
type RedisBinding = {
  environmentId: string
  applicationId: string
  storeId: string
  consumers: { *: string }
  redisName: string
  identityName: string
}

@description('Optional state store binding. Specify an existing Azure Managed Redis instance and the approved consumers.')
param daprStateStore RedisBinding?

@description('Optional read-only configuration store binding. Specify an existing Azure Managed Redis instance and the approved consumers.')
param daprConfigurationStore RedisBinding?

@sealed()
type TopicAccess = {
  publishers: string[]
  subscribers: string[]
}

@sealed()
type BrokerBinding = {
  environmentId: string
  applicationId: string
  brokerId: string
  consumers: { *: string }
  namespaceName: string
  topicName: string?
  topics: { *: TopicAccess }?
  identityName: string
  componentName: string?
}

@description('Optional Service Bus binding. Use either topicName or a map of existing topics to publishers and subscribers.')
param daprPubSub BrokerBinding?

@sealed()
type BlobBinding = {
  environmentId: string
  applicationId: string
  bindingId: string
  consumers: { *: string }
  accountName: string
  containerName: string
  identityName: string
  decodeBase64: bool
  componentName: string?
}

@description('Optional platform bindings to existing private Blob containers, one per Radius binding ID.')
param daprBlobBindings BlobBinding[] = []

var components = concat(
  daprBlobBindings,
  daprStore == null ? [] : [daprStore],
  daprPubSub == null ? [] : [daprPubSub],
  daprStateStore == null ? [] : [daprStateStore],
  daprConfigurationStore == null ? [] : [union(daprConfigurationStore!, { isConfiguration: true })]
)
var names = map(components, entry => componentName(entry, acaEnvironmentId))
var blobIds = map(daprBlobBindings, entry => toLower(entry.bindingId))
var literalNames = !empty(filter(components, entry => entry.?componentName != null))
var tcpTargetIds = map(tcpIngress, binding => toLower(binding.containerId))
// Keep the released registration shape when TCP is off. The opt-in fields require the matching Core build.
var containerDelegation object = empty(tcpIngress) ? {} : { acceptsDelegationFrom: ['Radius.Compute/routes'] }
var routeDelegation object = empty(tcpIngress) ? {} : {
  delegateWhen: { property: 'kind', equals: 'TCP', delegatesTo: 'Radius.Compute/containers' }
}
var packName = literalNames && (reservedDaprEnvironmentId !~ acaEnvironmentId || empty(acaEnvironmentId) || allowHttpRoutes || !empty(externalIngressContainerId) || !empty(tcpIngress))
  ? fail('Explicit Dapr names require a reserved private ACA environment without routes or external ingress.')
  : length(union(tcpTargetIds, [])) != length(tcpTargetIds) || contains(tcpTargetIds, toLower(externalIngressContainerId)) || !empty(filter(tcpIngress, binding => !validTcpBinding(binding)))
    ? fail('TCP targets must be distinct, internal and scoped by full Radius IDs. Use unique non-reserved ports separate from the HTTP primary.')
  : length(union(names, [])) != length(names) || length(union(blobIds, [])) != length(blobIds)
    ? fail('Dapr component names and Blob binding IDs must be distinct.')
    : 'azure-aca'

resource pack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: packName
  properties: {
    recipes: {
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: '${recipeRepository}/containers:${recipeTag}'
        ...containerDelegation
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          acaLocation: acaLocation
          ...(!empty(tcpIngress) ? { tcpIngress: tcpIngress } : {})
          ...(daprStore != null ? { daprStore: daprStore } : {})
          ...(daprStateStore != null ? { daprStateStore: daprStateStore } : {})
          ...(daprConfigurationStore != null ? { daprConfigurationStore: daprConfigurationStore } : {})
          ...(daprPubSub != null ? { daprPubSub: daprPubSub } : {})
          ...(!empty(daprBlobBindings) ? { daprBlobBindings: daprBlobBindings } : {})
          acrLoginServer: empty(acrLoginServer) == empty(acrPullIdentityId)
            ? acrLoginServer
            : fail('Supply acrLoginServer and acrPullIdentityId together.')
          acrPullIdentityId: acrPullIdentityId
          externalIngressContainerId: allowHttpRoutes && !empty(externalIngressContainerId)
            ? fail('Choose HTTP routes or direct ingress, not both.')
            : externalIngressContainerId
        }
      }
      'Radius.Compute/routes': {
        kind: 'bicep'
        source: '${recipeRepository}/routes:${recipeTag}'
        ...routeDelegation
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          allowHttpRoutes: allowHttpRoutes
          ...(!empty(tcpIngress) ? { tcpIngress: tcpIngress } : {})
        }
      }
      'Radius.Security/secrets': {
        kind: 'bicep'
        source: '${recipeRepository}/secrets:${recipeTag}'
        parameters: {
          acaLocation: acaLocation
        }
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'bicep'
        source: '${recipeRepository}/persistentvolumes:${recipeTag}'
        parameters: {
          acaEnvironmentId: acaEnvironmentId
          acaLocation: acaLocation
        }
      }
      ...(daprStore != null ? {
        'Radius.Dapr/secretStores': {
          kind: 'bicep'
          source: '${recipeRepository}/secretstores:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprStore: daprStore
          }
        }
      } : {})
      ...(daprStateStore != null ? {
        'Radius.Dapr/stateStores': {
          kind: 'bicep'
          source: '${recipeRepository}/statestores:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprStateStore: daprStateStore
          }
        }
      } : {})
      ...(daprConfigurationStore != null ? {
        'Radius.Dapr/configurationStores': {
          kind: 'bicep'
          source: '${recipeRepository}/statestores:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprConfigurationStore: daprConfigurationStore
          }
        }
      } : {})
      ...(daprPubSub != null ? {
        'Radius.Dapr/pubSubBrokers': {
          kind: 'bicep'
          source: '${recipeRepository}/pubsubbrokers:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprPubSub: daprPubSub
          }
        }
      } : {})
      ...(!empty(daprBlobBindings) ? {
        'Radius.Dapr/blobBindings': {
          kind: 'bicep'
          source: '${recipeRepository}/blobbindings:${recipeTag}'
          parameters: {
            acaEnvironmentId: acaEnvironmentId
            daprBlobBindings: daprBlobBindings
          }
        }
      } : {})
    }
  }
}
