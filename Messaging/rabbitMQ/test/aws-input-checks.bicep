// Used by assert-aws-input-checks.sh to deploy the AWS RabbitMQ Recipe with
// specific property values. The Environment has no AWS account.
extension radius

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

param applicationName string
param username string
param queue string

@description('Which password to pass: none, a Radius.Security/secrets resource, or the ID of another resource type.')
@allowed(['none', 'secret', 'other'])
param passwordKind string

@secure()
param password string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource credentials 'Radius.Security/secrets@2025-08-01-preview' = if (passwordKind == 'secret') {
  // Radius resource IDs don't include the application, so use names that
  // test/app.bicep doesn't.
  name: '${applicationName}-credentials'
  properties: {
    environment: environment
    application: app.id
    data: {
      password: {
        value: password
      }
    }
  }
}

resource rabbitmq 'Radius.Messaging/rabbitMQ@2025-08-01-preview' = {
  name: applicationName
  properties: union({
    environment: environment
    application: app.id
    username: username
    queue: queue
  }, passwordKind == 'none' ? {} : {
    password: passwordKind == 'secret' ? credentials.id : app.id
  })
}
