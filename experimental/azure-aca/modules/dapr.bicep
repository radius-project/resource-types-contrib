@export()
func validLabelCharacters(value string) bool =>
  empty(filter(range(0, length(value)), i => !contains('abcdefghijklmnopqrstuvwxyz0123456789-', substring(value, i, 1))))

@export()
func validDaprAppId(id string) bool =>
  length(id) >= 1 && length(id) <= 32 && contains('abcdefghijklmnopqrstuvwxyz', take(id, 1))
    ? validLabelCharacters(id) && !endsWith(id, '-') && !contains(id, '--')
    : false

func consumerInGroup(storeId string, containerId string) bool =>
  !empty(last(split(containerId, '/'))) && containerId =~ '${first(split(toLower(storeId), '/providers/'))}/providers/Radius.Compute/containers/${last(split(containerId, '/'))}'

@export()
func storeScopes(binding object) array =>
  empty(binding.consumers) || length(union(map(items(binding.consumers), entry => toLower(entry.value)), [])) != length(binding.consumers)
    ? fail('The platform must approve distinct Radius containers for the Dapr store.')
    : map(items(binding.consumers), consumer => validDaprAppId(consumer.key) && consumerInGroup(binding.storeId, consumer.value)
        ? consumer.key
        : fail('Each approved Dapr app ID must be valid and name a Radius container in the store group.'))

@export()
func matchesScopes(requested array, approved array) bool =>
  !empty(requested) && length(requested) == length(approved) && length(intersection(requested, approved)) == length(approved)

@export()
func storeComponentName(binding object, acaEnvironmentId string) string =>
  '${binding.?redisName == null ? 'ss' : 'st'}-${uniqueString(toLower(acaEnvironmentId), toLower(binding.environmentId), toLower(binding.applicationId), toLower(binding.storeId))}'

@export()
func approvedComponent(context object, binding object, environmentId string, componentType string) string =>
  context.resource.id !~ binding.storeId || (context.?application.?id ?? '') !~ binding.applicationId || context.environment.id !~ binding.environmentId || empty(binding.applicationId) || empty(binding.environmentId)
    ? fail('The store, Radius application and environment must match the platform binding.')
  : (context.resource.properties.?componentType ?? componentType) != componentType || (context.resource.properties.?version ?? 'v1') != 'v1'
    ? fail('Only platform-managed ${componentType} v1 is supported.')
  : !empty(context.resource.properties.?metadata ?? {}) || context.resource.properties.?auth != null || context.resource.properties.?actorStateStore != null || !empty(context.resource.properties.?recipe.?parameters ?? {})
    ? fail('The platform-managed component does not accept metadata, auth or recipe overrides.')
  : storeComponentName(binding, environmentId)

func deployedIdentity(binding object, store object, values object, environmentId string, scopes array) string =>
  (store.?application ?? '') !~ binding.applicationId || (store.?environment ?? '') !~ binding.environmentId
    ? fail('The store must belong to the approved Radius application and environment.')
  : (values.?acaEnvironmentId ?? '') !~ environmentId || (values.?userAssignedIdentityId ?? '') !~ resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', binding.identityName)
    ? fail('The store must match the ACA environment, identity and vault or Redis instance.')
  : values.?vaultName != binding.?vaultName || values.?redisName != binding.?redisName
    ? fail('The deployed store does not match the approved backing service.')
  : store.?componentName != values.?componentName || values.?componentName != storeComponentName(binding, environmentId)
    ? fail('Missing or mismatched Dapr component name.')
  : !matchesScopes(values.?scopes ?? [], scopes) || !matchesScopes(store.?scopes ?? [], scopes)
    ? fail('The declared and deployed Dapr scopes must match the approved consumers.')
  : values.userAssignedIdentityId

// An app ID in a component's scopes must be pinned to this exact Radius consumer, even without a connection.
@export()
func storeIdentities(binding object, stores array, appId string, context object, environmentId string) array =>
  empty(stores) && !contains(binding.?consumers ?? {}, appId) ? []
  : empty(appId) || !contains(map(items(binding.?consumers ?? {}), entry => entry.key), appId) || (binding.?consumers[?appId] ?? '') !~ context.resource.id
    ? fail('A Dapr store requires an enabled sidecar and a platform-approved app and container ID.')
  : length(stores) != 1 || (stores[?0].?resource.?id ?? '') !~ binding.storeId
    ? fail('Connect exactly one approved Dapr store of each scoped type.')
  : context.application.id !~ binding.applicationId || context.environment.id !~ binding.environmentId
    ? fail('The consumer must belong to the approved Radius application and environment.')
  : [deployedIdentity(binding, stores[0].resource.properties, stores[0].resource.properties.?status.?computedValues ?? {}, environmentId, storeScopes(binding))]
