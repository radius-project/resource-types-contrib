// Shared by the AWS Recipes for databases whose server certificates chain to
// an Amazon RDS root CA: Amazon RDS for MySQL, PostgreSQL, and SQL Server, and
// Amazon DocumentDB. Each Recipe puts the bundle for the Environment's AWS
// Region in a Kubernetes Secret, so apps can verify the server certificate.
//
// The Secret isn't in any Recipe's result.resources. Resources with the same
// name and engine in one namespace, for example in different resource groups,
// get the same Secret with the same content, so no resource owns it and
// deleting one can't remove it for another. It stays in the namespace after
// the last app that uses it is deleted.

@export()
@description('Name of the Kubernetes Secret that holds the Amazon RDS CA bundle for a resource: <base>-<engine>-rds-ca. The base is the DocumentDB Recipe\'s credentials Secret default: the resource name when it is lowercase and at most 43 characters, else its first 29 characters in lowercase and a hash. The engine keeps resources of different types with the same name apart.')
func rdsCaSecretName(resourceName string, engine ('mysql' | 'postgresql' | 'sqlserver' | 'mongodb')) string =>
  '${length(resourceName) <= 43 && resourceName == toLower(resourceName) ? resourceName : '${toLower(take(resourceName, 29))}-${uniqueString(resourceName)}'}-${engine}-rds-ca'
