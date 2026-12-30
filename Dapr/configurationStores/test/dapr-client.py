# Loaded after the common test client. The test runner seeds Redis directly.
STORE = os.environ['CONNECTION_CONFIGSTORE_COMPONENTNAME']
KEY = os.environ['CONFIG_KEY']
EXPECTED = 'dapr-config-ok'

wait_for_sidecar()
while True:
    status, body = call('GET', f'/v1.0/configuration/{STORE}?key={KEY}')
    if status == 200 and json.loads(body).get(KEY, {}).get('value') == EXPECTED:
        missing_status, missing_body = call('GET', f'/v1.0/configuration/{STORE}?key={KEY}-missing')
        if (missing_status == 204 and not missing_body) or (missing_status == 200 and json.loads(missing_body) == {}):
            break
        print(f'Missing configuration key check is not complete: {missing_status}', flush=True)
    print(f'Configuration check is not complete: {status} {body}', flush=True)
    time.sleep(2)
mark_ready(f'Read a configuration value through Dapr configuration store {STORE}.')
