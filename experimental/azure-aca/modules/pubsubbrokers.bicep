import { approvedComponent, componentScopes, matchesScopes, validLabelCharacters } from './dapr.bicep'

@description('Radius Dapr pub/sub broker context.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Approved binding: Radius owners and consumers, Service Bus namespace, topic access and user-assigned identity.')
param daprPubSub object

var binding = daprPubSub
var approved = componentScopes(binding)
var scopes = matchesScopes(context.resource.properties.?scopes ?? [], approved)
  ? approved
  : fail('Declare nonempty, distinct Dapr scopes matching the platform-approved app IDs.')

resource environment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
    ? last(split(acaEnvironmentId, '/'))
    : fail('The ACA environment must be in the Azure provider resource group.')
}

resource reader 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: !empty(binding.identityName) && !contains(binding.identityName, '/')
    ? binding.identityName
    : fail('Supply an existing user-assigned identity name in the Azure provider resource group.')
}

var busName = binding.namespaceName
resource bus 'Microsoft.ServiceBus/namespaces@2024-01-01' existing = {
  name: length(busName) >= 6 && length(busName) <= 50 && validLabelCharacters(busName) && contains('abcdefghijklmnopqrstuvwxyz', take(busName, 1)) && !endsWith(busName, '-')
    ? busName
    : fail('Supply a lowercase Service Bus namespace name, not an endpoint or connection string.')
}

func checkedTopic(name string) string =>
  !empty(name) && length(name) <= 260 && validLabelCharacters(name) && !startsWith(name, '-') && !endsWith(name, '-')
    ? name
    : fail('Use a single Service Bus topic name with lowercase letters, digits or internal hyphens.')

func checkedApps(ids array, approved array) array =>
  !empty(ids) && length(intersection(ids, approved)) == length(ids)
    ? ids
    : fail('Topic access must list distinct approved Dapr app IDs.')

// The original single-topic contract requires a subscription for every consumer.
var scoped = binding.?topics != null
var topics = scoped == (binding.?topicName != null)
  ? fail('Choose either topicName or topics.')
  : scoped ? map(items(binding.topics), entry => {
      name: checkedTopic(entry.key)
      publishers: checkedApps(entry.value.publishers, scopes)
      subscribers: checkedApps(entry.value.subscribers, scopes)
    }) : [{ name: checkedTopic(binding.topicName), publishers: scopes, subscribers: scopes }]
var members = flatten(map(topics, topic => concat(topic.publishers, topic.subscribers)))
var names = length(intersection(scopes, members)) == length(scopes)
  ? map(topics, topic => topic.name)
  : fail('Every scoped app must publish or subscribe to an approved topic.')
// Each receiver has one subscription in this mapping. A publisher-only scope performs no entity read.
var receivers = map(scopes, id => filter(topics, topic => contains(topic.subscribers, id)))
var subscriptionTopics = map(receivers, matches => length(matches) <= 1
  ? (matches[?0].?name ?? '')
  : fail('A subscriber can receive from only one topic in this mapping.'))

resource entities 'Microsoft.ServiceBus/namespaces/topics@2024-01-01' existing = [for name in subscriptionTopics: if (!empty(name)) {
  parent: bus
  name: name
}]

// Leave consumerID unset. Dapr uses the subscribing app ID, not the publisher's ID.
resource subscriptions 'Microsoft.ServiceBus/namespaces/topics/subscriptions@2024-01-01' existing = [for (id, i) in scopes: if (!empty(subscriptionTopics[i])) {
  name: '${bus.name}/${subscriptionTopics[i]}/${id}'
}]

func checkedScope(id string, status string, settings object) string =>
  status != 'Active' ? fail('The Service Bus topic must be active.')
  : settings.status == 'Active' && settings.?requiresSession != true && empty(settings.?forwardTo ?? '') && empty(settings.?forwardDeadLetteredMessagesTo ?? '')
    ? id
    : fail('Each Dapr app ID needs an active, non-session subscription without forwarding.')

// Omitted app IDs can grant unrestricted access. Emit explicit empty directions and protect every topic.
func topicScopes(topics array, scopes array, role string) string =>
  join(map(scopes, id => '${id}=${join(map(filter(topics, t => contains(t[role], id)), t => t.name), ',')}'), ';')

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approvedComponent(context, binding, acaEnvironmentId, 'pubsub.azure.servicebus.topics')
  properties: {
    componentType: 'pubsub.azure.servicebus.topics'
    version: 'v1'
    ignoreErrors: false
    scopes: [for (id, i) in scopes: empty(subscriptionTopics[i]) ? id : checkedScope(id, entities[i]!.properties.status!, subscriptions[i]!.properties)]
    metadata: [
      {
        name: 'namespaceName'
        value: contains(['Standard', 'Premium'], bus.sku.name)
          ? '${bus.name}.servicebus.windows.net'
          : fail('Service Bus Topics requires a Standard or Premium namespace.')
      }
      { name: 'azureClientId', value: reader.properties.clientId }
      { name: 'disableEntityManagement', value: 'true' }
      { name: 'allowedTopics', value: join(names, ',') }
      ...(scoped ? [
        { name: 'protectedTopics', value: join(names, ',') }
        { name: 'publishingScopes', value: topicScopes(topics, scopes, 'publishers') }
        { name: 'subscriptionScopes', value: topicScopes(topics, scopes, 'subscribers') }
      ] : [])
    ]
  }
}

output result object = {
  resources: [component.id]
  values: {
    componentName: component.name
    acaEnvironmentId: environment.id
    userAssignedIdentityId: reader.id
    namespaceName: bus.name
    ...(scoped ? { topics: binding.topics } : { topicName: first(names) })
    scopes: scopes
  }
}
