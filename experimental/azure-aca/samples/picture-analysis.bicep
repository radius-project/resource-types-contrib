extension radius
extension blobBindings
extension pubSubBrokers
extension secretStores

@description('Radius environment ID supplied by rad deploy.')
param environment string

@description('Login server of the approved private Azure Container Registry, without a scheme or path.')
param acrLoginServer string

@sealed()
type Images = {
  gateway: string
  fileService: string
  computerVision: string
  notification: string
}

@description('Four approved Linux AMD64 .NET images as repository@sha256:digest, relative to acrLoginServer.')
param images Images

@description('Name of the existing Vision resource whose HTTPS endpoint matches the key in the approved vault.')
param visionAccountName string

func validChars(text string, alphabet string) bool =>
  !empty(text) && empty(filter(range(0, length(text)), i => !contains(alphabet, substring(text, i, 1))))

func pin(server string, parts array) string =>
  length(parts) == 2 && length(parts[1]) == 64 && validChars(parts[1], '0123456789abcdef') && validChars(parts[0], 'abcdefghijklmnopqrstuvwxyz0123456789-._/') && !startsWith(parts[0], '/') && !endsWith(parts[0], '/') && !contains(parts[0], '//') && !contains(split(parts[0], '/'), '..') && !contains(split(parts[0], '/'), '.')
    ? '${server}/${parts[0]}@sha256:${parts[1]}'
    : fail('Supply private image repositories with lowercase SHA-256 digests, not tags.')

var registry = first(split(acrLoginServer, '.'))
var server = length(registry) >= 5 && length(registry) <= 50 && validChars(registry, 'abcdefghijklmnopqrstuvwxyz0123456789') && acrLoginServer == '${registry}.azurecr.io'
  ? acrLoginServer
  : fail('Supply the approved private ACR login server.')
var visionUrl = length(visionAccountName) <= 64 && validChars(visionAccountName, 'abcdefghijklmnopqrstuvwxyz0123456789-') && !startsWith(visionAccountName, '-') && !endsWith(visionAccountName, '-')
  ? 'https://${visionAccountName}.cognitiveservices.azure.com/'
  : fail('Supply a Vision account name, not a URL.')

resource app 'Radius.Core/applications@2025-08-01-preview' = {
  name: 'picture-analysis'
  properties: { environment: environment }
}

resource files 'Radius.Dapr/blobBindings@2025-08-01-preview' = {
  name: 'file-entry-storage-binding'
  properties: {
    environment: environment
    application: app.id
    scopes: ['file-service']
  }
}

resource notifications 'Radius.Dapr/blobBindings@2025-08-01-preview' = {
  name: 'notification-storage'
  properties: {
    environment: environment
    application: app.id
    scopes: ['notification']
  }
}

resource bus 'Radius.Dapr/pubSubBrokers@2025-08-01-preview' = {
  name: 'messagebus'
  properties: {
    environment: environment
    application: app.id
    scopes: ['gateway', 'computervision', 'notification']
  }
}

resource vault 'Radius.Dapr/secretStores@2025-08-01-preview' = {
  name: 'secretstore'
  properties: {
    environment: environment
    application: app.id
    scopes: ['computervision']
  }
}

var service = {
  env: { ASPNETCORE_HTTP_PORTS: { value: '8080' } }
  readinessProbe: { httpGet: { path: '/health', port: 8080 }, periodSeconds: 5, failureThreshold: 3 }
  livenessProbe: { httpGet: { path: '/health', port: 8080 }, initialDelaySeconds: 30, periodSeconds: 10, failureThreshold: 3 }
}

resource fileService 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'file-service'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    extensions: { daprSidecar: { appId: 'file-service', appPort: 8080 } }
    connections: { files: { source: files.id, disableDefaultEnvVars: true } }
    containers: {
      files: { ...service, image: pin(server, split(images.fileService, '@sha256:')) }
    }
  }
}

resource notification 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'notification'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    extensions: { daprSidecar: { appId: 'notification', appPort: 8080 } }
    connections: {
      events: { source: bus.id, disableDefaultEnvVars: true }
      notifications: { source: notifications.id, disableDefaultEnvVars: true }
    }
    containers: {
      notification: { ...service, image: pin(server, split(images.notification, '@sha256:')) }
    }
  }
}

resource vision 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'computervision'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    extensions: { daprSidecar: { appId: 'computervision', appPort: 8080 } }
    connections: {
      files: { source: fileService.id, disableDefaultEnvVars: true }
      events: { source: bus.id, disableDefaultEnvVars: true }
      key: { source: vault.id, disableDefaultEnvVars: true }
    }
    containers: {
      vision: {
        ...service
        image: pin(server, split(images.computerVision, '@sha256:'))
        env: { ...service.env, COGNITIVE_SERVICE_URL: { value: visionUrl } }
      }
    }
  }
}

resource gateway 'Radius.Compute/containers@2025-08-01-preview' = {
  name: 'gateway'
  properties: {
    environment: environment
    application: app.id
    replicas: 1
    extensions: { daprSidecar: { appId: 'gateway', appPort: 8080 } }
    connections: {
      files: { source: fileService.id, disableDefaultEnvVars: true }
      events: { source: bus.id, disableDefaultEnvVars: true }
    }
    containers: {
      gateway: {
        ...service
        image: pin(server, split(images.gateway, '@sha256:'))
        ports: { http: { containerPort: 8080 } }
      }
    }
  }
}
