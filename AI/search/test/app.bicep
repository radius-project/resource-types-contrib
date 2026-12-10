extension radius

@description('The ID of your Radius Environment. Set automatically by the rad CLI.')
param environment string

@description('Application name. CI supplies a unique name for deployment and cleanup.')
param applicationName string = 'search-azure-test'

@description('The AWS Recipe returns no API key: apps sign requests with the AWS credentials of the connected container.')
@allowed([
  'azure'
  'aws'
])
param searchPlatform string = 'azure'

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: applicationName
  properties: {
    environment: environment
  }
}

resource searchService 'Radius.AI/search@2025-08-01-preview' = {
  name: 'search'
  properties: {
    environment: environment
    application: app.id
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
        env: searchPlatform == 'aws' ? {} : {
          SEARCH_APIKEY: {
            valueFrom: {
              secretKeyRef: {
                secretName: searchService.properties.secrets.name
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
      // On compatible Kubernetes versions, injects endpoint plus secret-backed
      // CONNECTION_SEARCH_APIKEY. Explicit env wiring remains supported. On AWS,
      // the connection adds the Recipe's awsIamPolicy to the container's role.
      search: {
        source: searchService.id
      }
    }
  }
}
