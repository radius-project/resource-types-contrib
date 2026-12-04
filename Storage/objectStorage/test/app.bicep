extension radius
extension objectStorage
extension containers

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'objectstorage-azure-test'

@description('Consumer resource name. Dedicated isolation tests supply a unique name.')
param consumerName string = 'democtr'

@allowed(['azureBlob', 's3'])
@description('Consumer protocol. Select s3 only with the explicit RustFS recipe.')
param objectStorageProtocol string = 'azureBlob'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource store 'objectStorage:Radius.Storage/objectStorage@2025-08-01-preview' = {
  name: 'store'
  properties: {
    environment: environment
    application: app.id
    containerName: 'data'
  }
}

resource democtr 'containers:Radius.Compute/containers@2025-08-01-preview' = {
  name: consumerName
  properties: {
    environment: environment
    application: app.id
    containers: {
      demo: {
        image: 'ghcr.io/radius-project/samples/demo:latest'
        // Portable explicit wiring remains valid on all supported Container Recipes.
        env: objectStorageProtocol == 's3' ? {
          STORAGE_ENDPOINT: { value: store.properties.endpoint }
          STORAGE_ACCESSKEYID: { value: store.properties.accessKeyId }
          STORAGE_REGION: { value: store.properties.region }
          STORAGE_FORCEPATHSTYLE: { value: string(store.properties.forcePathStyle) }
          STORAGE_CONTAINERNAME: { value: store.properties.containerName }
          STORAGE_SECRETACCESSKEY: {
            valueFrom: {
              secretKeyRef: {
                secretName: store.properties.secrets.name
                key: 'secretAccessKey'
              }
            }
          }
        } : {
          STORAGE_CONNECTIONSTRING: {
            valueFrom: {
              secretKeyRef: {
                secretName: store.properties.secrets.name
                key: 'connectionString'
              }
            }
          }
          STORAGE_ACCOUNTKEY: {
            valueFrom: {
              secretKeyRef: {
                secretName: store.properties.secrets.name
                key: 'accountKey'
              }
            }
          }
        }
        ports: {
          web: {
            containerPort: 3000
          }
        }
      }
    }
    connections: {
      // On compatible Kubernetes versions, injects ordinary storage values plus
      // secret-backed CONNECTION_STORAGE_CONNECTIONSTRING and CONNECTION_STORAGE_ACCOUNTKEY.
      storage: {
        source: store.id
      }
    }
  }
}
