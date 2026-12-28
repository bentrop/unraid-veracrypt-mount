# Page checks

Shows the plugin's Volumes tab in Unraid's look on your own computer, with made-up
volumes, and checks how it behaves. No server is needed and nothing is mounted: the
page and its script are the real ones from `src/`, only the engine is pretended.

| File | What it is |
| --- | --- |
| `serve.py` | The small web server with the pretend engine (Python, nothing to install) |
| `checks.js` | The checks: what the page shows and sends |
| `run.html` | Runs them at several widths, light and dark, and checks that the table's columns keep their widths |
| `firefox.sh` | Runs `run.html` in a Firefox without a window |

## Unraid's style files

They belong to Unraid and are not part of this repository. Copy them once from your
own server into `.cache/webGui`, which Git ignores (`tower` stands for your server):

```bash
mkdir -p .cache/webGui/javascript
scp -r root@tower:/usr/local/emhttp/webGui/styles .cache/webGui/
scp root@tower:/usr/local/emhttp/webGui/javascript/{dynamix.js,jquery.filetree.js} .cache/webGui/javascript/
```

## Running it

```bash
python tests/page/serve.py            # stop it with Ctrl+C
```

- To look around: open `http://127.0.0.1:48231/`, or `/?dark` for the dark theme.
- All checks: open `http://127.0.0.1:48231/run.html`. It takes about four minutes and
  ends with `PASS`. Keep its tab in front: browsers slow down a tab in the background,
  and checks that wait for something then fail. `/run.html?quick` leaves out what is
  not about TRIM.
- The same in Firefox, which lays out tables differently: `bash tests/page/firefox.sh`,
  or `bash tests/page/firefox.sh quick`.
- Faster: `/run.html?part1`, `?part2` and `?part3` are a third each. Side by side each needs its
  own server, for example `python tests/page/serve.py 48232` and
  `PORT=48232 bash tests/page/firefox.sh part2`.
