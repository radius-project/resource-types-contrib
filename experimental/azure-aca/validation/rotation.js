// Run alongside the setup update. This observer never restarts or writes the workload.
const { setTimeout: pause } = require('node:timers/promises');
const { arm, current, intended, observe, probe, ready } = require('./observe');

function references(app) {
  const refs = app.configuration.secrets ?? [];
  const web = app.template.containers[0];
  const keys = ['FIRST', 'SECOND'].map(name => web.env.find(v => v.name === name)?.secretRef);
  if (refs.length !== 2 || new Set(keys).size !== 2 || keys.some(k => !k || !refs.some(r => r.name === k)) ||
      new Set(refs.map(r => r.keyVaultUrl)).size !== 2 ||
      refs.some(r => !r.identity || !/^https:\/\/[a-z0-9-]+\.vault\.azure\.net\/secrets\/[a-z0-9-]+$/i.test(r.keyVaultUrl))) {
    throw new Error('Expected two distinct versionless Key Vault references.');
  }
  return JSON.stringify(keys.map(k => {
    const ref = refs.find(r => r.name === k);
    return [k, ref.keyVaultUrl, ref.identity];
  }));
}

function unchanged(state, expected, refs) {
  if (!intended(state, expected) || references(state.app) !== refs) {
    throw new Error('The revision, inputs or references changed. This is not an automatic refresh.');
  }
}

async function replica(state, deadline) {
  const { value } = await arm(`${state.id}/replicas`, deadline);
  if (value.length !== 1) return;
  const web = value[0].properties.containers.find(c => c.name === 'web');
  if (web?.ready && Number.isInteger(web.restartCount)) return { name: value[0].name, restarts: web.restartCount };
}

async function rotation([revision, image, marker = 'persisted'], onArmed) {
  if (!revision || !image || !/^[a-z0-9-]{1,48}$/i.test(marker)) throw new Error('Usage: rotation.js REVISION IMAGE [MARKER]');
  const expected = { target: 'primary', mode: 'storage', revision, image, marker };
  const initial = await observe(expected, 'ready', 'first');
  const refs = references(initial.app);
  const before = await replica(initial, Date.now() + 30000);
  if (!before) throw new Error('Expected one ready baseline replica.');
  const start = Date.now();
  const deadline = start + 45 * 60000;
  console.log(`${new Date(start).toISOString()} Armed: first generation verified. Rotate only the keys now.`);
  if (onArmed) await onArmed();
  while (Date.now() < deadline) {
    const state = await current(deadline);
    unchanged(state, expected, refs);
    const after = await replica(state, deadline);
    // Environment variables can only change when the process restarts or is replaced.
    if (after && ready(state, expected, 'ready') && (after.name !== before.name || after.restarts > before.restarts)) {
      await probe(state, expected, 'rotated', deadline);
      const result = await current(deadline);
      unchanged(result, expected, refs);
      if (result.host !== initial.host || !ready(result, expected, '1')) throw new Error('Private endpoint or readiness changed.');
      const action = after.name === before.name ? 'container restart' : 'replica replacement';
      console.log(`${revision}: rotated verified after ${action}, ${Math.ceil((Date.now() - start) / 1000)}s since arming.`);
      return;
    }
    await pause(Math.min(30000, Math.max(0, deadline - Date.now())));
  }
  throw new Error('Automatic refresh not confirmed in 45 minutes. Report a forced refresh separately.');
}

if (require.main === module) rotation(process.argv.slice(2)).catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});

module.exports = { references, rotation, unchanged };
