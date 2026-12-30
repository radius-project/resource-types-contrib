# Loaded after the common test client.
# ROLE=allowed: the app ID is in the component scopes. Read the permitted
# secret, then confirm backend RBAC denies the other secret.
# ROLE=denied: the app ID is not in the component scopes.
STORE = os.environ['CONNECTION_SECRETSTORE_COMPONENTNAME']
ROLE = os.environ['ROLE']
ALLOWED = os.environ['ALLOWED_SECRET']
DENIED = os.environ['DENIED_SECRET']


def allowed_read():
    status, body = call('GET', f'/v1.0/secrets/{STORE}/{ALLOWED}')
    return status == 200 and json.loads(body).get(os.environ['SECRET_VALUE_KEY']) == 'dapr-allowed-value', status


def rbac_denied_read():
    status, body = call('GET', f'/v1.0/secrets/{STORE}/{DENIED}')
    return status not in (0, 200) and 'forbidden' in body.lower(), status


def scope_denied_read():
    status, body = call('GET', f'/v1.0/secrets/{STORE}/{ALLOWED}')
    not_loaded = 'ERR_SECRET_STORE_NOT_FOUND' in body or 'ERR_SECRET_STORES_NOT_CONFIGURED' in body
    return status not in (0, 200) and not_loaded, status


checks = [allowed_read, rbac_denied_read] if ROLE == 'allowed' else [scope_denied_read]

wait_for_sidecar()
for check in checks:
    while True:
        passed, status = check()
        if passed:
            break
        print(f'{check.__name__} is not complete: {status}', flush=True)
        time.sleep(2)
mark_ready(f'Secret store {STORE} checks passed for the {ROLE} app.')
