#!/bin/bash
# formattest-on-bob.sh: formatting a volume without a file system (docs/DESIGN-format.md)
# with a real VeraCrypt volume made on Windows. Started by scripts/formattest.sh, which puts
# this file and the engine from src/ into /tmp/vcmount-dev/format on the server.
# The throwaway password comes on standard input and never appears in a command line.
#
# For Btrfs and ext4: copies throwaway-empty to vcm-formattest-<type> next to it. For XFS,
# which needs 300 MB: copies throwaway-400-xfs instead and overwrites, in the copy's file
# only, everything between the two VeraCrypt headers, which leaves an empty volume. Before
# that only the first 1 MB: a damaged file system, which must be refused.
# Then, for each copy: asks the engine to mount the copy (it must refuse and change nothing), has it
# formatted, writes a file, dismounts, mounts again, reads the file, dismounts, and compares
# the VeraCrypt headers. The copies are mounted at /mnt/addons/formattest-<type>, without
# saving, so nothing is logged. They are deleted at the end by their full names;
# the originals are only read. Nothing is forced. The installed plugin and its
# settings are not changed; its engine shares only the lock.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
E=$HERE/vcmount
DIR=/mnt/user/data/veracrypt
EMPTY=$DIR/throwaway-empty
LARGE=$DIR/throwaway-400-xfs
export VCMOUNT_CONFIG=$HERE/volumes.json   # no volumes, HTTPS not asked for
FAILED=0
stop() { echo "STOPPED: $*"; exit 1; }
same() { if [ "$1" = "$2" ]; then echo "ok:   $3"; else echo "FAIL: $3 (expected $1, got $2)"; FAILED=1; fi; }

IFS= read -r PASSWORD || [ -n "${PASSWORD:-}" ] || stop "no password on standard input"
for f in "$EMPTY" "$LARGE"; do
    [ -f "$f" ] || stop "$f is not there"
    [ -z "$(losetup -j "$f")" ] || stop "$f is open; dismount it first"
done
for t in xfs btrfs ext4; do
    [ ! -e "$DIR/vcm-formattest-$t" ] || stop "$DIR/vcm-formattest-$t exists already"
    [ ! -e "/dev/mapper/vcm-formattest-$t" ] || stop "formattest-$t is still unlocked"
    [ ! -e "/mnt/addons/formattest-$t" ] || stop "/mnt/addons/formattest-$t exists already"
done
echo '{"volumes": []}' > "$VCMOUNT_CONFIG"

MADE=""
cleanup() {
    trap - EXIT
    local t
    for t in $MADE; do
        [ ! -e "/dev/mapper/vcm-formattest-$t" ] || "$E" dismount "formattest-$t"
        if [ -e "/dev/mapper/vcm-formattest-$t" ]; then
            echo "LEFT BEHIND: formattest-$t is still unlocked, $DIR/vcm-formattest-$t was kept"; FAILED=1
        else
            rm -f "$DIR/vcm-formattest-$t"
        fi
    done
    rm -f "$VCMOUNT_CONFIG"
    [ "$FAILED" = 0 ] && echo PASS || echo FAILED
    exit "$FAILED"
}
trap cleanup EXIT

# printf is part of the shell, so the password is in no command line.
engine_mount() { printf '%s\n' "$PASSWORD" | "$E" mount --file "$DIR/vcm-formattest-$1" --name "formattest-$1" --json "${@:2}" 2> /dev/null; }
field() { php -r '$a = json_decode(stream_get_contents(STDIN), true); echo json_encode('"$1"', JSON_UNESCAPED_SLASHES);'; }
# The headers: the first and the last 128 KB of the file.
headers() { { head -c 131072 "$1"; tail -c 131072 "$1"; } | sha256sum; }

# wipe <file> <KB>: overwrite that much after the first header (128 KB) with zeros, which
# decrypt to noise, as in the unused part of a volume.
wipe() { dd if=/dev/zero of="$1" bs=128K seek=1 count=$(($2 / 128)) conv=notrunc status=none; }
for t in xfs btrfs ext4; do
    echo "--- $t"
    f=$DIR/vcm-formattest-$t
    FROM=$EMPTY; [ $t != xfs ] || FROM=$LARGE
    MADE="$MADE $t"
    cp "$FROM" "$f" || stop "the copy could not be made"
    if [ $t = xfs ]; then
        wipe "$f" 1024
        a=$(engine_mount xfs --format xfs)
        same '[4,"not_empty"]' "$(field '[$a["code"] ?? null, $a["details"]["reason"] ?? $a["error"] ?? null]' <<< "$a")" "damaged at the start: refused"
        size=$(stat -c %s "$f")
        [ $((size % 131072)) = 0 ] || stop "the size of $f is not whole blocks of 128 KB"
        wipe "$f" $((size / 1024 - 256))
        same "$size $(headers "$FROM")" "$(stat -c %s "$f") $(headers "$f")" "emptied, with its size and headers as before"
    fi
    sum=$(sha256sum < "$f")
    a=$(engine_mount $t)
    same '[4,"no_filesystem"]' "$(field '[$a["code"], $a["details"]["reason"] ?? $a["error"] ?? null]' <<< "$a")" "it counts as empty"
    same "$sum" "$(sha256sum < "$f")" "nothing was written"
    begun=$(date +%s)
    a=$(engine_mount $t --format $t)
    same "[true,\"$t\",\"$t\"]" "$(field '[$a["ok"], $a["formatted"] ?? $a["error"] ?? null, $a["volume"]["filesystem"] ?? null]' <<< "$a")" "formatted and mounted ($(($(date +%s) - begun)) s)"
    mountpoint -q "/mnt/addons/formattest-$t" || continue
    same '99:100 777' "$(stat -c '%u:%g %a' "/mnt/addons/formattest-$t")" "the top folder is writable for a share"
    echo precious > "/mnt/addons/formattest-$t/file"
    "$E" dismount "formattest-$t" > /dev/null; same 0 $? "dismounted"
    a=$(engine_mount $t --format $t)
    same '[3,"has_filesystem"]' "$(field '[$a["code"] ?? null, $a["details"]["reason"] ?? null]' <<< "$a")" "a second time it is refused"
    a=$(engine_mount $t)
    same 'true precious' "$(field '$a["ok"]' <<< "$a") $(cat "/mnt/addons/formattest-$t/file" 2> /dev/null)" "the file is still there"
    "$E" dismount "formattest-$t" > /dev/null; same 0 $? "dismounted"
    same "$(headers "$FROM")" "$(headers "$f")" "the VeraCrypt headers are unchanged"
done
