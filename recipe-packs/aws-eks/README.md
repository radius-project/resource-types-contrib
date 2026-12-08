# AWS EKS Recipe Pack

This folder contains the **AWS EKS Recipe Pack**, a collection of Recipes that provision Radius Resource Types on AWS, running containers on Amazon Elastic Kubernetes Service (EKS). Deploying the pack creates only a reusable `Radius.Core/recipePacks` resource. Create and configure the target Radius Environment separately, then associate the pack with it.

| File | Description |
| --- | --- |
| `aws-eks.bicep` | Recipe Pack wiring the Bicep recipes for the AWS-provisioned and Kubernetes types. |

## Recipes in this pack

| Resource Type | Kind | Source |
| --- | --- | --- |
| `Radius.Data/mySqlDatabases` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/mysqldatabases` (Amazon RDS for MySQL) |
| `Radius.Compute/containers` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/containers` (Kubernetes Deployment with an EKS Pod Identity role) |
| `Radius.Storage/objectStorage` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/objectstorage` (Amazon S3 bucket) |
| `Radius.AI/models` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/models` (Amazon Bedrock model, no AWS resource) |
| `Radius.Compute/persistentVolumes` | Bicep | `ghcr.io/radius-project/kube-recipes/persistentvolumes` |
| `Radius.Data/sqlServerDatabases` | Bicep | `ghcr.io/radius-project/aws-eks-recipes/sqlserverdatabases` (Amazon RDS for SQL Server, Express edition) |
| `Radius.Security/secrets` | Bicep | `ghcr.io/radius-project/kube-recipes/secrets` |
| `Radius.Compute/routes` | Bicep | `ghcr.io/radius-project/kube-recipes/routes` |
| `Radius.Compute/containerImages` | Bicep | `ghcr.io/radius-project/kube-recipes/containerimages` |

Each AWS Recipe's source is in `recipes/aws/bicep/` under its Resource Type, for example [`Data/mySqlDatabases/recipes/aws/bicep/aws-rds-mysql.bicep`](../../Data/mySqlDatabases/recipes/aws/bicep/aws-rds-mysql.bicep) and [`Compute/containers/recipes/aws/bicep/aws-eks-containers.bicep`](../../Compute/containers/recipes/aws/bicep/aws-eks-containers.bicep). More AWS-backed Resource Types will be added to this pack.

## Parameters

| Parameter | Description |
| --- | --- |
| `eksClusterName` | Name of the EKS cluster that runs the application. AWS Recipes attach their services to the cluster security group; see [Network access](#network-access) for what the workload needs. |
| `subnetIds` | Comma-separated subnet IDs in the cluster VPC for the AWS Recipes, for example `subnet-0abc,subnet-0def`. Use subnets that span at least two Availability Zones, with at most one subnet per zone; private subnets are recommended. A JSON array string is also accepted. |
| `sqlServerAllocatedStorage` | Storage in GiB for every `Radius.Data/sqlServerDatabases` DB instance. Optional; defaults to `20`, the minimum. Change it only after storage grows outside Radius, as described for [SQL Server](#sql-server-requirements-and-limitations). |
| `mySqlAllocatedStorage` | Storage in GiB for every `Radius.Data/mySqlDatabases` DB instance. Optional; defaults to `20`, the minimum. Change it only after storage grows outside Radius, as described in [Requirements and limitations](#requirements-and-limitations). |
| `routesGatewayName` | Name of the existing Kubernetes Gateway resource that `Radius.Compute/routes` attach to. |
| `routesGatewayNamespace` | Namespace of the Gateway resource for `Radius.Compute/routes`. Defaults to `default`. |
| `containerImagesRegistry` | Registry path (e.g. `ghcr.io/my-org`) that `Radius.Compute/containerImages` pushes built images to. |
| `containerImagesRegistrySecretName` | Name of the Kubernetes Secret holding registry credentials for `Radius.Compute/containerImages`. Optional; leave empty for an unauthenticated registry. |
| `appPermissionsBoundaryArn` | ARN of the IAM managed policy that is the permissions boundary of the roles that `Radius.Compute/containers` creates. The roles go under the policy's IAM path. See [AWS credentials for containers](#aws-credentials-for-containers). |
| `modelsBedrockModelId` | Amazon Bedrock model ID or inference profile ID that every `Radius.AI/models` resource uses. Optional; defaults to `global.amazon.nova-2-lite-v1:0`. See [Models on Amazon Bedrock](#models-on-amazon-bedrock). |

The AWS region and account come from the Environment's AWS provider, not from the pack.

## MySQL on Amazon RDS

The `Radius.Data/mySqlDatabases` Recipe creates a DB subnet group from `subnetIds`, a DB parameter group, and a single-AZ, encrypted, non-public `db.t3.micro` RDS for MySQL instance with `gp3` storage. The storage size is `mySqlAllocatedStorage`, 20 GiB by default. It returns `host`, `port` (`3306`), and `database`, the same values as the Kubernetes Recipe, so one application definition works on every platform.

Resource names are `mysql-<hash>`, where the hash covers the EKS cluster name, the Environment's Kubernetes namespace, and the Radius resource ID. Radius resource IDs repeat across installations, so the namespace keeps apps in different namespaces on the same cluster apart. Names stay the same across redeploys, including from a new Radius installation that targets the same namespace. Two Environments that share a cluster, a namespace, and resource IDs share one database, the same way their Kubernetes resources would collide. The parameter group name also ends with the version without the dot, for example `mysql-<hash>-84`, because AWS can't change a parameter group's family. A group left behind by a failed deploy doesn't block a deploy of another version, but Radius doesn't track it ([radius-project/radius#13065](https://github.com/radius-project/radius/issues/13065)), so delete it yourself. To list a resource's parameter groups, run the command below. Any group that the DB instance doesn't use is left over.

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

The Recipe maps the resource's `tls` property to the parameter group's `require_secure_transport` (`required` sets `1`, `optional` sets `0`). The instance is not publicly accessible. RDS server certificates are issued by the Amazon RDS certificate authority, so clients that verify the server certificate need the [RDS CA bundle](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html).

### Requirements and limitations

- `database`, `username`, and `password` must meet the RDS for MySQL rules. The Recipe checks them before it creates any AWS resource, and a failed check lists every invalid value:
  - `database`: 1 to 64 characters, and `username`: 1 to 32 characters. Both start with an ASCII letter, contain only ASCII letters, digits, and underscores, and can't be a word RDS reserves, in any case. RDS accepts other letters in a database name, but the Recipe rejects them. RDS reserves most MySQL reserved words, such as `select` and `table`, and `innodb`, `mysql`, `rdsadmin`, and `rdsrepladmin`. The Kubernetes Recipe accepts some values that the AWS Recipe rejects, such as `app-db`.
  - `password`: 8 to 41 printable ASCII characters, without `/`, `"`, `@`, or spaces.
- `version` maps to the RDS engine version and the `mysql<version>` parameter group family. Use `8.4`, the default. `5.7` and `8.0` run on [RDS Extended Support](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/extended-support.html), which AWS bills separately.
- Changing `version` after the database exists is not supported. The deploy fails when RDS updates the DB instance, with `The AllowMajorVersionUpgrade flag must be present when upgrading to a new major version` for a later version, or `Cannot upgrade mysql from <current> to <requested>` for an earlier one. The DB instance doesn't change, but the Recipe has already created a parameter group for the requested version, and it stays in AWS. Change `version` back and deploy again before you delete the app, as described for failed redeploys below, then delete that parameter group yourself. It has the `radapp.io/resource` tag with the Radius resource ID. To use another version, create a new `mySqlDatabases` resource and move the data to it.
- Every deploy sets the DB instance storage to `mySqlAllocatedStorage`, and RDS can't shrink storage. If storage grows outside Radius, for example with `aws rds modify-db-instance --allocated-storage`, every later deploy of the app fails with `Invalid storage size for engine name mysql and storage type gp3: <value>`. Radius then loses track of the AWS resources, as described for failed redeploys below. To fix it:
  1. Find the largest storage, in GiB, of the `mysql-<hash>` DB instances of every Environment that uses the pack. For example, run `aws rds describe-db-instances --query 'DBInstances[].[DBInstanceIdentifier,AllocatedStorage]' --output table` in each AWS account and Region that those Environments use.
  2. Deploy the pack again with `mySqlAllocatedStorage` set to that size. Add the parameter to the command in [Deploying](#deploying) as a JSON file, because `rad deploy` sends `name=value` as a string, which an integer parameter rejects:

     ```bash
     echo 22 > storage.json
     rad deploy recipe-packs/aws-eks/aws-eks.bicep \
       ... \
       --parameters mySqlAllocatedStorage=@storage.json
     ```

     Deploying the pack again keeps its Environment association, so you don't need `rad env update`.
  3. Deploy the app again. Resource names don't change, so the deploy updates the same DB instance and Radius tracks the AWS resources again.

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
- After a failed redeploy, Radius loses track of the AWS resources ([radius-project/radius#13065](https://github.com/radius-project/radius/issues/13065)). If you delete the app before a successful deploy, `rad app delete` succeeds but leaves the DB instance, the subnet group, and the parameter group. Deploy the app successfully before you delete it.
- Radius v0.62.0 and earlier copy the `password` into the AWS deployment responses they return, which appear in deployment operation results ([radius-project/radius#13457](https://github.com/radius-project/radius/issues/13457)). The Recipe can't avoid this: RDS needs the password, and the Recipe can only send it through that API.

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

The parameter group sets `rds.force_ssl` to `1`, so RDS accepts only encrypted connections, like Azure SQL Database. RDS server certificates are issued by the Amazon RDS certificate authority, which clients don't trust by default. Clients that verify the server certificate, which recent SQL Server drivers do by default, need the [RDS CA bundle](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html).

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
- AWS can't move a role to another path. If you point the pack at a boundary under another path, the next deploy creates a new role for each containers resource and moves its association to it. Radius doesn't delete the old roles ([radius-project/radius#13065](https://github.com/radius-project/radius/issues/13065)). Without an association, no pod can assume them, but they keep their permissions until you delete them. To list them, run `aws iam list-roles --path-prefix <old path>`. Changing the boundary's name or content under the same path keeps the roles.
- Each containers resource uses one role and one association, even without AWS connections, because Radius doesn't delete resources that a Recipe stops creating. Default quotas allow 1,000 roles per account and 5,000 associations per cluster.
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
- Changing `containerName` doesn't change the bucket. A new name would make the next deploy create another bucket, and Radius wouldn't delete the old one or its objects ([radius-project/radius#13065](https://github.com/radius-project/radius/issues/13065)).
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

Every pull request deploys and activates this pack on a local cluster, and checks that the pack passes exactly the parameters the MySQL Recipe declares, and that `mySqlAllocatedStorage` sets the DB instance storage. It also deploys the MySQL Recipe from the pull request with invalid values and checks that they fail before any AWS call. CI has no AWS account, so the nightly tests don't deploy the AWS Recipes. Pull requests compile the containers Recipe, and check that the pack passes exactly its parameters and that the pods run as the service account of their Pod Identity association. They also evaluate the object storage and models Recipes, and check their outputs, bucket names, IAM grants, and pack parameters.

The containers Recipe was tested by hand on an EKS cluster through a Radius edge build, with deploy credentials limited the way Radius Canvas limits them: create, unchanged redeploy, and delete. Each pod got its own role and could reach only its connected S3 bucket, and a container without connections was denied. An empty or malformed `appPermissionsBoundaryArn` failed before any AWS call, and IAM refused to create roles for a boundary under another repository's path.

The object storage and models Recipes were tested by hand on an EKS cluster with Radius v0.63.0 and deploy credentials limited the way Radius Canvas limits them. A pod connected to both read, wrote, listed, and deleted objects, including a multipart upload, and called the model, with no stored keys. It couldn't list other buckets or call another model, and a pod without connections could use neither. An unchanged redeploy sent no change to AWS. Delete of a bucket with objects failed as described in [Object storage requirements and limitations](#object-storage-requirements-and-limitations); after emptying the bucket, delete removed it, and a new deploy created a bucket with the same name.

The MySQL Recipe was tested by hand against an EKS cluster's subnets and security group: create, unchanged redeploy, and delete through Radius. Delete removes the instance, subnet group, parameter group, and automated backups. It keeps the final snapshot described in [Requirements and limitations](#requirements-and-limitations).
