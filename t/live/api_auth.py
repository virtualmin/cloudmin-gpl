"""Create temporary API accounts and send their credentials only to the local API."""

import base64
from contextlib import contextmanager
import json
from pathlib import Path
import secrets
import ssl
import subprocess
from urllib.parse import urlencode
from urllib.request import (
    BaseHandler, HTTPSHandler, ProxyHandler, Request, build_opener,
)

module = Path(__file__).resolve().parents[2]
url = 'https://127.0.0.1:10000/server-manager/api.cgi'


class ApiAuth(BaseHandler):
    """Send Basic credentials to the API endpoint and to no other URL."""

    # __init__(self, user, password) encodes the credentials once.
    def __init__(self, user, password):
        pair = f'{user}:{password}'.encode()
        self.auth = 'Basic ' + base64.b64encode(pair).decode()

    # https_request(self, request) adds the header only for the exact API URL.
    def https_request(self, request):
        if request.full_url.partition('?')[0] == url:
            request.add_unredirected_header('Authorization', self.auth)
        return request


# admin(action, **fields) runs the local root command and returns its result.
# Fields, including passwords, are passed on standard input.
def admin(action, **fields):
    run = subprocess.run(
        ['perl', str(module / 'api.pl'), action], input=json.dumps(fields),
        text=True, capture_output=True, timeout=30, check=True,
    )
    return json.loads(run.stdout)['result']


@contextmanager
def dedicated_api(actions, vms='*'):
    """Create a loopback-only client with explicit grants for one live test."""
    name = 'api-check-' + secrets.token_hex(8)
    password = secrets.token_urlsafe(32)
    opener = build_opener(
        ProxyHandler({}), ApiAuth(name, password),
        HTTPSHandler(context=ssl._create_unverified_context()),
    )

    # request(action, [fields], [get]) returns the decoded API reply. It sends
    # GET when fields are omitted or get is true, and a JSON POST otherwise.
    def request(action, fields=None, *, get=False):
        values = dict(fields or {}, action=action)
        if fields is None or get:
            req = Request(url + '?' + urlencode(values))
        else:
            req = Request(url, json.dumps(values).encode(),
                          {'Content-Type': 'application/json'})
        with opener.open(req, timeout=60) as response:
            return json.load(response)

    # modify(**fields) changes this account's grants as the host administrator.
    def modify(**fields):
        admin('modify_api_account', name=name, id=account['id'], **fields)

    account = None
    try:
        admin('create_api_account', name=name, desc=name, password=password,
              actions=actions, vms=vms, ips='127.0.0.1', **{'ip-mode': 'allow'})
        account = next(r for r in admin('api_accounts') if r['name'] == name)
        yield request, modify
    finally:
        # A description can change and a name can be reused. Fall back to
        # the description only if the test stopped before it read the ID.
        for row in admin('api_accounts'):
            if row['name'] == name and (
                row['id'] == account['id'] if account else row['desc'] == name
            ):
                admin('delete_api_account', name=name, id=row['id'], yes=1)
