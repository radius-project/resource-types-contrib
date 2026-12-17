const { execFileSync } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { setTimeout: pause } = require('node:timers/promises');
const { containers, suffix } = require('./ownership');

const bus = 'messagebus';
const vault = 'secretstore';
const files = 'file-entry-storage-binding';
const notifications = 'notification-storage';
const services = ['gateway', 'file-service', 'computervision', 'notification'];
const expectedText = Buffer.from('The submitted picture probably contains a cat');
const uuid = '[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}';
class PictureError extends Error {}

function requireCheck(ok, message) {
  if (!ok) throw new PictureError(message);
}

function bindings(env) {
  const { GROUP, SUBSCRIPTION, AZURE_RG, ACA_ENV, ACR, PULL_ID, FILE_IDENTITY, NOTIFICATION_IDENTITY,
    BUS_IDENTITY, VAULT_IDENTITY, STORAGE_ACCOUNT, BUS_NAMESPACE, VAULT_NAME } = env;
  const names = [GROUP, AZURE_RG, ACA_ENV, FILE_IDENTITY, NOTIFICATION_IDENTITY, BUS_IDENTITY, VAULT_IDENTITY,
    STORAGE_ACCOUNT, BUS_NAMESPACE, VAULT_NAME];
  requireCheck(names.every(n => typeof n === 'string' && /^[a-z0-9][a-z0-9_.-]*$/i.test(n)) &&
    new RegExp(`^${uuid}$`, 'i').test(SUBSCRIPTION) && /^[a-z0-9]{5,50}\.azurecr\.io$/.test(ACR), 'Invalid platform inputs.');
  const base = `/subscriptions/${SUBSCRIPTION}/resourceGroups/${AZURE_RG}/providers`;
  const identityPrefix = `${base}/Microsoft.ManagedIdentity/userAssignedIdentities/`;
  const pull = PULL_ID?.split('/').pop();
  requireCheck(pull && /^[a-z0-9_-]+$/i.test(pull) && PULL_ID.toLowerCase() === (identityPrefix + pull).toLowerCase() &&
    new Set([pull, FILE_IDENTITY, NOTIFICATION_IDENTITY, BUS_IDENTITY, VAULT_IDENTITY].map(n => n.toLowerCase())).size === 5,
  'Supply five distinct, dedicated identities in the platform group.');
  const prefix = `/planes/radius/local/resourceGroups/${GROUP}/providers`;
  const owner = {
    environmentId: `${prefix}/Radius.Core/environments/demo`,
    applicationId: `${prefix}/Radius.Core/applications/picture-analysis`,
  };
  const consumers = (...ids) => Object.fromEntries(ids.map(id => [id, `${prefix}/Radius.Compute/containers/${id}`]));
  const blob = (componentName, containerName, app, identityName, decodeBase64) => ({
    ...owner, componentName, bindingId: `${prefix}/Radius.Dapr/blobBindings/${componentName}`, consumers: consumers(app),
    accountName: STORAGE_ACCOUNT, containerName, identityName, decodeBase64,
  });
  return {
    reservedDaprEnvironmentId: `${base}/Microsoft.App/managedEnvironments/${ACA_ENV}`,
    acrLoginServer: ACR, acrPullIdentityId: PULL_ID, allowHttpRoutes: false, externalIngressContainerId: '',
    daprBlobBindings: [blob(files, 'file-entry', 'file-service', FILE_IDENTITY, true),
      blob(notifications, notifications, 'notification', NOTIFICATION_IDENTITY, false)],
    daprStore: {
      ...owner, componentName: vault, storeId: `${prefix}/Radius.Dapr/secretStores/${vault}`,
      consumers: consumers('computervision'), vaultName: VAULT_NAME, identityName: VAULT_IDENTITY,
    },
    daprPubSub: {
      ...owner, componentName: bus, brokerId: `${prefix}/Radius.Dapr/pubSubBrokers/${bus}`,
      consumers: consumers('gateway', 'computervision', 'notification'), namespaceName: BUS_NAMESPACE, identityName: BUS_IDENTITY,
      topics: {
        'message-received': { publishers: ['gateway'], subscribers: ['computervision'] },
        'notification-received': { publishers: ['computervision'], subscribers: ['notification'] },
      },
    },
  };
}

function az(args, deadline = Infinity) {
  const timeout = Math.min(30000, deadline - Date.now());
  requireCheck(timeout > 0, 'Read-only verification deadline exceeded.');
  try {
    const output = execFileSync('az', [...args, '--subscription', process.env.SUBSCRIPTION, '--only-show-errors', '-o', 'json'],
      { encoding: 'utf8', stdio: 'pipe', timeout, killSignal: 'SIGKILL', maxBuffer: 8 * 1024 * 1024 });
    return JSON.parse(output);
  } catch {
    throw new PictureError(args[0] === 'storage' ? 'Blob read failed. Check access and versions.' : 'Azure inventory read failed.');
  }
}

function list(id, version = '2025-01-01', deadline) {
  const page = az(['rest', '--method', 'get', '--url', `${id}?api-version=${version}`], deadline);
  requireCheck(Array.isArray(page.value) && !page.nextLink, 'Incomplete inventory.');
  return page.value;
}

function checkIsolation(components, apps, routes, platform, empty, clientId) {
  const environmentId = platform.reservedDaprEnvironmentId;
  requireCheck(!routes.length && apps.every(a => a.properties?.environmentId || a.properties?.managedEnvironmentId),
    'Unexpected routes or incomplete app inventory.');
  const local = apps.filter(a => (a.properties.environmentId ?? a.properties.managedEnvironmentId).toLowerCase() === environmentId.toLowerCase());
  if (empty) {
    requireCheck(!components.length && !local.length, 'Reserve an empty ACA environment. Never adopt an existing name.');
    return;
  }
  requireCheck(local.length === 4 && components.length === 4, 'Unexpected application or component count.');
  const { applicationId, environmentId: envId } = platform.daprStore;
  const run = { c: { rg: environmentId.split('/providers/')[0] }, appId: applicationId, envId,
    prefix: applicationId.split('/Radius.Core/')[0] };
  const base = `${run.c.rg}/providers`;
  const approved = [...platform.daprBlobBindings, platform.daprPubSub, platform.daprStore];
  let gateway;
  for (const id of services) {
    const app = local.find(a => a.properties.configuration.dapr?.appId === id);
    const p = app?.properties;
    const name = `ca-${suffix(run, containers, id)}`;
    const identities = [platform.acrPullIdentityId, ...approved.filter(b => Object.hasOwn(b.consumers, id))
      .map(b => `${base}/Microsoft.ManagedIdentity/userAssignedIdentities/${b.identityName}`)];
    const actual = Object.keys(app?.identity?.userAssignedIdentities ?? {}).map(value => value.toLowerCase());
    requireCheck(app?.name === name && app.id.toLowerCase() === `${base}/Microsoft.App/containerApps/${name}`.toLowerCase() &&
      actual.length === identities.length && identities.every(value => actual.includes(value.toLowerCase())) &&
      p.configuration.dapr.enabled && p.configuration.dapr.appPort === 8080 && p.provisioningState === 'Succeeded' &&
      p.latestRevisionName && p.latestRevisionName === p.latestReadyRevisionName, 'Expected four owned, ready Dapr apps.');
    const ingress = p.configuration.ingress;
    if (id === 'gateway') {
      requireCheck(ingress?.external === false && ingress.allowInsecure === false && ingress.targetPort === 8080 &&
        ingress.fqdn.startsWith(`${app.name}.internal.`) && /^[a-z0-9.-]+\.azurecontainerapps\.io$/.test(ingress.fqdn),
      'Gateway must be private.');
      gateway = ingress.fqdn;
    } else requireCheck(!ingress, 'Unexpected listener on a worker.');
  }
  for (const binding of approved) {
    const component = components.find(c => c.name === binding.componentName);
    requireCheck(component?.id.toLowerCase() === `${environmentId}/daprComponents/${binding.componentName}`.toLowerCase() &&
      JSON.stringify(component.properties.scopes?.toSorted()) === JSON.stringify(Object.keys(binding.consumers).sort()),
    'Unexpected component owner or scope.');
    const p = component.properties;
    const metadata = Object.fromEntries(p.metadata.map(m => [m.name, m.value]));
    const [type, settings] = binding.bindingId ? ['bindings.azure.blobstorage', {
      accountName: binding.accountName, containerName: binding.containerName, decodeBase64: String(binding.decodeBase64),
      disableEntityManagement: 'true',
    }] : binding.storeId ? ['secretstores.azure.keyvault', { vaultName: binding.vaultName }] :
      ['pubsub.azure.servicebus.topics', {
        namespaceName: `${binding.namespaceName}.servicebus.windows.net`, disableEntityManagement: 'true',
        allowedTopics: 'message-received,notification-received', protectedTopics: 'message-received,notification-received',
        publishingScopes: 'computervision=notification-received;gateway=message-received;notification=',
        subscriptionScopes: 'computervision=message-received;gateway=;notification=notification-received',
      }];
    settings.azureClientId = clientId(`${base}/Microsoft.ManagedIdentity/userAssignedIdentities/${binding.identityName}`);
    requireCheck(p.componentType === type && p.version === 'v1' && !p.ignoreErrors && !p.secrets?.length &&
      new RegExp(`^${uuid}$`, 'i').test(settings.azureClientId) && p.metadata.length === Object.keys(settings).length &&
      Object.entries(settings).every(([key, value]) => metadata[key] === value), 'Component settings or identity differ from the approval.');
  }
  return gateway;
}

function checkQueues(topics, subscribers) {
  const required = { 'message-received': 'computervision', 'notification-received': 'notification' };
  let drained = true;
  requireCheck(topics.length === 2 && Object.keys(required).every(name => topics.some(t =>
    t.name === name && t.properties.status === 'Active' && t.properties.subscriptionCount === 1 &&
    t.properties.countDetails.scheduledMessageCount === 0)), 'Require two active, isolated topics.');
  for (const [topic, subscriber] of Object.entries(required)) {
    const rows = subscribers(topic);
    const sub = rows[0]?.properties;
    requireCheck(rows.length === 1 && rows[0].name === subscriber && sub.status === 'Active' &&
      !sub.requiresSession && !sub.forwardTo && !sub.forwardDeadLetteredMessagesTo,
    'Expected active, non-forwarding subscriptions for the two receivers.');
    requireCheck(sub.countDetails?.deadLetterMessageCount === 0 && sub.countDetails.transferDeadLetterMessageCount === 0,
      'Dead-lettered messages or missing delivery counters.');
    const counts = [sub.messageCount, sub.countDetails.activeMessageCount, sub.countDetails.transferMessageCount];
    requireCheck(counts.every(n => Number.isSafeInteger(n) && n >= 0), 'Invalid delivery counters.');
    if (counts.some(n => n > 0)) drained = false;
  }
  return drained;
}

function queues(env, deadline) {
  const topics = `/subscriptions/${env.SUBSCRIPTION}/resourceGroups/${env.AZURE_RG}/providers/Microsoft.ServiceBus/namespaces/${env.BUS_NAMESPACE}/topics`;
  return checkQueues(list(topics, '2024-01-01', deadline), topic => list(`${topics}/${topic}/subscriptions`, '2024-01-01', deadline));
}

function inspect(env, empty, deadline) {
  const platform = bindings(env);
  const id = platform.reservedDaprEnvironmentId;
  const host = checkIsolation(list(`${id}/daprComponents`, undefined, deadline),
    list(`/subscriptions/${env.SUBSCRIPTION}/providers/Microsoft.App/containerApps`, undefined, deadline),
    list(`${id}/httpRouteConfigs`, '2025-07-01', deadline), platform, empty,
    identity => az(['rest', '--method', 'get', '--url', `${identity}?api-version=2023-01-31`, '--query', 'properties.clientId'], deadline));
  if (!deadline) requireCheck(queues(env), 'The dedicated subscriptions are not empty.');
  return host;
}

function checkBlobs(files, notes, extension) {
  requireCheck(files.length <= 1 && notes.length <= 1, 'Ambiguous evidence: multiple outputs.');
  if (files.length) requireCheck(new RegExp(`^${uuid}\\.${extension}$`).test(files[0].name), 'Unexpected original file name.');
  if (notes.length) requireCheck(new RegExp(`^${uuid}$`).test(notes[0].name), 'Unexpected notification name.');
  return files.length === 1 && notes.length === 1;
}

async function verify(input, host, inventory, download, post, drained) {
  const extension = path.extname(input).slice(1).toLowerCase();
  requireCheck(['png', 'jpg', 'jpeg'].includes(extension) && fs.statSync(input).size <= 1024 * 1024, 'Use a small JPG or PNG.');
  const original = fs.readFileSync(input);
  requireCheck(original.length > 0 && inventory().every(blobs => blobs.length === 0), 'Require empty, dedicated containers.');
  const response = await post(`https://${host}/api/v1.0/Gateway`, {
    method: 'POST', redirect: 'error', signal: AbortSignal.timeout(30000), headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ fileName: `${randomUUID()}.${extension}`, base64: original.toString('base64') }),
  });
  requireCheck(response.status === 202 && (await response.arrayBuffer()).byteLength === 0, 'Unconfirmed submission.');
  const end = Date.now() + 180000;
  let versions;
  while (Date.now() < end) {
    const [images, notes] = inventory(end);
    const current = JSON.stringify([images, notes]);
    requireCheck(!versions || versions === current, 'Output inventory changed while waiting for delivery.');
    if (checkBlobs(images, notes, extension)) {
      if (!versions) {
        requireCheck(download('file-entry', images[0], end).equals(original), 'Original bytes differ.');
        requireCheck(download(notifications, notes[0], end).equals(expectedText), 'Notification differs.');
        versions = current;
      }
      // A binding can write before the handler returns and Service Bus settles the delivery.
      if (drained(end)) {
        requireCheck(JSON.stringify(inventory(end)) === versions, 'Output inventory changed.');
        return;
      }
    }
    await pause(Math.min(5000, Math.max(0, end - Date.now())));
  }
  throw new PictureError(versions ? 'Delivery did not drain in time.' : 'Timed out waiting for both outputs.');
}

async function main([mode, input]) {
  const env = process.env;
  if (mode === 'prepare' && !input) {
    inspect(env, true);
    const parameters = Object.fromEntries(Object.entries(bindings(env)).map(([key, value]) => [key, { value }]));
    console.log(JSON.stringify({ parameters }));
    return;
  }
  requireCheck(mode === 'verify' && input, 'Expected prepare or verify FILE.');
  const host = inspect(env, false);
  const storage = ['--account-name', env.STORAGE_ACCOUNT, '--auth-mode', 'login'];
  const inventory = deadline => ['file-entry', notifications].map(name => az(['storage', 'blob', 'list', ...storage,
    '--container-name', name, '--num-results', '2', '--query', '[].{name:name,etag:properties.etag}'], deadline));
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'picture-check-'));
  try {
    await verify(input, host, inventory, (container, blob, deadline) => {
      requireCheck(blob.etag, 'Missing blob version.');
      const file = path.join(dir, container);
      az(['storage', 'blob', 'download', ...storage, '--container-name', container, '--name', blob.name,
        '--if-match', blob.etag, '--no-progress', '--file', file], deadline);
      return fs.readFileSync(file);
    }, fetch, deadline => {
      if (!queues(env, deadline)) return false;
      requireCheck(inspect(env, false, deadline) === host, 'Platform changed while checking the submission.');
      return true;
    });
    console.log('Private submission, original bytes and notification verified in the isolated run.');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

if (require.main === module) main(process.argv.slice(2)).catch(error => {
  const verify = process.argv[2] === 'verify';
  const reason = error instanceof PictureError ? error.message : 'Could not verify the input, response or platform data.';
  console.error(`${verify ? 'Verification' : 'Preparation'} failed: ${reason}${verify ? ' Do not replay an uncertain POST.' : ''}`);
  process.exitCode = 1;
});

module.exports = { bindings, checkIsolation, checkQueues, verify };
