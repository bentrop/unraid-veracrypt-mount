#!/bin/bash
# firefox.sh: run all page checks (run.html) in a Firefox without a window, with
# an empty profile of its own, and print the result. serve.py must be running.
#
# Usage:  bash tests/page/firefox.sh [quick]
# FIREFOX=<program> if it is not in the usual place, PORT=<port> as for serve.py.

set -u
url=http://127.0.0.1:${PORT:-48231}
firefox=${FIREFOX:-$(command -v firefox || echo '/c/Program Files/Mozilla Firefox/firefox.exe')}
profile=$(mktemp -d)
curl -sf -d reset=1 "$url/mock" >/dev/null || { echo "serve.py is not running at $url"; exit 1; }
"$firefox" --headless --no-remote --profile "$(cygpath -m "$profile" 2>/dev/null || echo "$profile")" \
    --window-size 1980,1000 "$url/run.html${1:+?$1}" >/dev/null 2>&1 &
pid=$!
result=null
for _ in $(seq 1 400); do
    sleep 1
    result=$(curl -s "$url/result")
    [ "$result" != null ] && break
done
kill "$pid" 2>/dev/null
wait "$pid" 2>/dev/null
rm -rf "$profile"
[ "$result" != null ] || { echo 'no answer from Firefox'; exit 1; }
echo "$result" | python -c 'import json, sys; sys.stdout.reconfigure(encoding="utf-8"); print("\n".join(json.load(sys.stdin)))'
case $result in *'"PASS"]') exit 0 ;; *) exit 1 ;; esac
