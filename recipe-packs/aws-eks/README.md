# AWS EKS Recipe Pack

This folder contains the **AWS EKS Recipe Pack**, a collection of Recipes that provision Radius Resource Types on AWS, running containers on Amazon Elastic Kubernetes Service (EKS). Deploying the pack creates only a reusable `Radius.Core/recipePacks` resource. Create and configure the target Radius Environment separately, then associate the pack with it.

| File | Description |
| --- | --- |
| `aws-eks.bicep` | Recipe Pack wiring the Bicep recipes for the AWS-provisioned and Kubernetes types. |

## Recipes in this pack

| Resource Type | Kind | Source |
| --- | --- | --- |
| `Radius.Data/mongoDatabases` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/mongodatabases` (Amazon DocumentDB) |
| `Radius.Data/mySqlDatabases` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/mysqldatabases` (Amazon RDS for MySQL) |
| `Radius.Data/postgreSqlDatabases` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/postgresqldatabases` (Amazon RDS for PostgreSQL) |
| `Radius.Data/sqlServerDatabases` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/sqlserverdatabases` (Amazon RDS for SQL Server, Express edition) |
| `Radius.Compute/containers` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/containers` (Kubernetes Deployment with an EKS Pod Identity role) |
| `Radius.Data/redisCaches` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/rediscaches` (Amazon ElastiCache Serverless for Valkey) |
| `Radius.AI/search` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/search` (Amazon OpenSearch Service) |
| `Radius.Storage/objectStorage` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/objectstorage` (Amazon S3 bucket) |
| `Radius.AI/models` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/models` (Amazon Bedrock model, no AWS resource) |
| `Radius.Messaging/rabbitMQ` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/rabbitmq` (Amazon MQ for RabbitMQ) |
| `Radius.Compute/persistentVolumes` | Bicep | `ghcr.io/radius-project/kube-recipes/persistentvolumes` |
| `Radius.Security/secrets` | Bicep | `ghcr.io/radius-project/kube-recipes/secrets` |
| `Radius.Compute/routes` | Bicep | `ghcr.io/radius-project/kube-recipes/routes` |
| `Radius.Compute/containerImages` | Bicep | `ghcr.io/radius-project/kube-recipes/containerimages` |
| `Radius.Dapr/stateStores` | Bicep | `ghcr.io/radius-project/kube-recipes/daprstatestores` |
| `Radius.Dapr/pubSubBrokers` | Bicep | `ghcr.io/radius-project/kube-recipes/daprpubsubbrokers` |
| `Radius.Dapr/secretStores` | Bicep | `ghcr.io/radius-project/kube-recipes/daprsecretstores` |
| `Radius.Dapr/configurationStores` | Bicep | `ghcr.io/radius-project/kube-recipes/daprconfigurationstores` |

The AWS Recipe sources are [`Data/mongoDatabases/recipes/aws/bicep/aws-documentdb-mongo.bicep`](../../Data/mongoDatabases/recipes/aws/bicep/aws-documentdb-mongo.bicep), [`Data/mySqlDatabases/recipes/aws/bicep/aws-rds-mysql.bicep`](../../Data/mySqlDatabases/recipes/aws/bicep/aws-rds-mysql.bicep), [`Compute/containers/recipes/aws/bicep/aws-eks-containers.bicep`](../../Compute/containers/recipes/aws/bicep/aws-eks-containers.bicep), [`Data/postgreSqlDatabases/recipes/aws/bicep/aws-rds-postgresql.bicep`](../../Data/postgreSqlDatabases/recipes/aws/bicep/aws-rds-postgresql.bicep), [`Data/sqlServerDatabases/recipes/aws/bicep/aws-rds-sqlserver.bicep`](../../Data/sqlServerDatabases/recipes/aws/bicep/aws-rds-sqlserver.bicep), [`Data/redisCaches/recipes/aws/bicep/aws-elasticache-redis.bicep`](../../Data/redisCaches/recipes/aws/bicep/aws-elasticache-redis.bicep), [`AI/search/recipes/aws/bicep/aws-opensearch.bicep`](../../AI/search/recipes/aws/bicep/aws-opensearch.bicep), [`Storage/objectStorage/recipes/aws/bicep/aws-s3-objectstorage.bicep`](../../Storage/objectStorage/recipes/aws/bicep/aws-s3-objectstorage.bicep), and [`AI/models/recipes/aws/bicep/aws-bedrock-models.bicep`](../../AI/models/recipes/aws/bicep/aws-bedrock-models.bicep). More AWS-backed Resource Types will be added to this pack.

## Parameters

| Parameter | Description |
| --- | --- |
| `eksClusterName` | Name of the EKS cluster that runs the application. AWS Recipes attach their services to the cluster security group; see [Network access](#network-access) for what the workload needs. |
| `subnetIds` | Comma-separated subnet IDs in the cluster VPC for the AWS Recipes, for example `subnet-0abc,subnet-0def`. Use subnets that span at least two Availability Zones, with at most one subnet per zone; private subnets are recommended. A JSON array string is also accepted. |
| `mySqlAllocatedStorage` | Storage in GiB for every `Radius.Data/mySqlDatabases` DB instance. Optional; defaults to `20`, the minimum. Change it only after storage grows outside Radius, as described in [Requirements and limitations](#requirements-and-limitations). |
| `postgreSqlAllocatedStorage` | Storage in GiB for every `Radius.Data/postgreSqlDatabases` DB instance. Optional; defaults to `20`, the minimum. Change it only after storage grows outside Radius, as described for [PostgreSQL](#postgresql-requirements-and-limitations). |
| `sqlServerAllocatedStorage` | Storage in GiB for every `Radius.Data/sqlServerDatabases` DB instance. Optional; defaults to `20`, the minimum. Change it only after storage grows outside Radius, as described for [SQL Server](#sql-server-requirements-and-limitations). |
| `routesGatewayName` | Name of the existing Kubernetes Gateway resource that `Radius.Compute/routes` attach to. |
| `routesGatewayNamespace` | Namespace of the Gateway resource for `Radius.Compute/routes`. Defaults to `default`. |
| `containerImagesRegistry` | Registry path (e.g. `ghcr.io/my-org`) that `Radius.Compute/containerImages` pushes built images to. |
| `containerImagesRegistrySecretName` | Name of the Kubernetes Secret holding registry credentials for `Radius.Compute/containerImages`. Optional; leave empty for an unauthenticated registry. |
| `appPermissionsBoundaryArn` | ARN of the IAM managed policy that is the permissions boundary of the roles that `Radius.Compute/containers` creates. The roles go under the policy's IAM path. See [AWS credentials for containers](#aws-credentials-for-containers). |
| `searchVolumeSize` | EBS volume size in GiB for every `Radius.AI/search` OpenSearch Service domain. Optional; from `10`, the default, to `100`, the [gp3 range](https://docs.aws.amazon.com/opensearch-service/latest/developerguide/limits.html#ebsresource) for `t3.small.search`. Each deploy sets the domain to this size, so after storage grows outside Radius, set it to at least the largest current size. |
| `modelsBedrockModelId` | Amazon Bedrock model ID or inference profile ID that every `Radius.AI/models` resource uses. Optional; defaults to `global.amazon.nova-2-lite-v1:0`. See [Models on Amazon Bedrock](#models-on-amazon-bedrock). |

The AWS region and account come from the Environment's AWS provider, not from the pack.

## Amazon RDS CA bundle

Amazon RDS and Amazon DocumentDB server certificates chain to an Amazon RDS root certificate authority (CA) for each Region, such as `Amazon RDS us-east-2 Root CA RSA2048 G1`. These CAs aren't in the default trust stores of operating systems or drivers, so a client that verifies the server certificate fails without them. Many drivers verify by default, including node-postgres, mysql2, JDBC, tedious, ODBC Driver 18, and every MongoDB driver.

So the `mySqlDatabases`, `postgreSqlDatabases`, `sqlServerDatabases`, and `mongoDatabases` Recipes each create a Kubernetes Secret with the CA bundle for the Environment's AWS Region:

- **Name:** `<name>-<engine>-rds-ca`, where `<engine>` is `mysql`, `postgresql`, `sqlserver`, or `mongodb`. `<name>` is the resource name when it is lowercase and at most 43 characters. Otherwise, it is the first 29 characters of the resource name in lowercase, a hyphen, and a hash of the resource name (Bicep `uniqueString`). This is the same base as the MongoDB Recipe's [credentials Secret](#documentdb-credentials). For example, a `postgreSqlDatabases` resource named `db` gets `db-postgresql-rds-ca`. The longest name has 61 characters.
- **Namespace:** the Environment's Kubernetes namespace, where the app's containers run.
- **Contents:** an `Opaque` Secret with one key, `ca.pem`: the [regional bundle](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html#UsingWithRDS.SSL.CertificatesAllRegions) from `https://truststore.pki.rds.amazonaws.com/<region>/<region>-bundle.pem`, with the Region's RSA2048, RSA4096, and ECC384 root CAs.

Mount the Secret as a volume and point the driver at the file, for example `sslrootcert=<path>/ca.pem` with `sslmode=verify-full` for PostgreSQL, `ssl.ca` with `ssl.verifyIdentity: true` for mysql2, which doesn't check the host name otherwise, `tlsCAFile` for MongoDB, or `NODE_EXTRA_CA_CERTS` for any Node.js client. The Recipe result doesn't include the Secret name or the CA, because the containers Recipe turns result values and secrets into environment variables. A connection to the database makes Radius deploy the database before the container, so the Secret exists when the pod starts. The Recipe creates the Secret after the database. Resources with the same name and engine in one namespace, for example in different resource groups, get the same Secret with the same content, so no resource owns it: deleting one resource or app leaves it for the others, and every deploy writes it again. It stays in the namespace after the last app that uses it is deleted; delete it with `kubectl delete secret <name>-<engine>-rds-ca -n <namespace>` once nothing mounts it. The credentials Radius uses for Kubernetes need to manage Secrets in the namespace.

The Recipes carry the bundles for every Region in the [global bundle](https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem), from [`Data/shared/aws-rds-ca`](../../Data/shared/aws-rds-ca), so they don't download anything at deploy time. A deploy to a Region without a bundle fails before it creates any AWS resource, with `This Recipe has no Amazon RDS CA bundle for AWS Region '<region>'`. The [RDS CA Bundles](../../.github/workflows/rds-ca-bundles.yaml) workflow checks every week that the bundles match AWS. To update them, run `make update-rds-ca-bundles` and open a pull request.

## MySQL on Amazon RDS

The `Radius.Data/mySqlDatabases` Recipe creates a DB subnet group from `subnetIds`, a DB parameter group, and a single-AZ, encrypted, non-public `db.t3.micro` RDS for MySQL instance with `gp3` storage. The storage size is `mySqlAllocatedStorage`, 20 GiB by default. It returns `host`, `port` (`3306`), and `database`, the same values as the Kubernetes Recipe, so one application definition works on every platform.

Resource names are `mysql-<hash>`, where the hash covers the EKS cluster name, the Environment's Kubernetes namespace, and the Radius resource ID. Radius resource IDs repeat across installations, so the namespace keeps apps in different namespaces on the same cluster apart. Names stay the same across redeploys, including from a new Radius installation that targets the same namespace. Two Environments that share a cluster, a namespace, and resource IDs share one database, the same way their Kubernetes resources would collide. The parameter group name also ends with the version without the dot, for example `mysql-<hash>-84`, because AWS can't change a parameter group's family. A group left behind by a failed deploy doesn't block a deploy of another version. The next successful deploy deletes it only if Radius learned about it from the failed deploy, as described in [Requirements and limitations](#requirements-and-limitations), so check for it and delete it yourself. To list a resource's parameter groups, run the command below. Any group that the DB instance doesn't use is left over.

```bash
aws resourcegroupstaggingapi get-resources --resource-type-filters rds:pg \
  --tag-filters Key=radapp.io/resource,Values=<Radius resource ID>
```

### Network access

The DB instance joins the **EKS cluster security group** and gets no other security group. RDS listens only on port 3306. The cluster security group allows all traffic between its members, but EKS doesn't put every workload in it, so connectivity is a prerequisite you must check.

**Prerequisite:** every pod that connects to the database needs to reach the instance on TCP 3306. Either the pod's traffic leaves through a security group that is a member of the cluster security group, or you add an inbound rule to the cluster security group that allows TCP 3306 from the security group the pod's traffic uses. That security group's outbound rules must also allow TCP 3306. How this applies depends on how the pods run:

| Workload | Security group the pod's traffic uses | What to check |
| --- | --- | --- |
| Managed node group, no launch template security groups | The node's groups, which include the cluster security group | Nothing. |
| Managed node group whose [launch template sets security groups](https://docs.aws.amazon.com/eks/latest/userguide/launch-templates.html#launch-template-security-groups) | Only the launch template's groups. EKS doesn't add the cluster security group | Add the cluster security group to the launch template, or add the inbound rule. |
| Self-managed nodes | The groups you attach to the nodes | Attach the cluster security group, or add the inbound rule. |
| Nodes using VPC CNI [custom networking](https://docs.aws.amazon.com/eks/latest/userguide/cni-custom-network.html) | The groups in the `ENIConfig`, if it lists any | Include the cluster security group in the `ENIConfig`, or add the inbound rule. |
| Fargate | The cluster security group | Nothing, unless the pods use security groups for pods. |
| Pods with [security groups for pods](https://docs.aws.amazon.com/eks/latest/userguide/security-groups-for-pods.html) | Only the groups in the pod's `SecurityGroupPolicy` | Include the cluster security group in the policy, or add the inbound rule for the policy's group. |

The Recipe can't detect these setups. If the workload can't reach port 3306, the deploy still succeeds and the application fails when it connects.

A security group per database, allowing only port 3306 from the cluster, would be tighter and wouldn't depend on cluster security group membership. The Recipe can't create one, because AWS assigns security group IDs, and Radius can't manage AWS resources whose ID AWS assigns. Each deploy creates such a resource and then fails. For status, see [radius-project/radius#13211](https://github.com/radius-project/radius/issues/13211).

### Transport policy

The Recipe maps the resource's `tls` property to the parameter group's `require_secure_transport` (`required` sets `1`, `optional` sets `0`). The instance is not publicly accessible. RDS server certificates are issued by the Amazon RDS certificate authority, so clients that verify the server certificate need the CA bundle in the `<name>-mysql-rds-ca` Secret, as described in [Amazon RDS CA bundle](#amazon-rds-ca-bundle).

### Requirements and limitations

- `database`, `username`, and `password` must meet the RDS for MySQL rules. The Recipe checks them before it creates any AWS resource, and a failed check lists every invalid value:
  - `database`: 1 to 64 characters, and `username`: 1 to 32 characters. Both start with an ASCII letter, contain only ASCII letters, digits, and underscores, and can't be a word RDS reserves, in any case. RDS accepts other letters in a database name, but the Recipe rejects them. RDS reserves most MySQL reserved words, such as `select` and `table`, and `innodb`, `mysql`, `rdsadmin`, and `rdsrepladmin`. The Kubernetes Recipe accepts some values that the AWS Recipe rejects, such as `app-db`.
  - `password`: 8 to 41 printable ASCII characters, without `/`, `"`, `@`, or spaces.
- `version` maps to the RDS engine version and the `mysql<version>` parameter group family. Use `8.4`, the default. `5.7` and `8.0` run on [RDS Extended Support](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/extended-support.html), which AWS bills separately.
- Changing `version` after the database exists is not supported. The deploy fails when RDS updates the DB instance, with `The AllowMajorVersionUpgrade flag must be present when upgrading to a new major version` for a later version, or `Cannot upgrade mysql from <current> to <requested>` for an earlier one. The DB instance doesn't change, but the Recipe has already created a parameter group for the requested version, and it stays in AWS. Change `version` back and deploy again before you delete the app, as described for failed redeploys below, then delete that parameter group yourself. It has the `radapp.io/resource` tag with the Radius resource ID. To use another version, create a new `mySqlDatabases` resource and move the data to it.
- Every deploy sets the DB instance storage to `mySqlAllocatedStorage`, and RDS can't shrink storage. If storage grows outside Radius, for example with `aws rds modify-db-instance --allocated-storage`, every later deploy of the app fails with `Invalid storage size for engine name mysql and storage type gp3: <value>`, and deleting the app can stop, as described for failed deploys below. To fix it:
  1. Find the largest storage, in GiB, of the `mysql-<hash>` DB instances of every Environment that uses the pack. For example, run `aws rds describe-db-instances --query 'DBInstances[].[DBInstanceIdentifier,AllocatedStorage]' --output table` in each AWS account and Region that those Environments use.
  2. Deploy the pack again with `mySqlAllocatedStorage` set to that size. Add the parameter to the command in [Deploying](#deploying) as a JSON file, because `rad deploy` sends `name=value` as a string, which an integer parameter rejects:

     ```bash
     echo 22 > storage.json
     rad deploy recipe-packs/aws-eks/aws-eks.bicep \
       ... \
       --parameters mySqlAllocatedStorage=@storage.json
     ```

     Deploying the pack again keeps its Environment association, so you don't need `rad env update`.
  3. Deploy the app again. Resource names don't change, so the deploy updates the same DB instance.

  Before you change the value, check how it applies:
  - It applies to every `mySqlDatabases` resource in every Environment that uses the pack. A new instance starts with the value. An instance with more storage fails to deploy, as above, so the value must be at least the largest current size.
  - An instance with less storage grows on its next deploy. RDS [grows MySQL storage by at least 10%](https://docs.aws.amazon.com/AmazonRDS/latest/APIReference/API_ModifyDBInstance.html), so if the value is less than 10% above an instance's storage, that instance grows past the value and its next deploy fails. In that case, use a value at least 10% above the largest current size. After the deploy, check the sizes with the command in step 1.
  - After a storage change, RDS optimizes the storage, and the DB instance status is [`storage-optimization`](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/accessing-monitoring.html) until it ends. This can take 24 hours or more. A deploy that changes the storage again during that time fails with `You can't currently modify the storage ... being optimized`. Every deploy also updates the DB instance for the password and engine version, as described below, even when the storage doesn't change. Before you deploy again, wait until `aws rds describe-db-instances --db-instance-identifier mysql-<hash> --query 'DBInstances[0].DBInstanceStatus'` returns `available`. RDS allows [at most four storage changes per instance in 24 hours](https://aws.amazon.com/about-aws/whats-new/2026/07/amazon-rds-upto-four-storage-modifications-24-hours/).
  - A value equal to an instance's storage sends no storage change.
  - The Recipe doesn't turn on storage autoscaling. If you turn it on outside Radius, raise the value after each time the storage grows.
- The credentials Radius uses for AWS need permission to manage RDS instances, subnet groups, and parameter groups, and to describe the EKS cluster. Delete also needs `rds:CreateDBSnapshot`, because the AWS Cloud Control API takes a final snapshot before it deletes the instance ([radius-project/radius#13565](https://github.com/radius-project/radius/issues/13565)). Without that permission, `rad app delete` retries for about 41 minutes and then fails, and the instance keeps running.
- Delete keeps that final snapshot, named `rds-snapshot-<random>`, and AWS bills its storage until you delete it. The snapshot has the instance's `radapp.io/*` tags. To find it, run `aws rds describe-db-snapshots --db-instance-identifier mysql-<hash> --snapshot-type manual`.
- Redeploying an unchanged app sends updates to AWS. In a live test, they applied the same values and nothing else changed:
  - `ModifyDBInstance`, because RDS never returns `MasterUserPassword` and returns the full engine version (for example `8.4.11`) instead of the major version the Recipe sets. RDS logs a "Reset master credentials" event.
  - `ModifyDBSubnetGroup`, but only when the order of `subnetIds` is different from the order AWS returns.

  The instance update sends only the major version, and RDS then [upgrades an instance to the default minor version](https://docs.aws.amazon.com/AmazonRDS/latest/APIReference/API_ModifyDBInstance.html) if it runs an older one. If AWS makes a later minor version the default, a redeploy can upgrade and restart the database immediately, outside its maintenance window.

  Radius sends these updates because it compares the template with the state AWS returns. For status, see [radius-project/radius#13497](https://github.com/radius-project/radius/issues/13497) (engine version and subnet order) and [radius-project/radius#13455](https://github.com/radius-project/radius/issues/13455) (password).
- A failed deploy can apply part of a change, because Radius updates the parameter group before the DB instance. A `tls` change can fail with `Database instance is not in available state`, after the parameter group has the new `require_secure_transport` value. The `ModifyDBInstance` described above reaches RDS while RDS applies that value. If a `tls` change fails, wait until the DB instance status is `available`, then deploy again.
- After a failed deploy, Radius keeps tracking the AWS resources from the last successful deploy. If it can't tell what the failed deploy created, `rad app delete` stops with `RecipeCleanupInventoryUnavailable`. Fix the cause and deploy the app again, which clears that state, and then delete the app, which deletes the DB instance, the subnet group, and the parameter group. To delete without a successful deploy, run `rad app delete --force`. Radius deletes the resources it tracks and warns about the failed deploy it skipped. Then find any resources left by that deploy with the `radapp.io/resource` tag, as shown in [MySQL on Amazon RDS](#mysql-on-amazon-rds), and delete them yourself.
- Radius v0.62.0 and earlier copy the `password` into the AWS deployment responses they return, which appear in deployment operation results ([radius-project/radius#13457](https://github.com/radius-project/radius/issues/13457)). The Recipe can't avoid this: RDS needs the password, and the Recipe can only send it through that API.

## MongoDB on Amazon DocumentDB

The `Radius.Data/mongoDatabases` Recipe creates a DocumentDB subnet group from `subnetIds`, an encrypted DocumentDB cluster with one-day backups, and one `db.t3.medium` instance. It returns `database`, `endpoint` (`mongodb://<cluster endpoint>:27017`), and the secret `connectionString`. Resource names are `mongo-<hash>`, built the same way as the [MySQL names](#mysql-on-amazon-rds).

### DocumentDB credentials

The administrator username is `radius`. Set the administrator password in the resource's `password` property, from a `@secure()` parameter:

```bicep
@secure()
param mongoPassword string

resource mongo 'Radius.Data/mongoDatabases@2025-08-01-preview' = {
  name: 'mongo'
  properties: {
    environment: environment
    application: app.id
    password: mongoPassword
  }
}
```

Generate the password once, for example with `openssl rand -base64 32 | tr -d '/+='`, keep it with your other app secrets, and pass the same value on every deploy. `password` is marked `x-radius-sensitive`, so Radius encrypts it at rest and redacts it when you read the resource.

The `Radius.Data/mongoDatabases` type that Radius v0.63.0 registers doesn't declare `password`. Radius still passes the property to the Recipe, but stores it as a plain property and returns it on reads, for example in `rad resource show`. Until a Radius release includes the new type, register it from this repository before you set `password`, with `rad resource-type create mongoDatabases --from-file Data/mongoDatabases/mongoDatabases.yaml`. If you already deployed with `password` under the older type, register the new type, change the password, and deploy again, because earlier reads may have shown it.

Without `password`, the Recipe reads the password from the `password` key of a Kubernetes Secret in the Environment's namespace, like the Kubernetes Bicep Recipe does, so one Secret works with both. For a resource name of up to 43 lowercase characters, name the Secret `<resource name>-mongodb-credentials`. Other names are shortened, and a failed deploy names the Secret the Recipe looked for. For a resource named `mongo`:

```bash
(umask 077 && openssl rand -base64 32 | tr -d '/+=\n' >mongo-password)
kubectl create secret generic mongo-mongodb-credentials \
  --namespace <namespace> \
  --from-file=password=mongo-password
rm mongo-password
```

The file keeps the password out of command-line arguments, which other users of the machine can see. It must have no trailing newline, which the Recipe rejects.

Don't put the password in Recipe Pack or Environment parameters, which anyone who can read the pack can see.

- With neither `password` nor the Secret, the deploy fails with `secrets "<Secret name>" not found` and creates nothing in AWS. Set `password`, or create that Secret.
- When `password` is set, even to an empty string, the Recipe uses it and doesn't read the Secret.
- The password must be 8 to 99 printable ASCII characters, without `/`, `@`, `"`, or spaces. DocumentDB's documentation allows 100 characters and spaces, but DocumentDB 8.0 and 5.0 reject both. The Recipe checks the password before it creates any AWS resource, and the error names `password` or the Secret, never the password itself.
- Keep the same password on every deploy. A new value, in `password` or in the Secret, makes the deploy set the new password on the cluster and in `connectionString`, and clients that use the old password fail until they read the new connection string. To move from the Secret to `password`, set `password` to the Secret's value: the Recipe sends the same password to DocumentDB either way.
- The Secret belongs to you. Deleting the app doesn't delete it.

### DocumentDB network access and TLS

The cluster joins the EKS cluster security group, the same way as the MySQL instance, and DocumentDB listens on TCP 27017. Pods need to reach that port, as described in [Network access](#network-access) for 3306.

DocumentDB requires TLS, and its server certificates come from the Amazon RDS certificate authority, which isn't in the default trust stores of operating systems or MongoDB drivers. `connectionString` turns on TLS (`tls=true`) but can't name a CA file, because the path depends on the app's image. Without the CA, the connection fails with a certificate error. Mount `ca.pem` from the `<name>-mongodb-rds-ca` Secret, described in [Amazon RDS CA bundle](#amazon-rds-ca-bundle), and pass it to the driver, for example `tlsCAFile=<path>` as a client option, or for Node.js set `NODE_EXTRA_CA_CERTS=<path>`.

The connection string also sets what DocumentDB needs: `replicaSet=rs0`, `readPreference=secondaryPreferred`, `retryWrites=false`, because DocumentDB doesn't support retryable writes, and `authSource=admin`.

### DocumentDB requirements and limitations

- `database` must be 1 to 63 bytes in UTF-8, without `/`, `\`, `.`, `"`, `$`, spaces, or null characters: DocumentDB's length limit and MongoDB's forbidden characters. The resource type allows other names, because other platforms accept them. The Recipe checks the name with the password, before it creates any AWS resource. DocumentDB creates the database when the app first writes to it.
- DocumentDB implements the MongoDB API, but not all of it. Check [its functional differences](https://docs.aws.amazon.com/documentdb/latest/developerguide/functional-differences.html) before you move an app from the Kubernetes Recipe.
- The cluster has one instance, so it has no failover.
- The cluster runs the engine version that DocumentDB makes the default when the Recipe creates it, 8.0.3 in December 2026. Radius doesn't upgrade it later. The Recipe can't name a version: DocumentDB reads `8.0` as its current default 8.0.x version, so every deploy would send it as a change, and a newer default would make a deploy upgrade the cluster.
- A deploy takes about 10 minutes and a delete about 15. Redeploying an unchanged app makes no change in AWS. Changing the password updates only the cluster.
- After a failed deploy, `rad app delete` stops, because Radius can't tell what the failed deployment created. Fix the cause, deploy the app again, and then delete it. To delete without a successful deploy, use `rad app delete --force`, then check AWS for resources tagged with the Radius resource ID and delete them yourself.
- The credentials Radius uses for AWS need to manage DocumentDB clusters, instances, and subnet groups (the `rds:` IAM actions), describe the EKS cluster, and create the RDS service-linked role on first use. Delete also needs `rds:CreateDBClusterSnapshot`.
- DocumentDB creates the `AWSServiceRoleForRDS` service-linked role with the first cluster in an account that has never had RDS or DocumentDB. That first deploy may fail while AWS creates the role. If it does, deploy again. This is not verified: the test account already had the role.
- Delete keeps a final cluster snapshot named `mongo-<hash>-final-<UTC time>`, with the cluster's `radapp.io/*` tags, and AWS bills its storage until you delete it. To find it, run `aws docdb describe-db-cluster-snapshots --db-cluster-identifier mongo-<hash> --snapshot-type manual`.
- Radius v0.63.0 or later is required: earlier versions can't create DocumentDB clusters.

## RabbitMQ on Amazon MQ

The `Radius.Messaging/rabbitMQ` Recipe ([source](../../Messaging/rabbitMQ/recipes/aws/bicep/aws-mq-rabbitmq.bicep)) creates a private, single-instance Amazon MQ for RabbitMQ 4.3 broker on `mq.m7g.medium`, the smallest instance type that runs RabbitMQ 4. A Kubernetes Pod then declares the resource's queue through the RabbitMQ management API. The Recipe returns `host`, `port`, and `username`, the same values as the Kubernetes Recipe, but an app must handle these differences:

- **TLS.** Amazon MQ accepts AMQP only over TLS, so `port` is `5671` and clients connect with `amqps://`. The broker certificate comes from a public certificate authority, so the default trust store works. A client that connects to the same host and port without TLS fails.
- **Password.** `password` is required. The Kubernetes Recipe generates one when it's omitted, but the AWS Recipe can't, because Amazon MQ sets the broker user's password only when it creates the broker. Without `password`, the deploy fails before any AWS call. The Recipe reads the password from the Kubernetes Secret that the pack's `Radius.Security/secrets` Recipe creates.
- **Queue type.** RabbitMQ 4 on Amazon MQ creates [quorum queues by default](https://docs.aws.amazon.com/amazon-mq/latest/developer-guide/rabbitmq-4.html), so the queue is a quorum queue. A client that declares the same queue with another type, for example `x-queue-type: classic`, fails with `PRECONDITION_FAILED`. A client that declares it durable without a type works.

The broker name is `rabbitmq-<hash>`, where the hash covers the AWS region, the EKS cluster name, the Environment's Kubernetes namespace, and the Radius resource ID, as described for MySQL. Names stay the same across redeploys, so a redeploy updates the same broker.

### RabbitMQ network access

The broker joins the **EKS cluster security group** and gets no other security group. It listens for AMQP on TCP 5671 and serves the management API on TCP 443. It uses one subnet: the first ID of `subnetIds` in sorted order.

**Prerequisite:** every pod that connects to the broker needs to reach it on TCP 5671, and the queue Pod needs TCP 443. The workload table in [Network access](#network-access) applies, with these ports in place of 3306. If the workload can't reach the broker, the deploy still succeeds, and the application fails when it connects. If the queue Pod can't reach it, the queue isn't created, as described below.

### RabbitMQ requirements and limitations

- Use Radius v0.63.0 or later. Earlier versions can't find the broker again on a redeploy, because AWS generates its ID, and they copy the password into the AWS deployment responses ([radius-project/radius#13457](https://github.com/radius-project/radius/issues/13457)).
- `username` must be 2 to 100 ASCII letters, digits, hyphens, periods, and underscores, and can't be `guest` in any case. `password` must be at least 12 characters with at least 4 different characters, without commas, colons, or equals signs. `queue` must be 1 to 255 bytes in UTF-8, without line breaks, and can't start with `amq.`. The Recipe checks these before it creates the broker, and its errors never show the password.
- Don't change `username` or the password in the secret after the broker exists. Amazon MQ creates the user only when it creates the broker, and rejects a later change with `Users cannot be specified in this type of update to RabbitMQ`. The broker keeps its user. Radius v0.63.0 then sends the user again on every later deploy, even after you change the value back, so every later deploy fails. To change the user or the password, delete the app with `rad app delete --force` and deploy it again, which creates a new broker without the old queues and messages.
- Radius sends the user again, and the deploy fails the same way, whenever it can't tell whether the password changed: on the first deploy of an existing broker from a new Radius installation, or after the `radius-aws-fingerprint-key` Secret in the Radius namespace changes. `rad shutdown` and `rad startup` don't keep that Secret, so a control plane restored with them has a new key. Deploy RabbitMQ apps from a Radius installation that keeps its key.
- AWS can't move a broker to another subnet, and Cloud Control rejects a change to `SubnetIds`. If `subnetIds` changes so that another ID sorts first, deploys fail until it sorts first again. Keep that subnet in `subnetIds`.
- Changing `queue` creates the new queue and leaves the old one on the broker with its messages.
- The broker reports ready before the queue is declared, because Radius doesn't wait for the queue Pod. Clients should declare the queue themselves, or retry until it exists.
- The queue Pod retries until it declares the queue, with Kubernetes' restart backoff of up to 5 minutes between tries. It has no deadline, so it never stops in a failed state. If the password in the secret doesn't match the broker, it keeps retrying. To check it, run `kubectl get pods -n <namespace> -l radapp.io/resource=<resource name>`. Kubernetes doesn't restart a Pod it evicts, and after the Pod succeeds it doesn't run again. If the Pod was evicted, or someone deletes the queue later, delete the Pod and deploy again, and Radius creates it again.
- The queue Pod has the broker's management URL. If the broker is deleted outside Radius and a deploy creates a new one, the next deploys fail because Kubernetes can't change the Pod. Delete the Pod and deploy again.
- The first broker in an AWS account creates the [Amazon MQ service-linked role](https://docs.aws.amazon.com/amazon-mq/latest/developer-guide/using-service-linked-roles.html) `AWSServiceRoleForAmazonMQ`. The credentials Radius uses for AWS need `iam:CreateServiceLinkedRole` for `mq.amazonaws.com` until the role exists. With that permission, the first deploy succeeds: Amazon MQ creates the role and then the broker in the same request. The credentials also need to manage Amazon MQ brokers and to create and delete the broker's network interfaces and VPC endpoint, and to describe the EKS cluster.
- In a test, creating a broker took about 10 minutes and deleting it took about 2.

## PostgreSQL on Amazon RDS

The `Radius.Data/postgreSqlDatabases` Recipe, [`aws-rds-postgresql.bicep`](../../Data/postgreSqlDatabases/recipes/aws/bicep/aws-rds-postgresql.bicep), creates a DB subnet group from `subnetIds`, a DB parameter group, and a single-AZ, encrypted, non-public RDS for PostgreSQL 16 instance with `gp3` storage. `size` `S` uses `db.t3.micro`, and `M` and `L` use `db.m5.large`, like the burstable and general-purpose tiers of the Azure Recipe. The storage size is `postgreSqlAllocatedStorage`, 20 GiB by default. It returns `host`, `port` (`5432`), and `database`, the same values as the Kubernetes and Azure Recipes.

Resource names are `postgresql-<hash>`, with the same hash as [MySQL names](#mysql-on-amazon-rds). The parameter group name ends with the major version, `postgresql-<hash>-16`. Changing `eksClusterName` or the Environment's Kubernetes namespace changes the names, so the next deploy creates an empty database, and Radius v0.63.0 and later delete the old one. RDS keeps a final snapshot of it. Move the data before you change either one.

### PostgreSQL network access

The DB instance joins the EKS cluster security group, like MySQL, and RDS listens only on port 5432.

**Prerequisite:** every pod that connects to the database needs to reach the instance on TCP 5432. Either the pod's traffic leaves through a security group that is a member of the cluster security group, or you add an inbound rule to the cluster security group that allows TCP 5432 from the security group the pod's traffic uses. [Network access](#network-access) shows how this applies to each kind of workload. If the workload can't reach port 5432, the deploy still succeeds and the application fails when it connects.

### PostgreSQL settings

- `tls` maps to `rds.force_ssl` in the parameter group: `required` sets `1`, and `optional` sets `0`. Clients that verify the server certificate need the CA bundle in the `<name>-postgresql-rds-ca` Secret, as described in [Amazon RDS CA bundle](#amazon-rds-ca-bundle). `sslmode=require` doesn't verify it, and `verify-full` does.
- `serverSettings` go to the parameter group as they are. The Recipe ignores `rds.force_ssl` and `port` there, without regard to case, as the Azure Recipe ignores its TLS and port settings. A name or value RDS doesn't accept fails the deploy when RDS creates or updates the parameter group, which can be after the subnet group exists. RDS applies a static parameter, such as `shared_preload_libraries`, only when the DB instance restarts, and the Recipe doesn't restart it. A new DB instance starts with every setting.
- `extensions` changes nothing in AWS. RDS lets the administrator create the [extensions it supports](https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-extensions.html), so the application creates each one in its database, as on Azure. An extension that must be preloaded, such as `pg_cron`, also needs `shared_preload_libraries` in `serverSettings` when the DB instance is created. That value replaces the RDS default, so keep `pg_stat_statements` in it.
- `initSql` isn't supported. A nonempty value fails the deploy before the Recipe creates any AWS resource. Run the SQL from the application.

### PostgreSQL requirements and limitations

- `database`, `username`, and `password` must meet the RDS for PostgreSQL rules. The Recipe checks them before it creates any AWS resource, and a failed check lists every invalid value:
  - `database` and `username`: 1 to 63 characters. Both start with a letter, contain only letters, digits, and underscores, and can't be a word RDS reserves, in any case. RDS reserves most PostgreSQL keywords, such as `select`, `user`, and `system`, and `admin`, `public`, `template0`, `rdsadmin`, and other RDS role names. Keywords added in recent PostgreSQL versions, such as `json`, are allowed. A `username` also can't start with a lowercase `pg_`.
  - RDS accepts letters outside ASCII, such as `é`, and rejects other characters outside ASCII, such as `€`. The Recipe can't tell them apart, so it leaves them to RDS. RDS rejects such a value after the Recipe creates the subnet group and parameter group, and `rad app delete` leaves both groups.
  - `password`: 8 to 128 printable ASCII characters, without `/`, `"`, `@`, or spaces.
- The PostgreSQL major version is 16, the same as the Azure and Kubernetes Recipes.
- AWS can't change `database` or `username` after the DB instance exists (`DBName` and `MasterUsername` are create-only), so keep both the same. A deploy with a new value fails with Cloud Control's `NotUpdatableException`, and the Recipe doesn't replace the instance. For another database or an app login, create it from the app with the master login, or move the data to a new `postgreSqlDatabases` resource.
- Storage that grows outside Radius blocks every later deploy, the same way as for MySQL. Follow the [MySQL steps](#requirements-and-limitations) with `postgreSqlAllocatedStorage` and the `postgresql-<hash>` DB instances.
- The credentials Radius uses for AWS need permission to manage RDS instances, subnet groups, and parameter groups, to describe the EKS cluster, and `rds:CreateDBSnapshot`, for the same reason as for MySQL.
- The first RDS DB instance in an account needs the `AWSServiceRoleForRDS` service-linked role. [AWS says](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAM.ServiceLinkedRoles.html) RDS creates it when you create a DB instance, and the credentials Radius Canvas grants allow that. This wasn't tested in an account without the role. If the first deploy in a new account fails with an error about the service-linked role, deploy again, or create the role first with `aws iam create-service-linked-role --aws-service-name rds.amazonaws.com`.
- Delete keeps a final snapshot, named `rds-snapshot-<random>`, with the instance's `radapp.io/*` tags. AWS bills its storage until you delete it. To find it, run `aws rds describe-db-snapshots --db-instance-identifier postgresql-<hash> --snapshot-type manual`.
- Radius v0.62.0 and earlier copy the `password` into deployment operation results, as described for MySQL ([radius-project/radius#13457](https://github.com/radius-project/radius/issues/13457)).

### PostgreSQL testing

Pull requests check what the Recipe compiles to, its input checks, and the pack entry with `Data/postgreSqlDatabases/test/assert-aws-recipe.sh`. The rules were measured with 1,041 `CreateDBInstance` calls that couldn't create an instance, listed in the pull request. The Recipe was tested by hand on an EKS cluster with Radius v0.63.0 and the deploy permissions Radius Canvas grants: create in 12 minutes, a pod connecting with TLS to `database` while plaintext was refused, `serverSettings` applied, the app creating `pg_trgm`, `tls: optional` allowing plaintext, and an unchanged redeploy that made only read calls to AWS. Delete took 9 minutes and left only the final snapshot.

## Redis on Amazon ElastiCache Serverless

The `Radius.Data/redisCaches` Recipe, [`aws-elasticache-redis.bicep`](../../Data/redisCaches/recipes/aws/bicep/aws-elasticache-redis.bicep), creates an ElastiCache Serverless cache with the Valkey 8 engine, which speaks the Redis protocol. Valkey costs less than Redis OSS on ElastiCache Serverless and bills at least 100 MB of data instead of 1 GB. The cache endpoint uses the subnets in `subnetIds`. It returns `host`, `port` (`6379`), and the `url` secret `rediss://<host>:6379`, the same keys as the Kubernetes Recipe.

The cache name is `redis-<hash>`, with the same hash as [MySQL names](#mysql-on-amazon-rds). Changing `eksClusterName` or the Environment's Kubernetes namespace changes the name, so the next deploy creates an empty cache, and Radius v0.63.0 and later delete the old one without a snapshot.

- ElastiCache Serverless encrypts every connection, so clients must use TLS. Clients that read `url` get TLS from the `rediss` scheme. Clients that take `host` and `port` must turn on TLS themselves. The server certificate is issued by Amazon. In a live test, `redis-cli` in `redis:7-alpine` trusted it with the image's CA bundle.
- The cache has no password, like the Kubernetes Recipe, so there is no `accessKey` secret. Any client that can reach the endpoint can read and write every key. A password would have to come from the Recipe, and Bicep can only generate one that changes on every deploy.
- `size` doesn't change the cache. ElastiCache Serverless scales with use and bills for the data stored and the requests served.
- The credentials Radius uses for AWS need permission to manage ElastiCache Serverless caches and their tags, to describe the EKS cluster, and `ec2:CreateVpcEndpoint` and `ec2:CreateTags`, because ElastiCache creates the cache endpoint in the VPC with the caller's credentials. The first cache in an account also needs `iam:CreateServiceLinkedRole` for the ElastiCache service-linked role.
- The first ElastiCache cache in an account needs the `AWSServiceRoleForElastiCache` service-linked role. This wasn't tested for a Serverless cache in an account without the role. In the test account, ElastiCache created the role during the first deploy of a node-based cache, and that deploy succeeded. If the first deploy fails with `ServiceLinkedRoleNotFoundFault`, [the error `CreateServerlessCache` returns without the role](https://docs.aws.amazon.com/AmazonElastiCache/latest/APIReference/API_CreateServerlessCache.html), deploy again, or create the role first with `aws iam create-service-linked-role --aws-service-name elasticache.amazonaws.com`.
- The cache endpoint takes at most one subnet per Availability Zone, unlike an RDS subnet group. If `subnetIds` has two subnets in one zone, for example a public and a private subnet, the deploy fails with `Invalid subnetIds: <subnet> is in the same availability zone as <subnet>` and creates nothing.
- AWS can't change a cache's subnets. To move a cache to other subnets, delete the app and deploy it again.
- Delete takes no final snapshot.

### Redis clients and commands

The same `host`, `port`, and `url` work on every platform, but commands don't always behave the same. The Kubernetes Recipe runs a standalone Redis server. ElastiCache Serverless speaks the [Redis Cluster protocol](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/wwe-troubleshooting.html), so an app that works with the Kubernetes Recipe can fail on AWS:

- Use a client in cluster mode, such as `RedisCluster` in redis-py, `Redis.Cluster` in ioredis, or `ClusterClient` in go-redis. AWS supports only cluster-mode clients on Serverless. In a live test, `redis-cli` without cluster mode ran single-key commands, but don't rely on that.
- Multi-key commands, such as `MGET` and `MSET`, transactions (`MULTI`/`EXEC`), and Lua scripts must use keys in one hash slot. Otherwise they fail with `CROSSSLOT`. A hash tag puts keys in one slot: `{user1}:cart` and `{user1}:profile` hash only `user1`. For example, `MGET foo bar` fails, and `MGET {app}:foo {app}:bar` works.
- There is only database `0`, so `SELECT` with another database fails.

### Redis network access

The cache joins the EKS cluster security group, like the MySQL DB instance. The endpoint listens on port 6379, and on 6380 for reads from replicas. Some cluster clients connect to both ports for every new connection, even when the app doesn't read from replicas.

**Prerequisite:** every pod that connects to the cache needs to reach it on TCP 6379 and 6380. Either the pod's traffic leaves through a security group that is a member of the cluster security group, which [allows all traffic between its members](https://docs.aws.amazon.com/eks/latest/userguide/sec-group-reqs.html), or you add an inbound rule to the cluster security group that allows both ports from the security group the pod's traffic uses. That security group's outbound rules must also allow both ports. [Network access](#network-access) shows how this applies to each kind of workload. If the workload can't reach the cache, the deploy still succeeds and the application fails when it connects.

### Redis testing

Pull requests check what the Recipe compiles to and the pack entry with `Data/redisCaches/test/assert-aws-recipe.sh`, and the test app's connection probe with `make test-redis-connection-integration`. `make test-redis-cluster-commands` runs the commands in [Redis clients and commands](#redis-clients-and-commands) against a local three-node Valkey 8 cluster with TLS: same-slot multi-key commands, transactions, and scripts work through a cluster client, and cross-slot ones fail with `CROSSSLOT`. It checks the Redis Cluster rules that AWS says Serverless follows, not Serverless itself. The live test below used `redis-cli` without cluster mode and only one key per command. The Recipe was tested by hand on an EKS cluster with Radius v0.63.0 and the deploy permissions Radius Canvas grants: create in 6 minutes, the test app's probe passing with `url` over TLS, plaintext getting no answer, and an unchanged redeploy that made only read calls to AWS. Delete took 5 minutes and left nothing.

## SQL Server on Amazon RDS

The `Radius.Data/sqlServerDatabases` Recipe, [`aws-rds-sqlserver.bicep`](../../Data/sqlServerDatabases/recipes/aws/bicep/aws-rds-sqlserver.bicep), creates a DB subnet group from `subnetIds`, a DB parameter group, and a single-AZ, encrypted, non-public RDS for SQL Server 2022 Express edition instance, `db.t3.micro`, with `gp3` storage. The storage size is `sqlServerAllocatedStorage`, 20 GiB by default. It returns `host`, `port` (`1433`), and `database`, the same values as the Azure Recipe.

Resource names are `sqlserver-<hash>`, with the same hash as [MySQL names](#mysql-on-amazon-rds). The parameter group name ends with the major version, `sqlserver-<hash>-1600`. Changing `eksClusterName` or the Environment's Kubernetes namespace changes the names, so the next deploy creates an empty database, and Radius v0.63.0 and later delete the old one. RDS keeps a final snapshot of it. Move the data before you change either one.

RDS for SQL Server can't create a database, so the Recipe also creates a Kubernetes Pod in the Environment's namespace that creates `database` with `sqlcmd` if it doesn't exist, and a Secret, `sqlserver-<hash>-admin`, that gives the Pod the administrator password. It is a Pod, not a Job, because Radius can't delete Jobs.

- Radius v0.63.0 doesn't wait for Kubernetes resources that a Recipe creates. The deploy reports success before the Pod runs, and before the database exists. It still reports success if the Pod can't create the database. The Pod usually finishes within a few minutes of the DB instance, mostly spent pulling the `mcr.microsoft.com/mssql/server:2022-latest` image, which includes `sqlcmd`. In a live test, it finished 2 minutes after the DB instance was available. Applications should retry their first connection.
- The image has no arm64 build, so the Pod runs only on amd64 Linux nodes. On a cluster without one, the Pod stays pending and the database isn't created.
- The Pod needs the same network access as the application, below. Until it succeeds, it restarts with growing waits of up to 5 minutes, with no deadline. Once you fix the cause, such as a missing security group rule, it creates the database on its next try, with no redeploy. In a test where the cause was fixed outside Radius, the Pod finished about 30 seconds later.
- To check the database step, run `kubectl get pods -n <namespace> -l radapp.io/resource=<resource name>`. `Completed` means the database exists. `Error`, `CrashLoopBackOff`, `ImagePullBackOff`, or `Pending` means it doesn't yet. To see why, run `kubectl logs -n <namespace> <pod> --previous`, where `<pod>` is `sqlserver-<hash>-db-<hash>`, or `kubectl describe pod` for a Pod that never started. If the Pod is gone, for example after an eviction, deploy the app again to recreate it.
- The Pod connects with TLS but doesn't verify the server certificate, because the image has no RDS CA bundle.
- A new `database` gets a new Pod, and Radius deletes the old one. The deploy creates the new database and keeps the old one.
- `username` is the RDS master username, which AWS can't change after the DB instance exists (`MasterUsername` is create-only), so keep it the same. A deploy with a new `username` fails with Cloud Control's `NotUpdatableException`, and the Recipe doesn't replace the instance. For an app login with another name, create it from the app with the master login, or move the data to a new `sqlServerDatabases` resource.
- Changing `password` changes the RDS administrator password and the Secret, but doesn't run the Pod again.

### SQL Server network access

The DB instance joins the EKS cluster security group, like MySQL, and RDS listens only on port 1433.

**Prerequisite:** every pod that connects to the database, including the Recipe's Pod, needs to reach the instance on TCP 1433. Either the pod's traffic leaves through a security group that is a member of the cluster security group, or you add an inbound rule to the cluster security group that allows TCP 1433 from the security group the pod's traffic uses. [Network access](#network-access) shows how this applies to each kind of workload. If the workload can't reach port 1433, the deploy still succeeds and the application fails when it connects.

### SQL Server transport

The parameter group sets `rds.force_ssl` to `1`, so RDS accepts only encrypted connections, like Azure SQL Database. RDS server certificates are issued by the Amazon RDS certificate authority, which clients don't trust by default. Clients that verify the server certificate, which recent SQL Server drivers do by default, need the CA bundle in the `<name>-sqlserver-rds-ca` Secret, as described in [Amazon RDS CA bundle](#amazon-rds-ca-bundle).

### SQL Server requirements and limitations

- `database`, `username`, and `password` must meet these rules. The Recipe checks them before it creates any resource, and a failed check lists every invalid value:
  - `database`: 1 to 123 characters, because SQL Server adds a suffix to name the database's log file, and `username`: 1 to 128 characters. Both start with an ASCII letter and contain only ASCII letters, digits, and underscores. `database` can't be `master`, `model`, `msdb`, `tempdb`, or `rdsadmin`. `username` can't be a word RDS reserves, in any case: the [T-SQL reserved keywords](https://learn.microsoft.com/sql/t-sql/language-elements/reserved-keywords-transact-sql), such as `select` and `user`, and `dbo`, `guest`, `information_schema`, `public`, `rdsa`, `sys`, and `sysadmin`. It also can't be `sa` or `rdsadmin`, the names of logins that already exist.
  - `password`: 8 to 128 printable ASCII characters, without `/`, `"`, `@`, or spaces.
- Storage that grows outside Radius blocks every later deploy, the same way as for MySQL. Follow the [MySQL steps](#requirements-and-limitations) with `sqlServerAllocatedStorage` and the `sqlserver-<hash>` DB instances.
- The credentials Radius uses for AWS need permission to manage RDS instances, subnet groups, and parameter groups, to describe the EKS cluster, and `rds:CreateDBSnapshot`, for the same reason as for MySQL. The credentials Radius uses for Kubernetes need to manage Pods and Secrets in the namespace.
- The first RDS DB instance in an account needs the `AWSServiceRoleForRDS` service-linked role. [AWS says](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAM.ServiceLinkedRoles.html) RDS creates it when you create a DB instance, and the credentials Radius Canvas grants allow that. This wasn't tested in an account without the role. If the first deploy in a new account fails with an error about the service-linked role, deploy again, or create the role first with `aws iam create-service-linked-role --aws-service-name rds.amazonaws.com`.
- Delete keeps a final snapshot, named `rds-snapshot-<random>`, with the instance's `radapp.io/*` tags. AWS bills its storage until you delete it. To find it, run `aws rds describe-db-snapshots --db-instance-identifier sqlserver-<hash> --snapshot-type manual`.
- Radius v0.62.0 and earlier copy the `password` into deployment operation results, as described for MySQL ([radius-project/radius#13457](https://github.com/radius-project/radius/issues/13457)).

### SQL Server testing

Pull requests check what the Recipe compiles to, its input checks, and the pack entry with `Data/sqlServerDatabases/test/assert-aws-recipe.sh`. The reserved usernames were measured with `CreateDBInstance`. The Recipe was tested by hand on an EKS cluster with Radius v0.63.0 and the deploy permissions Radius Canvas grants: create in 21 minutes, the Pod creating `database` on its first try, a pod connecting with encryption, and an unchanged redeploy that made only read calls to AWS and kept the Pod. A new `database` and `password` created a new database with a new Pod, kept the old database, and reset the administrator password. Delete took 7 minutes and left only the final snapshot.

## Search on Amazon OpenSearch Service

The `Radius.AI/search` Recipe, [`aws-opensearch.bicep`](../../AI/search/recipes/aws/bicep/aws-opensearch.bicep), creates an OpenSearch Service domain running OpenSearch 2.19 on one `t3.small.search` node with `searchVolumeSize` GiB of `gp3` storage, 10 by default, in the first subnet of `subnetIds`. The domain encrypts data at rest and between nodes, and accepts only HTTPS with TLS 1.2 or 1.3 and forward-secret ciphers (`Policy-Min-TLS-1-2-PFS-2023-10`). A client that supports only TLS 1.2 without forward secrecy can't connect. AWS changes a domain's TLS policy in place, usually without a blue/green deployment. It returns `awsIamPolicy` and:

| Property | Value |
| --- | --- |
| `endpoint` | The domain's `https://` URL |
| `region` | The Environment's AWS Region |

The domain name is `search-<hash>`, with the same hash as [MySQL names](#mysql-on-amazon-rds). Changing `eksClusterName` or the Environment's Kubernetes namespace changes the name, so the next deploy creates an empty domain, and Radius v0.63.0 and later delete the old one, with its indexes, without a snapshot. Before you change either one, [take a manual snapshot](https://docs.aws.amazon.com/opensearch-service/latest/developerguide/managedomains-snapshots.html) and restore it into the new domain.

### Search access

OpenSearch Service has no API keys, so the AWS Recipe returns no `apiKey` secret. Instead, apps sign each request with AWS credentials and `region` ([SigV4](https://docs.aws.amazon.com/opensearch-service/latest/developerguide/request-signing.html), service `es`), which most OpenSearch clients support:

- The domain's access policy allows the account and leaves the decision to IAM, so only principals whose own policy allows `es:ESHttp*` on the domain get in.
- `awsIamPolicy` allows the HTTP methods on this domain only. A `Radius.Compute/containers` resource that connects to the search resource gets it on its role through [EKS Pod Identity](#aws-credentials-for-containers), so its pods can call the domain and others can't.
- An app written for the Azure Recipe's `apiKey` and the Azure AI Search API doesn't work against OpenSearch. Both platforms return `endpoint`, but the APIs differ.
- A pod that is denied can keep getting `403` after its role gets access, for example when you add the connection to a running app. In a live test, a pod stayed denied for at least 3 minutes, and restarting it, which gets new credentials, fixed it.
- `awsIamPolicy` and `region` are new in the `Radius.AI/search` Resource Type. Radius drops a Recipe output that the registered type doesn't declare, and the type Radius v0.63.0 registers has neither, so connected containers get no access and no `CONNECTION_SEARCH_REGION`. Until a Radius release includes them, register the type from this repository with `rad resource-type create --from-file AI/search/search.yaml`.

### Search network access

The domain joins the EKS cluster security group, like the MySQL DB instance, and the endpoint listens only on HTTPS.

**Prerequisite:** every pod that connects to the domain needs to reach it on TCP 443. Either the pod's traffic leaves through a security group that is a member of the cluster security group, or you add an inbound rule to the cluster security group that allows TCP 443 from the security group the pod's traffic uses. [Network access](#network-access) shows how this applies to each kind of workload. If the workload can't reach the domain, the deploy still succeeds and the application fails when it connects.

### Search requirements and limitations

- A single node has no replica: when it restarts, for example during a service software update, the domain is unavailable.
- Creating the domain took 21 minutes in a live test, and deleting it took 16.
- The credentials Radius uses for AWS need permission to manage OpenSearch Service domains (`es:*Domain*`, `es:DescribeDomainChangeProgress`, `es:AddTags`, `es:ListTags`, `es:RemoveTags`) and to describe the EKS cluster. OpenSearch Service creates the domain's network interfaces with its service-linked role. The first VPC domain in an account needs `iam:CreateServiceLinkedRole` to create that role.
- The first Search deploy in an account that never had a VPC OpenSearch domain fails with `Before you can proceed, you must enable a service-linked role to give Amazon OpenSearch Service permissions to access your VPC.` OpenSearch Service creates the `AWSServiceRoleForAmazonOpenSearchService` role during that call, but doesn't wait for it. Nothing else is left behind. Deploy again, and the domain is created. To avoid the failed deploy, create the role first with `aws iam create-service-linked-role --aws-service-name opensearchservice.amazonaws.com`.
- Delete takes no final snapshot.

### Search testing

Pull requests check what the Recipe compiles to and the pack entry with `AI/search/test/assert-aws-recipe.sh`. The Recipe was tested by hand on an EKS cluster with Radius v0.63.0, the deploy permissions Radius Canvas grants, and the `Radius.AI/search` type from this repository: create in 21 minutes, and a connected container indexing and searching a document with SigV4-signed requests. A container without the connection and unsigned requests got `403`. An unchanged redeploy made only read calls to AWS. Delete took 16 minutes and left nothing. A separate check created a domain through Cloud Control with only the permissions Radius Canvas grants, in an account without the service-linked role: the first create failed as described in [Search requirements and limitations](#search-requirements-and-limitations), and the second created the domain in 18 minutes.

## AWS credentials for containers

The `Radius.Compute/containers` Recipe deploys the same Kubernetes resources as the Kubernetes Recipe. It also gives each containers resource its own AWS identity through [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html):

1. An IAM role named `radius-app-<name>-<hash>`, with the permissions boundary, under the boundary's IAM path. For example, the boundary `arn:aws:iam::123456789012:policy/radius/apps/my-repo/my-env/radius-app-boundary-my-repo-my-env` puts the roles under `/radius/apps/my-repo/my-env/`. The hash keeps role names unique across clusters, namespaces, and Radius installations in one account. Its trust policy allows only the Pod Identity service, for this cluster, namespace, and service account.
2. A Pod Identity association between the role and a service account named `radius-app-<name>`.
3. The service account, and the Deployment running as it. The Deployment waits for the association, because a pod started before it gets no credentials.

EKS gives the pods short-lived credentials for the role. No access keys are stored. An [AWS SDK version that supports EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-minimum-sdk.html) finds them through its default credential chain, before the node's instance role. An older SDK may not use Pod Identity. Depending on the SDK, it may fail to find credentials, or use the node's instance role if the pod can reach the instance metadata service (IMDS).

The role's permissions come from connections. An AWS Resource Type whose resources apps reach with IAM credentials declares a read-only `awsIamPolicy` string property. Its value is a JSON IAM policy document with a `Statement` array, scoped to the resource its Recipe created. The containers Recipe parses that string, so an object value fails the deploy. It copies the statements of every connected resource into one inline policy named `connections`, and doesn't turn `awsIamPolicy` into an environment variable. See [Contributing Resource Types and Recipes](../../docs/contributing/contributing-resource-types-recipes.md#aws-iam-permissions-for-connected-containers). A role without such connections gets a policy that denies everything. Removing a connection removes its statements on the next deploy, and running pods see policy changes within seconds.

The boundary caps what any statement can grant. Create it before you deploy the pack. Because the roles share the boundary's path, the credentials Radius uses can be limited to roles under that path that have a boundary from the same path. Radius Canvas creates the boundary and that limit during environment setup. The pack requires the boundary. For containers that need no AWS credentials, use the Kubernetes Recipe.

### Container requirements and limitations

- The cluster needs the [EKS Pod Identity Agent](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-agent-setup.html) add-on, which EKS Auto Mode includes. Without it, the deploy succeeds and pods get no credentials. Pod Identity works only for Linux pods on EC2 nodes. Pods on Fargate or Windows nodes get no credentials.
- The credentials Radius uses for AWS need to create, read, update, tag, and delete roles under the boundary's path with the boundary attached, pass them to `pods.eks.amazonaws.com`, and manage Pod Identity associations. AWS Cloud Control also reads each role by name without its path, so they need `iam:GetRole` on `role/radius-app-*` too.
- AWS can't move a role to another path. If you point the pack at a boundary under another path, the next deploy creates a new role for each containers resource, moves its association to it, and then deletes the old role. The credentials Radius uses need permission to delete roles under the old path. Without it, the deploy fails with `RecipeGarbageCollectionFailed` after the new roles are in place, and Radius keeps tracking the old roles, so the next deploy and `rad app delete` try again. Without an association, no pod can assume an old role, but it keeps its permissions until it's deleted. To list the old roles, run `aws iam list-roles --path-prefix <old path>`. Changing the boundary's name or content under the same path keeps the roles.
- Each containers resource uses one role and one association, even without AWS connections. Default quotas allow 1,000 roles per account and 5,000 associations per cluster.
- Pod Identity doesn't isolate pods from the node's instance role. Unless the nodes restrict IMDS, a pod can still get the node role's credentials, and [AWS says](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html) it may reach the credentials of other pods' roles on the same node. Pods with `hostNetwork: true` always reach IMDS. To keep pods to their own role, require IMDSv2 with a hop limit of 1 on the nodes and don't run app pods on the host network.
- Radius v0.62.0 and earlier fail when they redeploy a Pod Identity association.

## Object storage on Amazon S3

The `Radius.Storage/objectStorage` Recipe creates one S3 general purpose bucket in the Environment's Region. The bucket blocks public access, has ACLs turned off, and encrypts objects with S3 managed keys (SSE-S3). The Recipe returns no keys. A container connected to the resource gets permission to list the bucket and to read, write, and delete its objects, including multipart uploads, through its own IAM role. See [AWS credentials for containers](#aws-credentials-for-containers).

| Property | Value |
| --- | --- |
| `protocol` | `s3` |
| `containerName` | The bucket name |
| `endpoint` | `https://s3.<region>.amazonaws.com` |
| `region` | The Environment's AWS Region |

The Azure and Kubernetes Recipes serve the Azure Blob API instead, so an app that runs on both needs an S3 client for this Recipe and can tell them apart by `protocol`.

The bucket is named `objectstorage-<hash>-<account-id>-<region>-an`, in the account's [account regional namespace](https://docs.aws.amazon.com/AmazonS3/latest/userguide/gpbucketnamespaces.html). Only that account can create a bucket with its suffix, so no other account can take the name before the first deploy or after a delete. The hash covers the EKS cluster name, the Environment's Kubernetes namespace, and the Radius resource ID, like the MySQL names. S3 bucket names are global, so the Recipe can't use the developer's `containerName`. It returns the bucket name as `containerName` instead.

### Object storage requirements and limitations

- The Environment needs a `Radius.Storage/objectStorage` type that declares `region` and `awsIamPolicy`. Radius saves only the properties the type declares, so with an older type the deploy succeeds and connected containers get no permission for the bucket. Radius v0.63.0 and earlier register an older type; until a Radius release includes the new one, register it from this repository with `rad resource-type create --from-file Storage/objectStorage/objectStorage.yaml`.
- S3 has no account regional namespace in Middle East (Bahrain), `me-south-1`, and Middle East (UAE), `me-central-1`. In those Regions the deploy fails before any AWS call.
- Changing `containerName` doesn't change the bucket. Changing `eksClusterName` or the Environment's Kubernetes namespace does change its name: the next deploy creates an empty bucket and then deletes the old one. While the old bucket has objects, that delete fails the same way as `rad app delete` below, and the deploy fails with `RecipeGarbageCollectionFailed`. Radius keeps tracking the old bucket, and the next deploy and `rad app delete` try again. To keep the objects, copy them to the new bucket first, for example with `aws s3 sync s3://<old bucket> s3://<new bucket>`, then empty the old bucket and deploy again.
- S3 deletes only empty buckets, and Radius doesn't empty a bucket before it deletes it. While the bucket has objects, `rad app delete` retries for about 41 minutes and then fails with `RecipeDeletionFailed` and `The bucket you tried to delete is not empty`. The bucket and its objects stay, and Radius keeps tracking the `objectStorage` resource. To delete it, empty the bucket, for example with `aws s3 rm s3://<bucket> --recursive`, and run the delete again.
- The credentials Radius uses for AWS need permission to create, read, update, tag, and delete S3 buckets.
- The role permissions cover the object API that most apps use. They don't include object tagging, ACLs, versions, or bucket settings. For example, an upload that sets tags fails with `AccessDenied`.

## Models on Amazon Bedrock

The `Radius.AI/models` Recipe creates no AWS resource. Bedrock serves models on demand, so the Recipe returns the model to call and the permission to call it. A container connected to the resource can call that one model through its own IAM role. See [AWS credentials for containers](#aws-credentials-for-containers).

| Property | Value |
| --- | --- |
| `model` | `modelsBedrockModelId` |
| `endpoint` | `https://bedrock-runtime.<region>.amazonaws.com` |
| `region` | The Environment's AWS Region |

The type's default model, `gpt-5-mini`, isn't on Bedrock. The pack's `modelsBedrockModelId` sets the model for every `models` resource, and the Recipe returns it as `model`, replacing the developer's value. `modelVersion` isn't used, because Bedrock IDs include the version. Apps call the model with a Bedrock Runtime client, such as the [Converse API](https://docs.aws.amazon.com/bedrock/latest/userguide/conversation-inference.html), with `model` as the model ID. The Recipe returns no API key, so apps that read `secrets.apiKey` need changes to run on AWS.

`modelsBedrockModelId` is a model ID, such as `amazon.nova-micro-v1:0`, or the ID of a system-defined [inference profile](https://docs.aws.amazon.com/bedrock/latest/userguide/inference-profiles-support.html), such as `us.amazon.nova-2-lite-v1:0`. The Recipe grants:

- For a model ID, `bedrock:InvokeModel` and `bedrock:InvokeModelWithResponseStream` on the model in the Environment's Region.
- For a profile ID, the same actions on the profile in the Environment's Region, and on the model in any Region, only through that profile. A profile sends requests to the Regions of its geography, or to any commercial Region for a `global` profile.

The default, `global.amazon.nova-2-lite-v1:0`, is an Amazon model's global profile. It can be called only from the source Regions on the [model card](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-amazon-nova-2-lite.html), which don't include every Region, such as `sa-east-1`. Its requests can run in any commercial Region. For an Environment in another Region, or to keep requests in one geography, set a geographic profile, such as `eu.amazon.nova-2-lite-v1:0`, or a model that runs in the Environment's Region.

### Model requirements and limitations

- The Environment needs a `Radius.AI/models` type that declares `region` and `awsIamPolicy`. Radius saves only the properties the type declares, so with an older type the deploy succeeds and connected containers get no permission to call the model. Radius v0.63.0 and earlier register an older type; until a Radius release includes the new one, register it from this repository with `rad resource-type create --from-file AI/models/models.yaml`.
- The model must be available to the account in the Environment's Region, directly or through the profile. [Many models are available by default](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html), including Amazon models. A third-party model subscribes through AWS Marketplace on its first call, which needs `aws-marketplace:Subscribe`. The app's role doesn't have it, so make the first call with another principal. Anthropic models earlier than Claude Opus 4.7 also need a one-time use case form. Without access, the deploy succeeds and the app's calls fail with `AccessDeniedException`.
- If the Environment's Region can't call the model or profile, the deploy succeeds and the app's calls fail.
- The Recipe recognizes profile IDs by the prefixes `global`, `us`, `eu`, `apac`, `jp`, `au`, and `ca`. An ID with another prefix gets the grant for a model ID, and calls through it fail with `AccessDeniedException`. Application inference profiles, which have ARNs, and GovCloud `us-gov` profiles aren't supported. The pack builds ARNs only in the `aws` partition.
- `modelsBedrockModelId` must contain only letters, digits, `.`, `-`, `:`, and `_`. Any other value, such as a wildcard or an ARN, fails the deploy before any AWS call.

## Dapr

The `Radius.Dapr` types use the Kubernetes Recipes. They deploy Dapr components on the EKS cluster, and not AWS managed services. The `Radius.Compute/containers` Recipe adds the Dapr sidecar annotations as the Kubernetes Recipe does, so containers can use these components. The cluster must have the Dapr control plane, for example from the [Dapr Helm chart](https://docs.dapr.io/operations/hosting/kubernetes/kubernetes-deploy/). This pack does not install Dapr. See [Prerequisite: Dapr](../kubernetes/README.md#prerequisite-dapr) for the development Redis default and secret read access.

The EKS `Radius.Compute/containers` Recipe runs each container with its own ServiceAccount, `radius-app-<lowercase container resource name>`, and not `default`. The Dapr sidecar reads Kubernetes secrets with this ServiceAccount. When you follow [Secret Read Access](../../Dapr/secretStores/README.md#secret-read-access), add one RoleBinding subject for each consumer ServiceAccount. For example, a container resource named `backend` uses `radius-app-backend`. Do not bind the Role to `default`, because the EKS containers do not use it.

CI has no AWS account, so these entries are not tested on EKS. Nightly tests deploy the same Recipes on a local cluster through the Kubernetes pack.

## Deploying

Create and configure the Environment first. `rad env create` needs the Kubernetes namespace to exist:

```bash
kubectl create namespace <namespace>

rad env create default \
  --kubernetes-namespace <namespace>

rad env update default \
  --aws-account-id <account-id> \
  --aws-region <region>
```

Deploy the Recipe Pack into that existing Environment, supplying only Recipe parameters:

```bash
rad deploy recipe-packs/aws-eks/aws-eks.bicep \
  --environment default \
  --parameters eksClusterName=<cluster-name> \
  --parameters subnetIds=<subnet-id>,<subnet-id> \
  --parameters routesGatewayName=<gateway-name> \
  --parameters containerImagesRegistry=<registry-path> \
  --parameters appPermissionsBoundaryArn=<boundary-arn>
```

Finally, associate the pack with the Environment:

```bash
rad env update default \
  --recipe-packs aws-eks
```

## Testing

Every pull request deploys and activates this pack on a local cluster, and checks that the pack passes exactly the parameters the MySQL Recipe declares, and that `mySqlAllocatedStorage` sets the DB instance storage. It also deploys the MySQL Recipe from the pull request with invalid values and checks that they fail before any AWS call. CI has no AWS account, so the nightly tests don't deploy the AWS Recipes. Pull requests compile the containers Recipe, and check that the pack passes exactly its parameters and that the pods run as the service account of their Pod Identity association. They also evaluate the object storage and models Recipes, and check their outputs, bucket names, IAM grants, and pack parameters. They compile the MongoDB Recipe and check its names, result, pack parameters, and that `password` becomes the DocumentDB password. They also deploy it with a missing Secret, invalid passwords in `password` and in the Secret, and both set, to check that bad values fail before any AWS change and that `password` wins over the Secret.

The containers Recipe was tested by hand on an EKS cluster through a Radius edge build, with deploy credentials limited the way Radius Canvas limits them: create, unchanged redeploy, and delete. Each pod got its own role and could reach only its connected S3 bucket, and a container without connections was denied. An empty or malformed `appPermissionsBoundaryArn` failed before any AWS call, and IAM refused to create roles for a boundary under another repository's path.

The MongoDB Recipe was tested by hand through Radius v0.63.0 against an EKS cluster's private subnets and security group: create, unchanged redeploy, password change, a redeploy with an invalid password, and delete. A pod on the cluster wrote and read a document through `connectionString` with the RDS CA bundle, and failed with a certificate error without it. CloudTrail showed no AWS change on an unchanged redeploy. Delete removes the cluster, instance, and subnet group, and keeps the final snapshot.

The object storage and models Recipes were tested by hand on an EKS cluster with Radius v0.63.0 and deploy credentials limited the way Radius Canvas limits them. A pod connected to both read, wrote, listed, and deleted objects, including a multipart upload, and called the model, with no stored keys. It couldn't list other buckets or call another model, and a pod without connections could use neither. An unchanged redeploy sent no change to AWS. Delete of a bucket with objects failed as described in [Object storage requirements and limitations](#object-storage-requirements-and-limitations); after emptying the bucket, delete removed it, and a new deploy created a bucket with the same name.

The MySQL Recipe was tested by hand against an EKS cluster's subnets and security group: create, unchanged redeploy, and delete through Radius. Delete removes the instance, subnet group, parameter group, and automated backups. It keeps the final snapshot described in [Requirements and limitations](#requirements-and-limitations).

Pull requests evaluate the RabbitMQ Recipe for sample inputs and check the broker, the queue Pod, and the pack parameters. They also deploy it with invalid values and check that they fail before any AWS call. The RabbitMQ Recipe was tested by hand on an EKS cluster through Radius v0.63.0: create, unchanged redeploy, an AMQP connection from a pod, and delete.
