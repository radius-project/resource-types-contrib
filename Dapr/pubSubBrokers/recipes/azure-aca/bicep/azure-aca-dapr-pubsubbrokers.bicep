import { azureResource, checkedComponent } from '../../../../aca-dapr.bicep'

@description('Radius context for the Dapr pub/sub broker.')
@secure()
param context object

@description('Full ARM ID of the Container Apps environment in the Azure provider resource group.')
param acaEnvironmentId string

@description('Platform-approved Dapr pub/sub binding including an existing Service Bus namespace, topic, publisher app IDs, subscriber app ID, and user-assigned identity.')
param daprPubSub object = {}

var approved = checkedComponent(context, daprPubSub, acaEnvironmentId, 'pubsub.azure.servicebus.topics')
var busResource = azureResource(daprPubSub.?namespaceId ?? '', 'Microsoft.ServiceBus/namespaces')
var identity = azureResource(daprPubSub.?identityId ?? '', 'Microsoft.ManagedIdentity/userAssignedIdentities')
var publishers = daprPubSub.?publishers ?? []
var subscriber = daprPubSub.?subscriber ?? ''
var approvedTopic = daprPubSub.?topic ?? ''

func checkedTopic(topic string, publishers array, subscriber string, scopes array) string =>
  empty(topic) || length(topic) > 260 || startsWith(topic, '-') || endsWith(topic, '-') || !empty(filter(range(0, length(topic)), i => !contains('abcdefghijklmnopqrstuvwxyz0123456789-', substring(topic, i, 1))))
    ? fail('Supply a Service Bus topic name with lowercase letters, digits or internal hyphens.')
    : empty(publishers) || empty(subscriber) || length(union(publishers, [])) != length(publishers) || length(union(publishers, [subscriber])) != length(scopes) || length(intersection(union(publishers, [subscriber]), scopes)) != length(scopes)
      ? fail('Specify approved publishers and one subscriber covering every scoped consumer.')
      : topic

var topicName = checkedTopic(approvedTopic, publishers, subscriber, approved.scopes)

resource environment 'Microsoft.App/managedEnvironments@2025-01-01' existing = {
  name: acaEnvironmentId =~ resourceId('Microsoft.App/managedEnvironments', last(split(acaEnvironmentId, '/')))
    ? last(split(acaEnvironmentId, '/'))
    : fail('acaEnvironmentId must identify a managed environment in the Azure provider resource group.')
}

resource reader 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: identity.name
  scope: resourceGroup(identity.subscription, identity.group)
}

resource bus 'Microsoft.ServiceBus/namespaces@2024-01-01' existing = {
  name: busResource.name
  scope: resourceGroup(busResource.subscription, busResource.group)
}

resource topic 'Microsoft.ServiceBus/namespaces/topics@2024-01-01' existing = {
  parent: bus
  name: topicName
}

resource subscription 'Microsoft.ServiceBus/namespaces/topics/subscriptions@2024-01-01' existing = {
  parent: topic
  name: subscriber
}

func checkedSubscriber(id string, settings object) string =>
  settings.status == 'Active' && settings.?requiresSession != true && empty(settings.?forwardTo ?? '') && empty(settings.?forwardDeadLetteredMessagesTo ?? '')
    ? id
    : fail('Each Dapr subscriber needs an active, non-session Service Bus subscription without forwarding.')

resource component 'Microsoft.App/managedEnvironments/daprComponents@2025-01-01' = {
  parent: environment
  name: approved.name
  properties: {
    componentType: 'pubsub.azure.servicebus.topics'
    version: 'v1'
    ignoreErrors: false
    scopes: union(publishers, [checkedSubscriber(subscriber, subscription.properties)])
    metadata: [
      {
        name: 'namespaceName'
        value: contains(['Standard', 'Premium'], bus.sku.name) && topic.properties.status == 'Active'
          ? '${bus.name}.servicebus.windows.net'
          : fail('Use an active Service Bus topic in a Standard or Premium namespace.')
      }
      { name: 'azureClientId', value: reader.properties.clientId }
      { name: 'disableEntityManagement', value: 'true' }
      { name: 'allowedTopics', value: topicName }
      { name: 'protectedTopics', value: topicName }
      { name: 'publishingScopes', value: join(map(publishers, id => '${id}=${topicName}'), ';') }
      { name: 'subscriptionScopes', value: '${subscriber}=${topicName}' }
    ]
  }
}

output result object = {
  resources: [component.id]
  values: { componentName: component.name }
}
