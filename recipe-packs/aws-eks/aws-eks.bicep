extension radius

@description('Name of the EKS cluster that runs the application. AWS Recipes attach their services to the cluster security group, so workloads must be in that group or allowed by its rules. See recipe-packs/aws-eks/README.md.')
param eksClusterName string

@description('Comma-separated IDs of VPC subnets for AWS Recipes that need a subnet group, for example subnet-0abc,subnet-0def. Use subnets in the EKS cluster VPC that span at least two Availability Zones. A JSON array string is also accepted.')
param subnetIds string

@description('Storage in GiB for every Radius.Data/sqlServerDatabases DB instance. RDS can\'t shrink storage, so after storage grows outside Radius, set this to at least the largest current size. See recipe-packs/aws-eks/README.md.')
@minValue(20)
param sqlServerAllocatedStorage int = 20

@description('Storage in GiB for every Radius.Data/mySqlDatabases DB instance. RDS can\'t shrink storage, so after storage grows outside Radius, set this to at least the largest current size. See recipe-packs/aws-eks/README.md.')
@minValue(20)
param mySqlAllocatedStorage int = 20

@description('Storage in GiB for every Radius.Data/postgreSqlDatabases DB instance. RDS can\'t shrink storage, so after storage grows outside Radius, set this to at least the largest current size. See recipe-packs/aws-eks/README.md.')
@minValue(20)
param postgreSqlAllocatedStorage int = 20

@description('Name of the Kubernetes Gateway resource that Radius.Compute/routes attach to. Must already exist in the cluster.')
param routesGatewayName string

@description('Namespace where the Kubernetes Gateway resource for Radius.Compute/routes is located.')
param routesGatewayNamespace string = 'default'

@description('Registry path (e.g. ghcr.io/my-org) that Radius.Compute/containerImages pushes built images to.')
param containerImagesRegistry string

@description('Name of the Kubernetes Secret holding registry credentials for Radius.Compute/containerImages. Leave empty for an unauthenticated registry.')
param containerImagesRegistrySecretName string = ''

@description('ARN of the IAM managed policy that is the permissions boundary of the roles that Radius.Compute/containers creates. The roles use its path. See recipe-packs/aws-eks/README.md.')
@minLength(1)
param appPermissionsBoundaryArn string

@description('EBS volume size in GiB for every Radius.AI/search OpenSearch Service domain, from 10 to 100, the gp3 range for t3.small.search. Each deploy sets the domain to this size, so after storage grows outside Radius, set this to at least the largest current size. See recipe-packs/aws-eks/README.md.')
@minValue(10)
@maxValue(100)
param searchVolumeSize int = 10

@description('Amazon Bedrock model ID or inference profile ID that every Radius.AI/models resource uses, such as global.amazon.nova-2-lite-v1:0. See recipe-packs/aws-eks/README.md.')
param modelsBedrockModelId string = 'global.amazon.nova-2-lite-v1:0'

resource awsEksRecipePack 'Radius.Core/recipePacks@2025-08-01-preview' = {
  name: 'aws-eks'
  properties: {
    recipes: {
      'Radius.Data/mongoDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/mongodatabases:latest'
        parameters: {
          eksClusterName: eksClusterName
          subnetIds: subnetIds
        }
      }
      'Radius.Data/mySqlDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/mysqldatabases:latest'
        parameters: {
          eksClusterName: eksClusterName
          subnetIds: subnetIds
          allocatedStorage: mySqlAllocatedStorage
        }
      }
      'Radius.Data/postgreSqlDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/postgresqldatabases:latest'
        parameters: {
          eksClusterName: eksClusterName
          subnetIds: subnetIds
          allocatedStorage: postgreSqlAllocatedStorage
        }
      }
      'Radius.Compute/containers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/containers:latest'
        parameters: {
          eksClusterName: eksClusterName
          appPermissionsBoundaryArn: appPermissionsBoundaryArn
        }
      }
      'Radius.Data/redisCaches': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/rediscaches:latest'
        parameters: {
          eksClusterName: eksClusterName
          subnetIds: subnetIds
        }
      }
      'Radius.AI/search': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/search:latest'
        parameters: {
          eksClusterName: eksClusterName
          subnetIds: subnetIds
          volumeSize: searchVolumeSize
        }
      }
      'Radius.Storage/objectStorage': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/objectstorage:latest'
        parameters: {
          eksClusterName: eksClusterName
        }
      }
      'Radius.AI/models': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/models:latest'
        parameters: {
          bedrockModelId: modelsBedrockModelId
        }
      }
      'Radius.Messaging/rabbitMQ': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/rabbitmq:latest'
        parameters: {
          eksClusterName: eksClusterName
          subnetIds: subnetIds
        }
      }
      'Radius.Compute/persistentVolumes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/persistentvolumes:latest'
      }
      'Radius.Data/sqlServerDatabases': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/aws-eks-recipes/sqlserverdatabases:latest'
        parameters: {
          eksClusterName: eksClusterName
          subnetIds: subnetIds
          allocatedStorage: sqlServerAllocatedStorage
        }
      }
      'Radius.Security/secrets': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/secrets:latest'
      }
      'Radius.Compute/routes': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/routes:latest'
        parameters: {
          gatewayName: routesGatewayName
          gatewayNamespace: routesGatewayNamespace
        }
      }
      'Radius.Compute/containerImages': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/containerimages:latest'
        parameters: {
          registry: containerImagesRegistry
          registrySecretName: containerImagesRegistrySecretName
        }
      }
      // Dapr building blocks run on the EKS cluster through the Kubernetes
      // recipes. The cluster must have the Dapr control plane installed.
      'Radius.Dapr/stateStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprstatestores:latest'
      }
      'Radius.Dapr/pubSubBrokers': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprpubsubbrokers:latest'
      }
      'Radius.Dapr/secretStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprsecretstores:latest'
      }
      'Radius.Dapr/configurationStores': {
        kind: 'bicep'
        source: 'ghcr.io/radius-project/kube-recipes/daprconfigurationstores:latest'
      }
    }
  }
}
