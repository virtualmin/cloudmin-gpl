"""Read Webmin forms and call the UI controller for temporary test users."""

from html.parser import HTMLParser
import json
from pathlib import Path
import subprocess


def controller(user, fields):
    """Pass submitted fields privately and return the controller result or error."""
    helper = Path(__file__).with_name('ui-controller.pl')
    run = subprocess.run(
        ['perl', str(helper), user], input=json.dumps(fields),
        text=True, stdout=subprocess.PIPE, check=True, timeout=200,
    )
    return json.loads(run.stdout)


def ui_result(user, action, fields=None):
    """Return a successful result without echoing submitted fields on failure."""
    reply = controller(user, dict(fields or {}, action=action))
    assert 'result' in reply, reply.get('error')
    return reply['result']


def api(action, fields=None):
    """Run a controller action as the standard Webmin fixture user."""
    return ui_result('cloudmin-ui-check', action, fields)


class PageFields(HTMLParser):
    """
    Find action tokens in forms and JSON, including embedded row templates.
    """

    # __init__(self, html) collects fields from a response.
    def __init__(self, html):
        super().__init__()
        self.tokens = []
        self.embedded_tokens = []
        self.json_script = None
        self.feed(html)

    # json_tokens(value) walks JSON fields and HTML used by live page updates.
    @staticmethod
    def json_tokens(value):
        if isinstance(value, dict):
            # Tokens may be direct properties or nested inside configuration.
            return [v for k, v in value.items() if k == 'token'] + [
                token
                for v in value.values()
                for token in PageFields.json_tokens(v)
            ]
        # Walk nested arrays as well as objects when finding embedded forms.
        if isinstance(value, list):
            return [token for v in value for token in PageFields.json_tokens(v)]
        if isinstance(value, str) and '<' in value:
            # Overview state templates contain escaped forms inside
            # JSON strings.
            return PageFields(value).tokens
        return []

    # handle_starttag(self, tag, attrs) reads forms and decoded data attributes.
    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        # Include ordinary hidden form tokens in the submission checks.
        if tag == 'input' and attrs.get('name') == 'token':
            self.tokens.append(attrs.get('value', ''))
        for key, value in attrs.items():
            if key.startswith('data-') and value:
                # Non-JSON attributes carry labels, IDs and endpoints.
                if value.lstrip().startswith(('{', '[')):
                    found = self.json_tokens(json.loads(value))
                    self.embedded_tokens.extend(found)
                    self.tokens.extend(found)
                # A plain data-token attribute does not need JSON decoding.
                elif key == 'data-token':
                    self.embedded_tokens.append(value)
                    self.tokens.append(value)
        # Collect inert JSON scripts for a separate token scan.
        if tag == 'script' and attrs.get('type') == 'application/json':
            self.json_script = ''

    # handle_data(self, value) accumulates a JSON script without executing it.
    def handle_data(self, value):
        # Keep script fragments together until the closing tag arrives.
        if self.json_script is not None:
            self.json_script += value

    # handle_endtag(self, tag) checks complete JSON script contents.
    def handle_endtag(self, tag):
        # Inspect complete JSON so split text callbacks cannot hide tokens.
        if tag == 'script' and self.json_script is not None:
            found = self.json_tokens(json.loads(self.json_script))
            self.embedded_tokens.extend(found)
            self.tokens.extend(found)
            self.json_script = None


def machine_token(page, identity):
    """Return the first action token on this session's VM details page, or None."""
    html = page('/server-manager/machine.cgi?id=' + identity)
    assert 'Virtual Machine Details' in html, 'VM details did not load'
    return next((value for value in PageFields(html).tokens if value), None)
