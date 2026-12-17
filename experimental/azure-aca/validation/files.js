// Read-only reconciliation. No deletion or retry of a failed Radius operation.
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const { arm, base, checkScope, environment, sameId } = require('./observe');

function ids(suffix) {
  if (!/^[a-z0-9]{16}$/.test(suffix)) throw new Error('Expected the recorded storage suffix.');
  const account = `${base}/Microsoft.Storage/storageAccounts/stp${suffix}`;
  return { account, share: `${account}/fileServices/default/shares/data`, binding: `${environment}/storages/files-${suffix}` };
}

function absent(list, id) {
  const collection = id.slice(0, id.lastIndexOf('/') + 1).toLowerCase();
  if (!Array.isArray(list.value) || list.nextLink || list.value.some(r =>
    typeof r.id !== 'string' || !r.id.toLowerCase().startsWith(collection) || sameId(r.id, id))) {
    throw new Error('Resource still present or inventory incomplete.');
  }
}

function shareError(error) {
  if (error.killed || error.code !== 1) return;
  const match = error.stderr?.trim().match(/^ERROR: Not Found\((\{.*\})\)$/s);
  if (!match) return;
  try {
    return JSON.parse(match[1]).error?.code;
  } catch {
    throw new Error('Invalid share error response.');
  }
}

function reconcile(recorded, childCode, accounts, bindings) {
  if (!['AccountNotFound', 'ResourceNotFound', 'ParentResourceNotFound', 'ShareNotFound'].includes(childCode)) {
    throw new Error('Unexpected share lookup result. Stop and inspect the scoped error.');
  }
  absent(accounts, recorded.account);
  absent(bindings, recorded.binding);
}

async function files([phase, suffix]) {
  checkScope();
  const recorded = ids(suffix);
  const deadline = Date.now() + 90000;
  if (phase === 'before') {
    const share = await arm(recorded.share, deadline, '2023-05-01');
    const binding = await arm(recorded.binding, deadline);
    const file = binding.properties.azureFile;
    if (!sameId(share.id, recorded.share) || !sameId(binding.id, recorded.binding) ||
        file.accountName !== `stp${suffix}` || file.shareName !== 'data' ||
        share.properties.shareQuota !== 1 || share.properties.enabledProtocols !== 'SMB') {
      throw new Error('Unexpected share or environment binding.');
    }
    if (require.main === module) console.log(JSON.stringify(recorded));
    return;
  }
  if (phase !== 'after') throw new Error('Usage: files.js before|after STORAGE_SUFFIX');
  // Ask for metadata only. Accept a specific child error only after both independent inventories agree.
  let childCode;
  try {
    await promisify(execFile)('az', ['rest', '--subscription', process.env.SUBSCRIPTION, '--method', 'get',
      '--url', `${recorded.share}?api-version=2023-05-01`, '--query', 'id', '--only-show-errors'], { timeout: 30000 });
  } catch (error) {
    childCode = shareError(error);
  }
  const accounts = await arm(`${base}/Microsoft.Storage/storageAccounts`, deadline, '2023-05-01');
  const bindings = await arm(`${environment}/storages`, deadline);
  reconcile(recorded, childCode, accounts, bindings);
  if (require.main === module) console.log(`Share lookup: ${childCode}; scoped parent and binding are absent.`);
}

if (require.main === module) files(process.argv.slice(2)).catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});

module.exports = { files, ids, reconcile, shareError };
