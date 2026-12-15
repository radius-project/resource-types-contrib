import { approvedComponent, componentScopes, matchesScopes, validLabelCharacters } from './dapr.bicep'

@description('Radius Dapr pub/sub broker context.')
@secure()
param context object

@description('Full ARM ID of the existing Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Approved binding: Radius owners and consumers, Service Bus namespace name, topic name, and user-assigned identity name.')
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

// Dapr treats allowedTopics as a list. Require one literal topic name with no delimiters or wildcards.
var topicName = binding.topicName
resource topic 'Microsoft.ServiceBus/namespaces/topics@2024-01-01' existing = {
  parent: bus
  name: !empty(topicName) && length(topicName) <= 260 && validLabelCharacters(topicName) && !startsWith(topicName, '-') && !endsWith(topicName, '-')
    ? topicName
    : fail('Use a single Service Bus topic name with lowercase letters, digits or internal hyphens.')
}

// This recipe leaves consumerID unset, so Dapr uses each app ID as the subscription name.
resource subscriptions 'Microsoft.ServiceBus/namespaces/topics/subscriptions@2024-01-01' existing = [for id in scopes: {
  parent: topic
  name: id
}]

func checkedScope(id string, settings object) string =>
  settings.status == 'Active' && settings.?requiresSession != true && empty(settings.?forwardTo ?? '')
    ? id
    : fail('Each Dapr app ID needs an active, non-session subscription without forwarding.')

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approvedComponent(context, binding, acaEnvironmentId, 'pubsub.azure.servicebus.topics')
  properties: {
    componentType: 'pubsub.azure.servicebus.topics'
    version: 'v1'
    ignoreErrors: false
    scopes: [for (id, i) in scopes: checkedScope(id, subscriptions[i].properties)]
    metadata: [
      {
        name: 'namespaceName'
        value: contains(['Standard', 'Premium'], bus.sku.name)
          ? '${bus.name}.servicebus.windows.net'
          : fail('Service Bus Topics requires a Standard or Premium namespace.')
      }
      { name: 'azureClientId', value: reader.properties.clientId }
      { name: 'disableEntityManagement', value: 'true' }
      { name: 'allowedTopics', value: topic.properties.status == 'Active' ? topic.name : fail('The Service Bus topic must be active.') }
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
    topicName: topic.name
    scopes: scopes
  }
}
