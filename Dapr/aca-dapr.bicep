@export()
func validAppId(value string) bool =>
  length(value) >= 1 && length(value) <= 32 && contains('abcdefghijklmnopqrstuvwxyz', take(value, 1))
    ? !endsWith(value, '-') && !contains(value, '--') && empty(filter(range(0, length(value)), i => !contains('abcdefghijklmnopqrstuvwxyz0123456789-', substring(value, i, 1))))
    : false

@export()
func azureResource(id string, resourceType string) object =>
  checkedAzureResource(id, resourceType, split(id, '/'))

func checkedAzureResource(id string, resourceType string, parts array) object =>
  length(parts) == 9 && !empty(parts[2]) && !empty(parts[4]) && !empty(parts[8]) && id =~ '/subscriptions/${parts[2]}/resourceGroups/${parts[4]}/providers/${resourceType}/${parts[8]}'
    ? { subscription: parts[2], group: parts[4], name: parts[8] }
    : fail('Supply the full ARM ID of an existing ${resourceType} resource.')

func identityId(binding object) string =>
  identityArmId(checkedAzureResource(binding.?identityId ?? '', 'Microsoft.ManagedIdentity/userAssignedIdentities', split(binding.?identityId ?? '', '/')))

func identityArmId(identity object) string =>
  '/subscriptions/${identity.subscription}/resourceGroups/${identity.group}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/${identity.name}'

func radiusContainerInGroup(id string, componentId string) bool =>
  !empty(last(split(id, '/'))) && id =~ '${first(split(toLower(componentId), '/providers/'))}/providers/Radius.Compute/containers/${last(split(id, '/'))}'

func consumerScopes(binding object, consumers array) array =>
  empty(consumers) || length(union(map(consumers, item => toLower(item.value)), [])) != length(consumers) || !empty(filter(consumers, item => !validAppId(item.key) || !radiusContainerInGroup(item.value, binding.resourceId)))
    ? fail('The Dapr binding must approve distinct Radius containers in the component resource group and valid Dapr app IDs.')
    : map(consumers, item => item.key)

func belongsTo(context object, binding object) bool =>
  !empty(binding.?applicationId ?? '') && !empty(binding.?environmentId ?? '') && (context.?application.?id ?? '') =~ binding.applicationId && (context.environment.?id ?? '') =~ binding.environmentId

func componentName(binding object, environmentId string) string =>
  'dapr-${uniqueString(toLower(environmentId), toLower(binding.environmentId), toLower(binding.applicationId), toLower(binding.resourceId))}'

@export()
func checkedComponent(context object, binding object, environmentId string, componentType string) object =>
  empty(binding)
    ? fail('The platform must configure an ACA Dapr binding in the Recipe Pack.')
    : !belongsTo(context, binding) || context.resource.id !~ (binding.?resourceId ?? '')
      ? fail('The Dapr binding must match the Radius resource, application and environment.')
      : checkedProperties(context.resource.properties, binding, environmentId, componentType)

func checkedProperties(props object, binding object, environmentId string, componentType string) object =>
  !empty(props.?recipe.?parameters ?? {})
    ? fail('The resource cannot override ACA Dapr Recipe Pack parameters.')
    : (props.?componentType ?? componentType) != componentType || (props.?version ?? 'v1') != 'v1'
      ? fail('The ACA Dapr Recipe supports only ${componentType} v1.')
      : !empty(props.?metadata ?? {}) || props.?auth != null || props.?actorStateStore != null
        ? fail('The ACA Dapr Recipe does not support metadata, auth or actorStateStore overrides.')
        : checkedScopes(props.?scopes ?? [], consumerScopes(binding, items(binding.?consumers ?? {})), componentName(binding, environmentId))

func checkedScopes(requested array, approved array, name string) object =>
  length(requested) != length(approved) || length(intersection(requested, approved)) != length(approved)
    ? fail('Declare nonempty Dapr scopes matching the distinct app IDs approved in the Recipe Pack.')
    : { name: name, scopes: approved }

@export()
func componentIdentity(context object, binding object, links array, environmentId string, appId string) array =>
  checkedIdentity(context, binding, links, environmentId, appId, binding.?consumers[?appId] ?? '')

func checkedIdentity(context object, binding object, links array, environmentId string, appId string, consumerId string) array =>
  empty(links) && empty(consumerId)
    ? []
    : empty(appId) || consumerId !~ context.resource.id || !belongsTo(context, binding)
      ? fail('A Dapr component requires an enabled sidecar and a platform-approved app ID and Radius container.')
      : length(links) != 1 || links[0].source !~ binding.resourceId
        ? fail('Connect exactly one platform-approved Dapr component of each type.')
        : (links[0].resource.properties.?status.?computedValues.?componentName ?? '') != componentName(binding, environmentId)
          ? fail('The connected Dapr component is missing or belongs to a different ACA environment.')
          : [identityId(binding)]
