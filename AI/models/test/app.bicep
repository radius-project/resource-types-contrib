extension radius
extension models

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'models-azure-test'

@description('Model name. Automated recipe tests supply their test model explicitly.')
param modelName string = 'gpt-5-mini'

@description('Version supported by the selected model and Azure region.')
param modelVersion string = '2025-08-07'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource model 'models:Radius.AI/models@2025-08-01-preview' = {
  name: 'model'
  properties: {
    environment: environment
    application: app.id
    model: modelName
    modelVersion: modelVersion
  }
}

resource democontainer 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'democontainer'
  properties: {
    environment: environment
    application: app.id
    containers: {
      demo: {
        image: 'ghcr.io/radius-project/samples/demo:latest'
        // Portable explicit wiring remains valid on all supported Container Recipes.
        env: {
          MODEL_APIKEY: {
            valueFrom: {
              secretKeyRef: {
                secretName: model.properties.secrets.name
                key: 'apiKey'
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
      // On compatible Kubernetes versions, injects model/endpoint plus
      // secret-backed CONNECTION_LLM_APIKEY. Explicit env wiring remains supported.
      llm: {
        source: model.id
      }
    }
  }
}
