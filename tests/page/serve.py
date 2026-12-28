#!/usr/bin/env python3
"""serve.py: show the plugin's Volumes tab in Unraid's look, without a server.

It serves the real page and its script from src/ and answers their requests
from made-up volumes, so nothing is mounted anywhere. Unraid's own style files
are not part of this repository; README.md says how to fetch them.

Usage:  python tests/page/serve.py [port]      (48231 unless given)

/            the page; /?dark in the dark theme
/run.html    all checks (checks.js and the table's columns), the result as text
/mock        POST: what the pretend engine answers (see Handler.do_POST)
/log         the actions the page has sent
"""
import http.server
import json
import os
import re
import sys
import threading
import time
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
STYLES = os.path.join(REPO, '.cache')          # holds webGui/
PLUGIN_URL = '/plugins/veracrypt.mount'
PLUGIN = os.path.join(REPO, 'src/usr/local/emhttp/plugins/veracrypt.mount')
FOLDER = '/mnt/user/vault/'
MB = 10 ** 6
# What "vcmount config" holds of a volume, of the fields below.
SAVED = ('file', 'read_only', 'hidden', 'pim', 'trim', 'keyfiles', 'share', 'idle_lock')
TYPES = {'.css': 'text/css', '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.woff': 'font/woff'}


def volume(name, label=None, state='mounted', **more):
    """One volume as "vcmount list --json" describes it."""
    here = state == 'mounted'
    v = dict(name=name, display_name=label or name, saved=True, state=state, file=f'{FOLDER}{label or name}.hc',
             mounted_at=f'/mnt/addons/{name}' if here else None, mount_at=f'/mnt/addons/{name}',
             filesystem='ntfs' if here else None, read_only=False, size_bytes=105 * MB if here else None,
             free_bytes=4 * MB if here else None, share=None, pim=False, keyfiles=[], hidden=False, trim=False,
             dependents=[], share_active=False, idle_lock=None, locks_in=None, idle_blocked=False,
             on_disk_bytes=105 * MB if here else None, freeable_bytes=None, can_grow_bytes=0 if here else None,
             trim_last=None, low_disk=False, trim_state='off', trim_percent=None)
    v.update(more)
    return v


def fresh():
    return dict(volumes=[
        volume('documents', 'Documents', share=dict(export='yes', users=dict(anna='read-write')), share_active=True,
               idle_lock=15, locks_in=12),
        volume('photos', 'Family photos', filesystem='btrfs', free_bytes=57 * MB, dependents=['gallery (stack)', 'app'],
               trim=True, trim_state='on', on_disk_bytes=48 * MB, can_grow_bytes=57 * MB, freeable_bytes=30 * MB),
        volume('finance', 'Finance', 'locked', pim=True, keyfiles=[FOLDER + 'Finance.key']),
        volume('music', 'Music', 'locked'),
        volume('videos', 'Videos', 'locked')],
        answers={}, busy=0, log=[], result=None)


state = fresh()
lock = threading.Lock()


def plain(text):
    """A page file as the browser gets it: the few pieces of PHP in it replaced."""
    def dialog(_):
        with open(os.path.join(PLUGIN, 'include/dialog.php'), encoding='utf-8') as f:
            return plain(f.read())
    text = re.sub(r"<\?php include '[^']*dialog.php'; \?>", dialog, text)
    text = re.sub(r"<\?php autov\('([^']+)'\) \?>", r'\1', text)
    text = re.sub(r'<\?php autov\("\$vcm([^"]+)"\) \?>', PLUGIN_URL + r'\1', text)
    text = re.sub(r'<\?=.*?\?>', '0', text, flags=re.S)
    return re.sub(r'<\?php.*?\?>', '', text, flags=re.S)


def page(dark):
    with open(os.path.join(PLUGIN, 'VeraCryptMountVolumes.page'), encoding='utf-8') as f:
        body = plain(f.read().split('\n---\n', 1)[1])
    theme = 'black' if dark else 'white'
    sheets = ['default-fonts', 'default-cases', 'font-awesome', 'context.standalone', 'jquery.sweetalert', 'jquery.ui',
              'default-color-palette', 'default-base', 'default-dynamix', 'themes/' + theme]
    links = ''.join(f'<link rel="stylesheet" href="/webGui/styles/{s}.css">' for s in sheets)
    return f'''<!DOCTYPE html><html class="Theme--{theme} Theme--nav-top"><head><meta charset="utf-8">
<title>Volumes</title><meta name="viewport" content="width=device-width, initial-scale=1.0">{links}
<script src="/webGui/javascript/dynamix.js"></script><script>var csrf_token = 'x';</script></head>
<body><div class="nav-item LockButton" style="display:none"><a><b></b><span></span></a></div>
<div id="displaybox"><section role="tabpanel" class="tab-content content" style="display:block">{body}</section></div>
<script src="/checks.js"></script></body></html>'''


def saved(v):
    """The entry of a volume in the settings file: only what is set."""
    entry = {'name': v['name']}
    if v['display_name'] != v['name']:
        entry['display_name'] = v['display_name']
    entry.update({k: v[k] for k in SAVED if v[k]})
    if v['dependents']:
        entry['dependents'] = [
            dict([('stack', d[:-len(' (stack)')]) if d.endswith(' (stack)') else ('container', d)], grace=10, delay=0)
            for d in v['dependents']]
    return entry


def info(v):
    here = v['state'] == 'mounted'
    size = (v['on_disk_bytes'] or 0) + (v['can_grow_bytes'] or 0) or 105 * MB
    return dict(
        ok=True, volume=v, file=dict(size_bytes=size, modified='2026-12-01T10:00:00+00:00'),
        crypt=dict(cipher='aes-xts-plain64', keysize='512 bits', device='/dev/loop3', mode='read/write') if here else None,
        filesystem=dict(type=v['filesystem'], driver=v['filesystem'], uuid='0f0f0f0f-1111-2222-3333-444444444444',
                        options='rw,noatime') if here else None,
        top_folder=dict(owner='nobody:users', mode='0777', share_can_write=True, owners=True) if here else None,
        dependents=[dict(kind='container', name=d, state='running', grace=10, delay=0) for d in v['dependents']],
        log_names=True, log=[f'Dec  1 10:00:00 vcmount: mounted "{v["name"]}"'])


def start_trim(v):
    """As the engine does it: working for a while, then the result."""
    def done():
        v.update(trim_state='on', trim_percent=None, on_disk_bytes=v['on_disk_bytes'] - v['freeable_bytes'],
                 can_grow_bytes=v['can_grow_bytes'] + v['freeable_bytes'], freeable_bytes=0,
                 trim_last=dict(at=int(time.time()), freed=v['freeable_bytes']))
    v.update(trim_state='working', trim_percent=40)
    threading.Timer(8, done).start()


def answer(action, name):
    """What the pretend engine says to an action nobody prepared an answer for."""
    v = next((x for x in state['volumes'] if x['name'] == name), None)
    if action == 'list':
        return dict(ok=True, volumes=state['volumes'], settings=dict(require_https=False),
                    server=dict(name='tower', https_port=443))
    if action == 'busy':
        return dict(ok=True, busy=state['busy'] > time.time(), unlocking_for=None, unlock_id=None)
    if action == 'status':
        return dict(ok=True, volume=v)
    if action == 'info':
        return info(v)
    if action == 'mount':
        time.sleep(.2)
        v.update(state='mounted', mounted_at='/mnt/addons/' + name, filesystem='ext4', size_bytes=100 * MB,
                 free_bytes=50 * MB)
        return dict(ok=True, volume=v)
    if action in ('dismount', 'dismount-force'):
        time.sleep(.2)
        v.update(state='locked', mounted_at=None)
        return dict(ok=True, volume=v, notes=[])
    if action == 'trim':
        start_trim(v)
        return dict(ok=True, code=0, message='Freeing space has started.')
    if action == 'config':
        return dict(ok=True, revision='r', settings={}, volumes=[saved(x) for x in state['volumes']])
    if action == 'save-config':
        return dict(ok=True, revision='r')
    if action == 'options':
        return dict(ok=True, users=['anna', 'ben'], containers=['app'],
                    stacks=[dict(name='gallery', containers=2, compose_manager=True)], in_stack={}, starts_alone={},
                    shutdown_timeout=90)
    if action == 'privacy':
        return dict(ok=True, file_activity=None)
    return dict(ok=True)


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def out(self, body, kind='text/html; charset=utf-8', code=200):
        body = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header('Content-Type', kind)
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def json(self, data):
        self.out(json.dumps(data), 'application/json')

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        if url.path in ('/', '/Settings/VeraCryptMount'):
            return self.out(page('dark' in url.query))
        if url.path in ('/log', '/result'):
            return self.json(state[url.path[1:]])
        if url.path.startswith(PLUGIN_URL + '/'):
            root, path = PLUGIN, url.path[len(PLUGIN_URL):]
        else:
            root, path = (STYLES if url.path.startswith('/webGui/') else HERE), url.path
        file = os.path.realpath(os.path.join(root, urllib.parse.unquote(path).lstrip('/')))
        if not file.startswith(os.path.realpath(root) + os.sep) or not os.path.isfile(file):
            return self.out('', code=404)
        with open(file, 'rb') as f:
            self.out(f.read(), TYPES.get(os.path.splitext(file)[1], 'application/octet-stream'))

    def do_POST(self):
        """
        /mock takes fields of the state as JSON: "volumes", "busy" (until when),
        "answers" ({"action" or "action:name": {"a": the answer, "wait": seconds
        before it, "lock": seconds until that volume is locked, "http": status code}}),
        "result".
        "change" alters single fields of volumes: {"name": {...}}. "reset"
        starts anew. Everything else is an action of the page.
        """
        global state
        body = self.rfile.read(int(self.headers['Content-Length'])).decode()
        fields = dict(urllib.parse.parse_qsl(body, keep_blank_values=True))
        if self.path == '/mock':
            with lock:
                if 'reset' in fields:
                    state = fresh()
                for v in state['volumes']:
                    v.update(json.loads(fields.get('change', '{}')).get(v['name'], {}))
                state.update({k: json.loads(x) for k, x in fields.items() if k not in ('reset', 'change')})
            return self.json({})
        action, name = fields.get('action'), fields.get('name')
        with lock:
            if action not in ('list', 'busy', 'privacy'):
                state['log'].append({k: x for k, x in fields.items() if k not in ('password', 'csrf_token', 'unlock_id')})
        ready = state['answers'].get(f'{action}:{name}') or state['answers'].get(action)
        if not ready:
            return self.json(answer(action, name))
        time.sleep(ready.get('wait', 0))
        if ready.get('lock'):
            v = next(x for x in state['volumes'] if x['name'] == name)
            threading.Timer(ready['lock'], lambda: v.update(state='locked', mounted_at=None)).start()
        self.out(json.dumps(ready['a']), 'application/json', ready.get('http', 200))


if __name__ == '__main__':
    if not os.path.isdir(os.path.join(STYLES, 'webGui', 'styles')):
        sys.exit("Unraid's style files are missing in .cache/webGui: see tests/page/README.md.")
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 48231
    print(f'http://127.0.0.1:{port}/', flush=True)
    http.server.ThreadingHTTPServer(('127.0.0.1', port), Handler).serve_forever()
