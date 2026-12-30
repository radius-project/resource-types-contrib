# Loaded after the common test client. Read-only mode must never rewrite state.
STORE = os.environ['CONNECTION_STATESTORE_COMPONENTNAME']
KEY = os.environ['STATE_KEY']
READ_ONLY = os.environ['READ_ONLY'] == 'true'
EXPECTED = 'dapr-state-' + (os.urandom(8).hex() if KEY == 'radius-test' else KEY)

wait_for_sidecar()
while True:
    status, body = (204, '') if READ_ONLY else call(
        'POST', f'/v1.0/state/{STORE}',
        [{'key': KEY, 'value': EXPECTED, 'metadata': {'ttlInSeconds': '7200'}}],
    )
    if status == 204:
        status, body = call('GET', f'/v1.0/state/{STORE}/{KEY}')
        if status == 200 and json.loads(body) == EXPECTED:
            break
    print(f'State check is not complete: {status} {body}', flush=True)
    time.sleep(2)
mark_ready(f'Read the expected value through Dapr state store {STORE}.')
