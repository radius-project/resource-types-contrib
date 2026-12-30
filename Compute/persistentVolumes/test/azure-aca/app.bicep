extension radius

@description('The Radius environment ID.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'aca-persistentvolumes-test'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

// The shared test requests ReadWriteOnce, which an ACA SMB binding cannot enforce.
resource volume 'Radius.Compute/persistentVolumes@2025-08-01-preview' = {
  name: 'testvolume'
  properties: {
    environment: environment
    application: app.id
    sizeInGib: 1
    allowedAccessModes: 'ReadWriteMany'
  }
}
