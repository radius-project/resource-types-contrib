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
  'ss-${uniqueString(toLower(acaEnvironmentId), toLower(binding.environmentId), toLower(binding.applicationId), toLower(binding.storeId))}'
