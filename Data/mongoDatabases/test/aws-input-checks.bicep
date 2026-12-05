// Used by assert-aws-input-checks.sh to deploy the AWS MongoDB Recipe. The
// Environment has no AWS account.
extension radius

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

param applicationName string

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource mongo 'Radius.Data/mongoDatabases@2025-08-01-preview' = {
  // Radius resource IDs don't include the application, so use a name that
  // test/app.bicep doesn't.
  name: applicationName
  properties: {
    environment: environment
    application: app.id
  }
}
