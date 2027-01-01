#!/usr/bin/env node
const { az, check, config, eq, get, list, record, wait } = require('./platform');

const api = '2025-07-01';

async function caller(c) {
  const job = await get(c.jobId, api);
  const { configuration, environmentId, provisioningState, template } = job.properties;
  const { manualTriggerConfig: manual, identitySettings } = configuration;
  check(eq(job.id, c.jobId) && eq(environmentId, c.environmentId) && provisioningState === 'Succeeded' &&
    configuration.triggerType === 'Manual' && configuration.replicaRetryLimit === 0 &&
    configuration.replicaTimeout > 0 && configuration.replicaTimeout <= 150 &&
    manual.parallelism === 1 && manual.replicaCompletionCount === 1 &&
    template.containers.length === 1 && template.containers[0].name === 'check' && template.containers[0].image === c.probeImage &&
    !template.initContainers?.length && !template.volumes?.length && !configuration.secrets?.length &&
    !template.containers[0].env?.length &&
    job.identity.type === 'UserAssigned' && Object.keys(job.identity.userAssignedIdentities).length === 1 &&
    eq(Object.keys(job.identity.userAssignedIdentities)[0], c.pullId) &&
    identitySettings?.length === 1 && eq(identitySettings[0].identity, c.pullId) && identitySettings[0].lifecycle === 'None',
  'Unexpected probe job, image, retry policy or identity.');
  const runs = await list(`${c.jobId}/executions`, api);
  check(runs.every(r => ['Succeeded', 'Failed', 'Stopped'].includes(r.properties.status)), 'Reconcile prior probe executions.');
}

async function runProbe(c, app, revision, mode, args) {
  check(/^ca-[a-f0-9]{16}$/.test(app) && revision.startsWith(`${app}--`) && /^[a-z0-9-]+$/.test(revision) &&
    (['fixture', 'voting', 'dapr-submit', 'dapr-read'].includes(mode) ||
      (mode === 'tcp' && c.tcp && ['6379,9000', '6380,9000', '9000', ''].includes(args.join(',')))), 'Invalid private probe inputs.');
  await caller(c);
  const id = `${c.base}/Microsoft.App/containerApps/${app}`;
  const resource = await get(id);
  const { configuration, latestRevisionName, latestReadyRevisionName, environmentId } = resource.properties;
  const host = `${app}.internal.${c.domain}`;
  check(eq(resource.id, id) && eq(environmentId, c.environmentId) &&
    latestRevisionName === revision && latestReadyRevisionName === revision, 'Private probe target changed.');
  const ingress = configuration.ingress;
  if (mode === 'tcp') {
    const mappings = ingress ? [ingress, ...(ingress.additionalPortMappings ?? [])] : [];
    check((args.length ? ingress?.transport === 'tcp' && ingress.fqdn === host : ingress == null) &&
      mappings.length === args.length && mappings.every((entry, i) => entry.external === false &&
        entry.targetPort === Number(args[i]) && entry.exposedPort === (args[i] === '9000' ? 9000 : Number(args[i]) + 10000)),
    'TCP mapping or private target changed.');
  } else {
    check(ingress?.external === false && ingress.allowInsecure === false && ingress.fqdn === host &&
      ingress.targetPort === 8080, 'Private probe target changed.');
  }
  const argv = ['/opt/check/validation/verify.js', mode, `${mode === 'tcp' ? 'tcp' : 'https'}://${host}/`, ...args];
  const body = { containers: [{ name: 'check', image: c.probeImage, command: ['node'], args: argv, resources: { cpu: 1, memory: '2Gi' } }] };
  // One start only, including for Voting and order submission. A timeout is not a safe retry.
  const run = await az('rest', '--method', 'post', '--url', `${c.jobId}/start?api-version=${api}`,
    '--headers', 'Content-Type=application/json', '--body', JSON.stringify(body));
  check(run.name?.startsWith(`${c.job}-`) && /^[a-z0-9-]+$/.test(run.name), 'Unconfirmed private job start.');
  record('probe started', { mode, execution: run.name, revision });
  await wait('private probe', async () => {
    const result = await get(`${c.jobId}/executions/${run.name}`, api);
    const { status, template } = result.properties;
    if (['Running', 'Processing', 'Pending', 'Starting'].includes(status)) return false;
    const [container] = template.containers;
    check(result.name === run.name && status === 'Succeeded' && template.containers.length === 1 &&
      container.image === c.probeImage && container.command?.length === 1 && container.command[0] === 'node' &&
      JSON.stringify(container.args) === JSON.stringify(argv), 'Probe failed or execution did not match.');
    return true;
  }, 150);
  record('probe verified', { mode, execution: run.name, revision });
}

if (require.main === module) {
  const [app, target, marker, generation, revision] = process.argv.slice(2);
  const c = config(process.env);
  c.domain = process.env.ACA_DOMAIN;
  runProbe(c, app, revision, 'fixture', [target, marker, generation]).then(() => {
    console.log('Fixture verified');
  }).catch(() => {
    console.error('Private fixture verification failed. Check execution evidence before continuing.');
    process.exitCode = 1;
  });
}

module.exports = { caller, runProbe };
