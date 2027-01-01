@export()
func validLabelCharacters(value string) bool =>
  empty(filter(range(0, length(value)), i => !contains('abcdefghijklmnopqrstuvwxyz0123456789-', substring(value, i, 1))))

@export()
func validDaprAppId(id string) bool =>
  length(id) >= 1 && length(id) <= 32 && contains('abcdefghijklmnopqrstuvwxyz', take(id, 1))
    ? validLabelCharacters(id) && !endsWith(id, '-') && !contains(id, '--')
    : false

func bindingId(binding object) string =>
  binding.?brokerId ?? binding.?storeId ?? binding.?bindingId ?? fail('Supply a platform-approved Dapr resource ID.')

func consumerInGroup(resourceId string, containerId string) bool =>
  !empty(last(split(containerId, '/'))) && containerId =~ '${first(split(toLower(resourceId), '/providers/'))}/providers/Radius.Compute/containers/${last(split(containerId, '/'))}'

@export()
func componentScopes(binding object) array =>
  empty(binding.consumers) || length(union(map(items(binding.consumers), entry => toLower(entry.value)), [])) != length(binding.consumers)
    ? fail('The platform must approve distinct Radius containers for the Dapr component.')
    : map(items(binding.consumers), consumer => validDaprAppId(consumer.key) && consumerInGroup(bindingId(binding), consumer.value)
        ? consumer.key
        : fail('Each approved Dapr app ID must be valid and name a Radius container in the component group.'))

@export()
func matchesScopes(requested array, approved array) bool =>
  !empty(requested) && length(requested) == length(approved) && length(intersection(requested, approved)) == length(approved)

// The state and configuration stores can share a Redis cache, identity, and consumers.
@export()
func redisBinding(binding object, resourceType string) object =>
  empty(binding) ? {}
  : endsWith(binding.storeId, '/providers/${resourceType}/${last(split(binding.storeId, '/'))}')
    ? union(binding, { isConfiguration: resourceType =~ 'Radius.Dapr/configurationStores' })
    : fail('The platform binding must identify a ${resourceType} resource.')

func prefix(binding object) string =>
  binding.?brokerId != null ? 'ps'
  : binding.?bindingId != null ? 'blob'
  : binding.?redisName == null ? 'ss'
  : binding.?isConfiguration == true ? 'cfg' : 'st'

@export()
func componentName(binding object, acaEnvironmentId string) string =>
  binding.?componentName == null
    ? '${prefix(binding)}-${uniqueString(toLower(acaEnvironmentId), toLower(binding.environmentId), toLower(binding.applicationId), toLower(bindingId(binding)))}'
    : validDaprAppId(binding.componentName) ? binding.componentName : fail('Invalid reserved Dapr component name.')

@export()
func approvedComponent(context object, binding object, environmentId string, componentType string) string =>
  context.resource.id !~ bindingId(binding) || (context.?application.?id ?? '') !~ binding.applicationId || context.environment.id !~ binding.environmentId || empty(binding.applicationId) || empty(binding.environmentId)
    ? fail('The component, Radius application and environment must match the platform binding.')
  : (context.resource.properties.?componentType ?? componentType) != componentType || (context.resource.properties.?version ?? 'v1') != 'v1'
    ? fail('Only platform-managed ${componentType} v1 is supported.')
  : !empty(context.resource.properties.?metadata ?? {}) || context.resource.properties.?auth != null || context.resource.properties.?actorStateStore != null || !empty(context.resource.properties.?recipe.?parameters ?? {})
    ? fail('The platform-managed component does not accept metadata, auth or recipe overrides.')
  : (context.resource.properties.?status.?computedValues.?componentName ?? componentName(binding, environmentId)) != componentName(binding, environmentId)
    ? fail('Do not rename a deployed Dapr component in place.')
  : componentName(binding, environmentId)

func deployedIdentity(binding object, props object, values object, environmentId string, scopes array) string =>
  (props.?application ?? '') !~ binding.applicationId || (props.?environment ?? '') !~ binding.environmentId
    ? fail('The component must belong to the approved Radius application and environment.')
  : (values.?acaEnvironmentId ?? '') !~ environmentId || (values.?userAssignedIdentityId ?? '') !~ resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', binding.identityName)
    ? fail('The component must match the approved ACA environment and identity.')
  : values.?vaultName != binding.?vaultName || values.?redisName != binding.?redisName || values.?namespaceName != binding.?namespaceName || values.?topicName != binding.?topicName || values.?topics != binding.?topics
    ? fail('The deployed component does not match the approved backing service.')
  : values.?accountName != binding.?accountName || values.?containerName != binding.?containerName || values.?decodeBase64 != binding.?decodeBase64
    ? fail('The deployed component does not match the approved backing service.')
  : props.?componentName != values.?componentName || values.?componentName != componentName(binding, environmentId)
    ? fail('Missing or mismatched Dapr component name.')
  : !matchesScopes(values.?scopes ?? [], scopes) || !matchesScopes(props.?scopes ?? [], scopes)
    ? fail('The declared and deployed Dapr scopes must match the approved consumers.')
  : values.userAssignedIdentityId

// Even without a connection, an app ID in the component's scopes must map to this exact Radius container.
@export()
func componentIdentities(binding object, links array, appId string, context object, environmentId string) array =>
  empty(links) && !contains(binding.?consumers ?? {}, appId) ? []
  : empty(appId) || !contains(map(items(binding.?consumers ?? {}), entry => entry.key), appId) || (binding.?consumers[?appId] ?? '') !~ context.resource.id
    ? fail('A Dapr component requires an enabled sidecar and a platform-approved app and container ID.')
  : length(links) != 1 || (links[?0].?resource.?id ?? '') !~ bindingId(binding)
    ? fail('Connect exactly one approved Dapr component of each scoped type.')
  : context.application.id !~ binding.applicationId || context.environment.id !~ binding.environmentId
    ? fail('The consumer must belong to the approved Radius application and environment.')
  : [deployedIdentity(binding, links[0].resource.properties, links[0].resource.properties.?status.?computedValues ?? {}, environmentId, componentScopes(binding))]
