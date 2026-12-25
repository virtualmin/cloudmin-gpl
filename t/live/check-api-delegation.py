#!/usr/bin/python3
"""Check delegated API grants over HTTPS on a local Cloudmin test host."""

import argparse
import base64
import http.client
import json
import os
import secrets
import ssl
import sys
from urllib.parse import urlencode

from api_auth import admin

if sys.platform != 'linux' or os.geteuid() != 0:
    raise SystemExit('Run as root on a Cloudmin test host')
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--port', type=int, default=10000)
parser.add_argument('--ca-file', help='CA for the local Webmin certificate')
args = parser.parse_args()
context = ssl.create_default_context(cafile=args.ca_file)
tag = 'api-check-' + secrets.token_hex(6)
parent, child = tag + '-parent', tag + '-child'
passwords = {name: secrets.token_urlsafe(32) for name in (parent, child)}


# request(user, action, ...) sends GET, JSON POST or form POST requests.
def request(user, action, *, get=False, query=None, form=False, **fields):
    # Direct browser requests have no referrer or special Webmin user agent.
    path = '/server-manager/api.cgi'
    headers = {'User-Agent': 'Mozilla/5.0'}
    if user:
        auth = base64.b64encode(f'{user}:{passwords[user]}'.encode()).decode()
        headers['Authorization'] = 'Basic ' + auth
    conn = http.client.HTTPSConnection('localhost', args.port, context=context,
                                       timeout=30)
    try:
        if get:
            if action is not None:
                fields['action'] = action
            conn.request('GET', path + '?' + urlencode(fields), headers=headers)
        elif form:
            headers['Content-Type'] = 'application/x-www-form-urlencoded'
            conn.request('POST', path, urlencode(dict(action=action, **fields)), headers)
        else:
            if query:
                path += '?' + urlencode(query)
            headers['Content-Type'] = 'application/json'
            conn.request('POST', path, json.dumps(dict(action=action, **fields)),
                         headers)
        response = conn.getresponse()
        if not user:
            assert response.status == 401, response.status
            assert response.getheader('WWW-Authenticate', '').startswith('Basic ')
            return
        assert response.status == 200, (action, response.status)
        return json.load(response)
    finally:
        conn.close()


# call(user, action, **fields) returns the result or fails with the API error.
def call(user, action, **fields):
    reply = request(user, action, **fields)
    assert 'result' in reply, (action, reply.get('error'))
    return reply['result']


# account_id(name) returns the current ID, which changes when a name is reused.
def account_id(name):
    return next(row['id'] for row in admin('api_accounts') if row['name'] == name)


manage = 'api_accounts create_api_account modify_api_account delete_api_account'
ids = {}
try:
    request(None, 'machines', get=True)
    request(None, None, get=True, help='')
    admin('create_api_account', name=parent, password=passwords[parent],
          desc=tag, actions=manage + ' machines')
    ids[parent] = account_id(parent)
    # Changes always need POST, even before action-specific validation.
    for action in ('create', 'clone', 'backup', 'backup_inspect', 'restore',
                   'check_license', 'mute_notifications', 'save_notification_target'):
        assert 'Use POST' in request(parent, action, get=True)['error']
    for invalid in ('', 'invalid'):
        assert 'expired' in request(parent, 'create_api_account', token=invalid,
                                    name=child, password=passwords[child])['error']
    token = call(parent, 'options')['token']
    call(parent, 'create_api_account', name=child, password=passwords[child],
         desc=tag, actions='machines', token=token, enabled='yes', **{'ip-mode': 'all'})
    ids[child] = account_id(child)
    listed = call(parent, 'api_accounts', get=True)
    assert [r['id'] for r in listed] == [ids[child]]
    edit = dict(name=child, id=listed[0]['id'], token=token)
    assert isinstance(call(child, 'machines', get=True), list)
    assert 'token' not in call(child, 'options', get=True)

    # Webmin stores UTF-8 bytes. JSON and form requests must agree on the
    # password length and the text returned by both account lists.
    note = 'München – 東京'
    short = secrets.token_urlsafe(15) + '東京'
    for form in (False, True):
        reply = request(parent, 'modify_api_account', **edit, form=form,
                        desc=note, password=short)
        assert 'at least 24 characters' in reply.get('error', '')
        assert call(parent, 'api_accounts', get=True)[0]['desc'] == tag
    passwords[child] = secrets.token_urlsafe(32) + 'Łódź'
    call(parent, 'modify_api_account', **edit, desc=note, password=passwords[child])
    assert isinstance(call(child, 'machines', get=True), list)
    assert call(parent, 'api_accounts', get=True)[0]['desc'] == note
    assert next(r for r in admin('api_accounts') if r['id'] == ids[child])['desc'] == note

    # Incomplete requests only report missing fields for granted actions.
    assert 'not allowed' in request(child, 'settings', get=True)['error']
    for form in (False, True):
        assert 'not allowed' in request(child, 'modify_api_account', form=form)['error']
        assert 'Missing required field: id' in request(parent, 'modify_api_account', form=form)['error']

    # Help uses effective grants and never submits the described action.
    actions = call(child, None, get=True, help='')['actions']
    assert set(actions) == {'options', 'machines'}
    machines = call(child, 'machines', get=True, help='')
    assert machines == dict(actions['machines'], action='machines')
    assert machines['method'] == 'GET' and 'id' in machines['parameters']
    assert 'state=' in machines['parameters']
    assert isinstance(call(child, 'machines', get=True, state='stopped'), list)
    assert 'token' not in call(parent, 'options', get=True, help='')
    assert 'not allowed' in request(child, 'modify_api_account', get=True, help='')['error']
    # Only an omitted version defaults to v1, even for help and form posts.
    for version in (0, 2, ''):
        for fields in ({}, {'help': ''}):
            reply = request(child, 'machines', get=True, version=version, **fields)
            assert 'Unsupported API version' in reply.get('error', '')
    for fields in ({'version': None}, {'version': 0}, {'version': '', 'form': True}):
        reply = request(parent, 'modify_api_account', **edit, actions='', **fields)
        assert 'Unsupported API version' in reply.get('error', '')
    assert isinstance(call(child, 'machines', get=True, version=1), list)
    change = call(parent, 'modify_api_account', get=True, help='')
    assert change['method'] == 'POST' and 'token' in change['parameters']
    assert 'ip-mode' in change['parameters'] and 'ip_mode' not in change['parameters']
    assert 'Unsupported field' in request(parent, 'modify_api_account', **edit,
                                          ip_mode='allow')['error']
    call(parent, 'modify_api_account', **edit, form=True, ips='192.0.2.1',
         **{'ip-mode': 'deny'})
    assert call(parent, 'api_accounts', get=True)[0]['ip_mode'] == 'deny'
    for fields in ({'help': ''}, {'query': {'help': ''}}):
        assert call(parent, 'modify_api_account', **edit, actions='', **fields) == change
        assert isinstance(call(child, 'machines', get=True), list)
    print('API help lists permitted actions without running them')

    admin('modify_api_account', name=parent, id=ids[parent], actions=manage)
    options = call(child, 'options')
    assert options['actions'] == [] and 'token' not in options
    assert 'not allowed' in request(child, 'machines', get=True)['error']
    assert 'not allowed' in request(child, 'machines', get=True, help='')['error']
    assert set(call(child, None, get=True, help='')['actions']) == {'options'}
    call(parent, 'modify_api_account', **edit, enabled=0)
    assert 'Cannot delegate' in request(parent, 'modify_api_account', **edit, enabled=1)['error']
    call(parent, 'modify_api_account', **edit, actions='')
    call(parent, 'modify_api_account', **edit, enabled=1)
    admin('modify_api_account', name=child, id=ids[child], enabled=0)
    assert 'host administrator' in request(
        parent, 'modify_api_account', **edit, enabled=1)['error']
    admin('modify_api_account', name=child, id=ids[child], enabled=1)
    call(parent, 'delete_api_account', **edit, yes=1)
    del ids[child]
    assert call(parent, 'api_accounts', get=True) == []
    call(parent, 'create_api_account', name=child, password=passwords[child],
         desc=tag, actions='', token=token)
    ids[child] = account_id(child)
    assert call(child, 'options')['actions'] == []
    admin('delete_api_account', name=parent, id=ids[parent], yes=1)
    assert 'unavailable' in request(child, 'options')['error']
finally:
    # Use the description only if the test stopped before it read the ID.
    for row in admin('api_accounts'):
        name = row['name']
        if name in passwords and (
            row['id'] == ids[name] if name in ids else row['desc'] == tag
        ):
            admin('delete_api_account', name=name, id=row['id'], yes=1)
print('Delegated account creation, revocation and deletion passed')
