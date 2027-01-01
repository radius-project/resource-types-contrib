const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const { setTimeout: pause } = require('node:timers/promises');

const execute = promisify(execFile);
const { SUBSCRIPTION, AZURE_RG, ACA_ENV, ACA_PROBE } = process.env;
const base = `/subscriptions/${SUBSCRIPTION}/resourceGroups/${AZURE_RG}/providers`;
const environment = `${base}/Microsoft.App/managedEnvironments/${ACA_ENV}`;
const sameId = (a, b) => typeof a === 'string' && a.toLowerCase() === b.toLowerCase();

class TransientReadError extends Error {}

function checkScope() {
  if (![SUBSCRIPTION, AZURE_RG, ACA_ENV].every(s => /^[a-z0-9][a-z0-9_.-]*$/i.test(s ?? ''))) {
    throw new Error('Set SUBSCRIPTION, AZURE_RG and ACA_ENV for the validation run.');
  }
}

// Never propagate CLI stderr, response bodies, or arguments containing workload settings.
async function read(tool, args, deadline, text = false) {
  const timeout = Math.min(30000, deadline - Date.now());
  if (timeout <= 0) throw new Error('Observation deadline exceeded.');
  try {
    const { stdout } = await execute(tool, args, { env: process.env, timeout, killSignal: 'SIGKILL', maxBuffer: 4 * 1024 * 1024 });
    return text ? stdout : JSON.parse(stdout);
  } catch (error) {
    const reason = error.killed ? 'timeout' : error instanceof SyntaxError ? 'invalid JSON' : `exit ${error.code}`;
    if (error.killed || /\b(connection (reset|refused)|unexpected EOF|timed out|i\/o timeout|service unavailable|bad gateway|gateway timeout)\b/i.test(error.stderr ?? '')) {
      throw new TransientReadError(`${tool} ${args[0]} read failed (${reason}).`);
    }
    throw new Error(`${tool} ${args[0]} read failed (${reason}). Check access and the selected scope.`);
  }
}

const arm = (id, deadline, version = '2025-01-01') => read('az', ['rest', '--subscription', SUBSCRIPTION, '--method', 'get',
  '--url', `${id}?api-version=${version}`, '--only-show-errors', '-o', 'json'], deadline);

function matches(container, expected) {
  const vars = container?.env ?? [];
  return container?.name === 'web' && container.image === expected.image &&
    Object.entries({ TARGET: expected.target, MARKER: expected.marker, MODE: expected.mode }).every(([name, value]) =>
      vars.filter(v => v.name === name).length === 1 && vars.some(v => v.name === name && v.value === value));
}

async function current(deadline, appId = process.env.APP_ID) {
  checkScope();
  const appName = appId?.split('/').pop();
  if (!/^ca-[a-z0-9]+$/.test(appName) || !sameId(appId, `${base}/Microsoft.App/containerApps/${appName}`)) {
    throw new Error('Set APP_ID to the recorded fixture app in the selected resource group.');
  }
  const app = await arm(appId, deadline);
  const p = app.properties;
  const ingress = p.configuration.ingress;
  const revision = p.latestRevisionName;
  if (!sameId(app.id, appId) || !sameId(p.environmentId ?? p.managedEnvironmentId, environment) ||
      p.configuration.activeRevisionsMode !== 'Single' ||
      !revision?.startsWith(`${appName}--`) || !/^[a-z0-9-]+$/.test(revision) ||
      (ingress && (ingress.external !== false || ingress.allowInsecure !== false || ingress.targetPort !== 8080 ||
        !ingress.fqdn?.startsWith(`${appName}.internal.`) || !/^[a-z0-9.-]+\.azurecontainerapps\.io$/.test(ingress.fqdn)))) {
    throw new Error('Unexpected app, environment, revision or public ingress.');
  }
  const id = `${appId}/revisions/${revision}`;
  const latest = await arm(id, deadline);
  if (!sameId(latest.id, id) || latest.name !== revision) throw new Error('Unexpected revision identity.');
  return { appName, app: p, revision, id, latest: latest.properties, host: ingress?.fqdn };
}

function intended(state, expected) {
  return (!expected.revision || state.revision === expected.revision) &&
    state.revision !== expected.previous &&
    [state.app, state.latest].every(p => p.template.containers.length === 1 && matches(p.template.containers[0], expected));
}

function ready(state, expected, want) {
  const { app, latest, revision, host } = state;
  if (!intended(state, expected) || app.provisioningState !== 'Succeeded' || !latest.active ||
      latest.provisioningState !== 'Provisioned' || ['Failed', 'ActivationFailed', 'Stopped', 'Degraded'].includes(latest.runningState) ||
      app.latestReadyRevisionName !== revision || Boolean(host) !== (want !== 'headless')) return false;
  if (want === '0') return expected.mode === 'http' && latest.template.scale.minReplicas === 0 &&
    latest.replicas === 0 && latest.healthState !== 'Unhealthy';
  return latest.healthState === 'Healthy' && latest.replicas > 0 &&
    (!['1', '2'].includes(want) || latest.replicas === Number(want));
}

function failureEvent(records, revision, image) {
  let found;
  for (const event of records) {
    if (event.RevisionName !== revision || typeof event.Msg !== 'string') continue;
    if (event.Reason === 'ProbeFailed' && /\breadiness\b/i.test(event.Msg) && /\b503\b/.test(event.Msg)) found = 'readiness-503';
    if (event.Reason === 'ProbeFailed' && /\bliveness\b/i.test(event.Msg) && /\b503\b/.test(event.Msg)) found = 'liveness-503';
    if (event.Reason === 'ImagePullFail') {
      if (!event.Msg.split(/[\s"'(),;]+/).some(word => word === image || word === `${image}:`) ||
          !/\bMANIFEST_UNKNOWN\b/i.test(event.Msg) ||
          /\b(401|403|429|unauthorized|forbidden|timeout|quota|x509)\b/i.test(event.Msg)) return 'other-image-pull-failure';
      found = 'manifest-unknown';
    }
  }
  return found;
}

function expectedFault(state, want, event) {
  const { app, latest, revision, host } = state;
  if (!host || app.latestReadyRevisionName === revision || latest.healthState === 'Healthy') return false;
  if (want === 'unready') return event === 'readiness-503' &&
    (latest.healthState === 'Unhealthy' || ['ActivationFailed', 'Failed'].includes(latest.runningState));
  return want === 'missing' && event === 'manifest-unknown';
}

async function diagnose(state, expected, deadline) {
  const text = await read('az', ['containerapp', 'logs', 'show', '--subscription', SUBSCRIPTION,
    '-g', AZURE_RG, '-n', state.appName, '--type', 'system', '--tail', '100', '--format', 'json', '--only-show-errors'], deadline, true);
  const records = text.split(/\r?\n/).filter(line => line.trim().startsWith('{')).map(line => {
    try { return JSON.parse(line); } catch { throw new Error('Invalid ACA event response.'); }
  });
  return failureEvent(records, state.revision, expected.image);
}

async function probe(state, expected, generation, deadline) {
  const remaining = Math.min(180000, deadline - Date.now());
  if (remaining <= 0) throw new Error('Private check deadline exceeded.');
  const args = [expected.target, expected.marker, generation];
  try {
    const command = ACA_PROBE || process.execPath;
    const params = ACA_PROBE ? [state.appName, ...args, state.revision] :
      [require.resolve('./verify'), 'fixture', `https://${state.host}`, ...args];
    const { stdout } = await execute(command, params, { timeout: remaining, killSignal: 'SIGKILL' });
    if (stdout.trim() !== 'Fixture verified') throw new Error('Missing confirmation.');
  } catch {
    throw new Error('Private response not confirmed. Reconcile any pending probe before retrying.');
  }
}

// ACA can report readiness failures for ten minutes before marking activation failed.
async function observe(expected, want, generation = 'none', deadline = Date.now() + (want === 'unready' ? 720000 : 600000), appId) {
  let last, reported, previousCheck = 0;
  const negative = ['unready', 'missing'].includes(want);
  while (Date.now() < deadline) {
    const state = await current(deadline, appId);
    const { revision, latest, app } = state;
    last = `${revision}, health=${latest.healthState}, state=${latest.runningState}, replicas=${latest.replicas}`;
    if (expected.revision && revision !== expected.revision) throw new Error('Expected revision is no longer latest.');
    if (intended(state, expected)) {
      if (want === 'restarted') {
        const replicas = await arm(`${state.id}/replicas`, deadline);
        if (latest.active && replicas.value.some(r => r.properties.containers.some(c => c.name === 'web' && c.restartCount > 0))) return state;
      } else if (negative && app.latestReadyRevisionName === revision) {
        throw new Error('The expected fault became ready. Do not count it as a negative test.');
      } else if (!negative && ready(state, expected, want)) {
        if (!['headless', '0'].includes(want)) {
          await probe(state, expected, generation, deadline);
          const after = await current(deadline, appId);
          if (after.revision !== revision || after.host !== state.host || !ready(after, expected, 'ready')) {
            throw new Error('Revision or health changed during the private check.');
          }
        }
        return state;
      } else if (app.latestReadyRevisionName !== revision || latest.healthState === 'Unhealthy') {
        if (Date.now() - previousCheck >= 15000) {
          const event = await diagnose(state, expected, deadline);
          previousCheck = Date.now();
          if (event) {
            const diagnostic = `${last}: ${event}`;
            if (reported !== diagnostic) console.error(diagnostic);
            reported = diagnostic;
            if (expectedFault(state, want, event)) return { ...state, event };
            if (!(want === 'unready' && event === 'readiness-503')) throw new Error('The latest revision failed unexpectedly.');
          }
        }
      }
    }
    await pause(Math.min(5000, Math.max(0, deadline - Date.now())));
  }
  throw new Error(`Timed out waiting for ${want}: ${last}.`);
}

if (require.main === module) {
  const [target, marker, want, image, mode, generation = 'none'] = process.argv.slice(2);
  if (!['primary', 'peer'].includes(target) || !/^[a-z0-9-]{1,48}$/i.test(marker ?? '') || !image ||
      !['ready', 'headless', 'restarted', 'unready', 'missing', '0', '1', '2'].includes(want) ||
      !['fixed', 'http', 'cpu', 'memory', 'headless', 'unready', 'unhealthy', 'seed', 'storage'].includes(mode) ||
      !['first', 'rotated', 'none'].includes(generation)) {
    console.error('Usage: observe.sh TARGET MARKER EXPECTATION IMAGE MODE [GENERATION]');
    process.exitCode = 2;
  } else {
    observe({ target, marker, image, mode, revision: process.env.EXPECTED_REVISION, previous: process.env.PREVIOUS_REVISION },
      want, generation).then(state => console.log(state.revision)).catch(error => {
      console.error(error.message);
      process.exitCode = 1;
    });
  }
}

module.exports = { arm, base, checkScope, current, diagnose, environment, expectedFault, failureEvent, intended, matches, observe, probe, read, ready, sameId, TransientReadError };
