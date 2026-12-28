#!/bin/bash
# formattest.sh: test formatting a volume without a file system on the server
# (docs/DESIGN-format.md). What it does there is described at the top of
# tests/formattest-on-bob.sh: it works on copies of throwaway-empty and
# throwaway-400-xfs and deletes them again.
#
# Usage:    bash scripts/formattest.sh
# Preview:  DRY_RUN=1 bash scripts/formattest.sh
#
# Sends the engine from src/ and the test to /tmp/vcmount-dev/format (in RAM); the
# installed plugin is neither used nor changed. The throwaway password goes through
# standard input only.

set -eu
export MSYS_NO_PATHCONV=1
. "$(cd "$(dirname "$0")" && pwd)/local.sh"
SSH="${BOB_SSH:-/c/Windows/System32/OpenSSH/ssh.exe}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE_DIR="$REPO/src/usr/local/emhttp/plugins/veracrypt.mount/scripts"
REMOTE_DIR=/tmp/vcmount-dev/format
FILE=formattest-on-bob.sh

echo "Server:  $HOST"
echo "Copies:  tests/$FILE and the engine (vcmount, trim.php, format.php) to $REMOTE_DIR"
echo "Command: bash $REMOTE_DIR/$FILE"
echo "Input:   the throwaway password, through standard input"
if [ "${DRY_RUN:-0}" = 1 ]; then echo "(preview only, nothing was run)"; exit 0; fi

tar -cf - -C "$REPO/tests" "$FILE" -C "$ENGINE_DIR" vcmount trim.php format.php \
    | "$SSH" -o BatchMode=yes "$HOST" "mkdir -p $REMOTE_DIR && tar -xf - --no-same-owner -C $REMOTE_DIR && chmod 755 $REMOTE_DIR/vcmount"
"$SSH" -o BatchMode=yes "$HOST" "bash $REMOTE_DIR/$FILE; echo \"[result code on the server: \$?]\"" < "$REPO/.secrets/throwaway-password"
