#!/bin/bash
# localtest.sh: run the engine tests that need no server (tests/enginetest-local.sh)
# in this PC's WSL Ubuntu. Needs php there: apt-get install php-cli.
#
# Usage:  bash scripts/localtest.sh         everything
#         bash scripts/localtest.sh trim    only the TRIM sections
#         bash scripts/localtest.sh format  only those about formatting

set -u
cd "$(dirname "$0")/.." || exit 1
export MSYS_NO_PATHCONV=1
here=$(wsl -e wslpath -a "$(cygpath -w "$PWD")" | tr -d '\r\n')
exec wsl -u root --cd "$here" -e unshare -m --propagation private bash tests/enginetest-local.sh "$@"
