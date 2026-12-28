#!/usr/bin/env python3
"""shots.py: take the screenshots of the README (docs/images) from made-up volumes.

It shows the real pages of the plugin with the pretend engine of serve.py and lets a
Chromium browser without a window (Edge, Chrome) take the pictures. No server is needed
and nothing real can be in them: names, users and sizes are all below.

Usage:  python tests/page/shots.py [browser] [folder]

browser: the program, Edge on Windows unless given. folder: docs/images unless given.
Needs Unraid's style files in .cache/webGui, see README.md, and for the Dashboard and the
Main page also DashStats.css and ArrayOperation.css from
/usr/local/emhttp/plugins/dynamix/sheets in .cache/webGui/sheets.
"""
import http.server
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib

import serve
from serve import PLUGIN, PLUGIN_URL, REPO, plain, volume

GB = 10 ** 9
SCALE = 2           # picture dots per dot of the page, so that text is sharp
VAULT = '/mnt/user/vault/'
CROP = {}           # what to cut out: name of the picture -> [left, top, right, bottom]
READY = {}          # name -> set when the page is as it should be


def sized(size, free, **more):
    """A mounted volume with these sizes in GB; its file has its full size on the disk."""
    return dict(size_bytes=int(size * GB), free_bytes=int(free * GB), on_disk_bytes=int(size * GB), can_grow_bytes=0, share_active=True, **more)


def volumes():
    # In the list as people have them: some shared, one locked, one read-only, one being trimmed.
    made = [
        volume('documents', 'Documents', filesystem='ntfs', idle_lock=15, locks_in=12,
               share=dict(export='yes', users=dict(anna='read-write')), **sized(107.4, 62.8)),
        volume('photos', 'Photos', filesystem='btrfs', trim=True, trim_state='on', dependents=['gallery (stack)', 'photo-sync'],
               share=dict(export='yes', users=dict(anna='read-write', ben='read-only')), idle_lock=30, locks_in=26,
               **{**sized(1500, 684), 'on_disk_bytes': 821.4 * GB, 'can_grow_bytes': 678.6 * GB}),
        volume('cloud', 'Cloud', filesystem='xfs', trim=True, trim_state='on', dependents=['cloud (stack)', 'office'],
               **{**sized(1000, 341.7), 'on_disk_bytes': 696.5 * GB, 'can_grow_bytes': 303.5 * GB, 'freeable_bytes': 38.2 * GB},
               trim_last=dict(at=int(time.mktime(time.localtime()[:3] + (9, 41, 0, 0, 0, -1))), freed=int(112.6 * GB))),
        volume('finance', 'Finance', 'locked', pim=True, keyfiles=['/mnt/disks/usb-key/finance.key'],
               share=dict(export='hidden', users=dict(anna='read-write'))),
        volume('videos', 'Videos', filesystem='exfat', read_only=True,
               share=dict(export='yes', users=dict(anna='read-only', ben='read-only')), **sized(3200, 912.3)),
        volume('backups', 'Backups', filesystem='ext4', trim=True, trim_state='working', trim_percent=40,
               **{**sized(500, 387.5), 'on_disk_bytes': 260 * GB, 'can_grow_bytes': 240 * GB, 'freeable_bytes': 150 * GB}),
    ]
    for v in made:
        v['file'] = f"{VAULT}{v['display_name']}.hc"
    return made


def answer(action, name, real=serve.answer):
    if action == 'info':
        a = serve.info(next(v for v in serve.state['volumes'] if v['name'] == name))
        day = time.strftime('%b %e ') if os.name != 'nt' else time.strftime('%b %#d ')
        a['file']['modified'] = time.strftime('%Y-%m-%dT07:58:00+00:00')
        a['filesystem']['uuid'] = '7c1e0b52-9a4d-4f0e-8b36-2d5f6a90c1e7'
        a['log'] = [day + '08:12:30 tower veracrypt.mount: mounted "cloud"', day + '09:41:07 tower veracrypt.mount: freed 112.6 GB of "cloud"']
        return a
    if action == 'options':
        return dict(ok=True, users=['anna', 'ben'], containers=['music', 'office', 'photo-sync'],
                    stacks=[dict(name=n, containers=c, compose_manager=True) for n, c in (('cloud', 4), ('gallery', 3))],
                    in_stack={}, starts_alone={}, shutdown_timeout=90)
    return real(action, name)


# Each picture: the page, its width, what to do there, what must be seen before it is taken,
# what is cut out, and the room left around that.
SHOTS = {
    'volumes-tab': ('/', 1400, '', '#vcm-rows .vcm-bar', '#displaybox .content > *', 14),
    'dashboard-tile': ('/dashboard', 660, '', '#vcm-rows .load', '.tile', 12),
    'main-page': ('/main', 1400, '', '#vcm-rows .usage-disk', '#displaybox .content > *', 14),
    'mount-dialog': ('/', 700, "$('.vcm-mount[data-name=finance]').last().trigger('click')", '#vcm-mount-form', '#vcm-mount-form', 24),
    'volume-info': ('/', 800, "$('.vcm-info[data-name=cloud]').trigger('click')", '#vcm-info-trim .vcm-trim-now', '#vcm-info > *', 24),
    'edit-volume': ('/', 960, "$('.vcm-edit[data-name=photos]').last().trigger('click')", '#e-trim:checked', '#displaybox .content > *', 14),
}

SCRIPT = '''<script>
$(function () {
  var shot = %s, began = Date.now(), done = false;
  $('body').addClass('vcm-shot').append('<style>.vcm-shot *{animation:none!important;transition:none!important;caret-color:transparent!important}'
    + '#vcm-http-warning,#vcm-dialog-http{display:none!important}'
    + (/dialog|info/.test(shot.name) ? '#displaybox .title,#vcm-list{visibility:hidden}.vcm-modal{background:none!important}.vcm-box{max-height:none!important}' : '')
    + '</style>');   // on a server the page is open over HTTPS
  (function look() {
    if (!done && $('#vcm-rows .vcm-mount, #vcm-rows .load').length) { done = true; $.globalEval(shot.act); }
    if ((!done || !$(shot.see).length) && Date.now() - began < 15000) { return setTimeout(look, 100); }
    $.globalEval(shot.after || '');
    setTimeout(function () {
      if (document.activeElement) { document.activeElement.blur(); }
      var r = [1e9, 1e9, 0, 0];
      $(shot.cut).filter(':visible').each(function () {
        var b = this.getBoundingClientRect();
        if (!b.width || !b.height) { return; }
        r = [Math.min(r[0], b.left), Math.min(r[1], b.top), Math.max(r[2], b.right), Math.max(r[3], b.bottom)];
      });
      $.post('/shot', JSON.stringify({ name: shot.name, seen: !!$(shot.see).length, box: r }));
    }, 700);
  }());
});
</script><img src="/wait?%s" alt="" style="position:absolute;left:-9px;width:1px">'''


def wrap(name, html):
    """The page with the script that sets it up. Its picture /wait holds back "loaded" until all is ready."""
    act = SHOTS[name][2]
    shot = json.dumps(dict(name=name, act=act, see=SHOTS[name][3], cut=SHOTS[name][4], after=AFTER.get(name, '')))
    return html.replace('</body>', SCRIPT % (shot, name) + '</body>').replace('<script src="/checks.js"></script>', '')


# Done once what must be seen is there.
AFTER = {'edit-volume': "$('#f-share, #f-adv').prop('open', false); $('#f-mount, #f-deps').prop('open', true)"}


def bare(body, sheet):
    """A page of Unraid with this content, as serve.page() makes the Volumes tab."""
    html = serve.page(False)
    start, end = html.index('style="display:block">') + len('style="display:block">'), html.index('</section>')
    with open(os.path.join(serve.STYLES, 'webGui/sheets', sheet), encoding='utf-8') as f:
        return html[:start] + '<style>' + f.read() + '</style>' + body + html[end:]


def source(page):
    with open(os.path.join(PLUGIN, page), encoding='utf-8') as f:
        return f.read().split('\n---\n', 1)[1]


def dashboard():
    text = source('VeraCryptMountDashboard.page')
    tile = re.search(r'<<<EOT\n(.*?)\nEOT;', text, re.S).group(1)
    # Unraid's Dashboard adds the fold arrow to every tile.
    tile = tile.replace("<i class='fa fa-fw fa-cog control'></i></a>",
                        "<i class='fa fa-fw fa-cog control'></i></a><i class='fa fa-fw fa-chevron-up control openclose'></i>")
    return bare("<div class='frame'><div class='grid'><div class='tile' style='display:block'><table class='dashboard'>"
                + tile + '</table></div></div></div>' + plain(text), 'DashStats.css')


def main_page():
    title = ('<div class="title"><span class="left inline-flex flex-row items-center gap-1">'
             '<i class="fa fa-lock title"></i>VeraCrypt Volumes</span></div>')
    return bare(title + plain(source('VeraCryptMountMain.page')), 'ArrayOperation.css')


class Handler(serve.Handler):
    def do_GET(self):
        path, _, query = self.path.partition('?')
        if path == '/wait':
            READY[query].wait(20)
            return self.out(b'', 'image/png')
        if path == '/frame':
            # The browser changes its window once more before the picture, so the page is
            # in a frame that keeps its size.
            page, width, *_ = SHOTS[query]
            return self.out(f'<!DOCTYPE html><body style="margin:0;overflow:hidden"><iframe src="{page}?shot={query}" '
                            f'style="border:0;display:block;width:{width}px;height:1800px"></iframe>')
        if query.startswith('shot='):
            page = {'/': lambda: serve.page(False), '/dashboard': dashboard, '/main': main_page}[path]()
            # Unraid's default display settings: grey bars.
            page = re.sub(r'data-text="[^"]*"', 'data-text="1"', page)
            return self.out(wrap(query[5:], page))
        return super().do_GET()

    def do_POST(self):
        if self.path != '/shot':
            return super().do_POST()
        got = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        CROP[got['name']] = got['box'] if got['seen'] else None
        READY[got['name']].set()
        self.json({})


def cut(png, box):
    """Cut a rectangle out of a PNG file with 8 bits per colour, as browsers write them."""
    data, chunks, at = b'', {}, 8
    while at < len(png):
        size, kind = struct.unpack('>I4s', png[at:at + 8])
        if kind == b'IDAT':
            data += png[at + 8:at + 8 + size]
        else:
            chunks[kind] = png[at + 8:at + 8 + size]
        at += size + 12
    width, height, depth, colour = struct.unpack('>IIBB', chunks[b'IHDR'][:10])
    assert depth == 8 and colour in (2, 6)
    step = 4 if colour == 6 else 3
    raw, line, before, rows = zlib.decompress(data), width * step, bytearray(width * step), []
    x0, y0, x1, y1 = max(0, box[0]), max(0, box[1]), min(width, box[2]), min(height, box[3])
    for y in range(y1):
        start = y * (line + 1)
        how, now = raw[start], bytearray(raw[start + 1:start + 1 + line])
        if how == 2:
            now = bytearray((a + b) & 255 for a, b in zip(now, before))
        elif how:
            for i in range(line):
                a, b = now[i - step] if i >= step else 0, before[i]
                c = before[i - step] if i >= step else 0
                if how == 1:
                    guess = a
                elif how == 3:
                    guess = (a + b) >> 1
                else:
                    p = a + b - c
                    near = (abs(p - a), abs(p - b), abs(p - c))
                    guess = a if near[0] <= near[1] and near[0] <= near[2] else b if near[1] <= near[2] else c
                now[i] = (now[i] + guess) & 255
        before = now
        if y >= y0:
            part = now[x0 * step:x1 * step]
            if step == 4:
                part = b''.join(part[i:i + 3] for i in range(0, len(part), 4))
            # Stored as the difference to the dot on the left: smaller for flat areas.
            rows.append(b'\1' + bytes(part[:3]) + bytes((a - b) & 255 for a, b in zip(part[3:], part)))
    def chunk(kind, body):
        return struct.pack('>I', len(body)) + kind + body + struct.pack('>I', zlib.crc32(kind + body))
    return (png[:8] + chunk(b'IHDR', struct.pack('>IIBBBBB', x1 - x0, y1 - y0, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b''.join(rows), 9)) + chunk(b'IEND', b''))


def take(browser, folder, port, name):
    _, width, *_, room = SHOTS[name]
    READY[name] = threading.Event()
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as home:
        file = os.path.join(home, 'shot.png')
        subprocess.run([browser, '--headless=new', '--disable-gpu', '--no-first-run', '--hide-scrollbars', '--lang=en-GB',
                        f'--user-data-dir={home}', f'--force-device-scale-factor={SCALE}', f'--window-size={width + 60},1900',
                        f'--screenshot={file}', f'http://127.0.0.1:{port}/frame?{name}'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)
        box = CROP.get(name)
        if not box or not os.path.isfile(file):
            return f'FAIL: {name}'
        with open(file, 'rb') as f:
            png = cut(f.read(), [round((v + (room if i > 1 else -room)) * SCALE) for i, v in enumerate(box)])
    with open(os.path.join(folder, name + '.png'), 'wb') as f:
        f.write(png)
    return f'ok:   {name}.png, {" x ".join(map(str, struct.unpack(">II", png[16:24])))}, {len(png) // 1024} KB'


if __name__ == '__main__':
    browser = sys.argv[1] if len(sys.argv) > 1 else r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
    folder = sys.argv[2] if len(sys.argv) > 2 else os.path.join(REPO, 'docs', 'images')
    serve.state['volumes'] = volumes()
    serve.answer = answer
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    server.handle_error = lambda *_: None   # the browser ends without a goodbye
    threading.Thread(target=server.serve_forever, daemon=True).start()
    results = [take(browser, folder, server.server_address[1], name) for name in SHOTS]
    print('\n'.join(results))
    sys.exit(any(r.startswith('FAIL') for r in results))
