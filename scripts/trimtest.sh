#!/bin/bash
# trimtest.sh: run the TRIM tests of docs/DESIGN-trim.md, sections 9 and 10, on the server.
#
# Usage:    bash scripts/trimtest.sh <paths|filesystems|ram|engine>
# Preview:  DRY_RUN=1 bash scripts/trimtest.sh <paths|filesystems|ram|engine>
#
# Copies tests/trimtest-on-bob.sh to /tmp/vcmount-dev on the server (in RAM) and
# starts it there. What it does is described at its top: it works on temporary
# copies of the throwaway volumes, which it deletes again.
# "ram" starts tests/trimtest-ram-on-bob.sh instead: made-up images in RAM only.
# "engine" starts tests/trimengine-on-bob.sh: the plugin's own engine as it is in
# src/, with every file system, also on temporary copies. The engine is sent along
# into a folder of its own; the installed plugin is neither used nor changed.
# "engine <pool>" makes the copies on that pool, in a temporary folder.
# The throwaway password is sent through standard input only ("ram" needs none).

set -eu
export MSYS_NO_PATHCONV=1
. "$(cd "$(dirname "$0")" && pwd)/local.sh"
SSH="${BOB_SSH:-/c/Windows/System32/OpenSSH/ssh.exe}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE_DIR="$REPO/src/usr/local/emhttp/plugins/veracrypt.mount/scripts"

REMOTE_DIR=/tmp/vcmount-dev
MORE=()      # what else is sent: files of the engine
case "${1:-}" in
    paths|filesystems) FILE=trimtest-on-bob.sh; INPUT="$REPO/.secrets/throwaway-password" ;;
    ram) FILE=trimtest-ram-on-bob.sh; INPUT=/dev/null ;;
    engine) FILE=trimengine-on-bob.sh; INPUT="$REPO/.secrets/throwaway-password"
            REMOTE_DIR=$REMOTE_DIR/trimengine; MORE=(-C "$ENGINE_DIR" vcmount trim.php format.php) ;;
    *) echo "Usage: bash scripts/trimtest.sh <paths|filesystems|ram|engine>"; exit 1 ;;
esac
REMOTE=$REMOTE_DIR/$FILE
POOL="${2:-}"
[[ "$POOL" =~ ^[a-z0-9_-]*$ ]] || { echo "Not a pool name: $POOL"; exit 1; }
[ -z "$POOL" ] || [ "$1" = engine ] || { echo "Only \"engine\" takes a pool"; exit 1; }
echo "Server:  $HOST"
echo "Copies:  tests/$FILE to $REMOTE"
[ ${#MORE[@]} = 0 ] || echo "         the engine from src/ (vcmount, trim.php, format.php) to $REMOTE_DIR"
echo "Command: bash $REMOTE $1 $POOL"
[ "$INPUT" = /dev/null ] || echo "Input:   the throwaway password, through standard input"
if [ "${DRY_RUN:-0}" = 1 ]; then echo "(preview only, nothing was run)"; exit 0; fi

# One tar stream through the SSH connection.
tar -cf - -C "$REPO/tests" "$FILE" ${MORE[@]+"${MORE[@]}"} \
    | "$SSH" -o BatchMode=yes "$HOST" "mkdir -p $REMOTE_DIR && tar -xf - --no-same-owner -C $REMOTE_DIR"
"$SSH" -o BatchMode=yes "$HOST" "bash $REMOTE $1 $POOL; echo \"[result code on the server: \$?]\"" < "$INPUT"
