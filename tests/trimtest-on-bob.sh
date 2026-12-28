#!/bin/bash
# trimtest-on-bob.sh: does a volume file really shrink when free space inside it
# is trimmed? (docs/DESIGN-trim.md, section 9). Started by scripts/trimtest.sh.
#
# Usage:  bash trimtest-on-bob.sh paths
#         bash trimtest-on-bob.sh filesystems
# The throwaway password comes on standard input and never appears in a command line.
#
# paths:        one XFS volume in four places: array and pool, each opened by its
#               share path (/mnt/user/...) and by its real disk path (tests 1 and 3)
# filesystems:  NTFS, exFAT, FAT32, ext4 and Btrfs on the array, by the share path (test 2)
#
# Each round: copy a throwaway volume to a NEW file "vcm-trimtest-copy", unlock the
# copy with discards allowed, mount it in RAM (/tmp/vcm-trimtest), write one file to
# keep and one to delete, delete it, trim in 8 slices, compare the size of the copy on
# the disk, reopen it and check the kept file, then delete the copy. The throwaway
# volumes themselves are only read. Nothing is forced; if something cannot be cleaned
# up, the script says so and leaves it alone.

set -u
DIR=data/veracrypt
COPY=vcm-trimtest-copy
DM=trimtest-copy             # without "vcm-", so the plugin never takes it for its own
WORK=/tmp/vcm-trimtest
POINT=$WORK/mnt
POOL=/mnt/cache
REAL="" OPEN="" MADE_DIR="" FAILED=0

say() { echo "$*"; }
stop() { say "STOPPED: $*"; exit 1; }
mb() { echo $(( ($1 + 524288) / 1048576 )); }

cleanup() {
    trap - EXIT
    if grep -q " $POINT " /proc/mounts; then umount "$POINT" || { say "LEFT BEHIND: $POINT is still mounted"; exit 1; }; fi
    if [ -e "/dev/mapper/$DM" ]; then cryptsetup close "$DM" || { say "LEFT BEHIND: $DM is still open"; exit 1; }; fi
    if [ -n "$REAL" ]; then rm -f "$REAL"; REAL=""; fi
    if [ -n "$MADE_DIR" ]; then rmdir "$MADE_DIR"; MADE_DIR=""; fi
    rmdir "$POINT" "$WORK" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

open_copy() {   # unlock the copy and mount it
    printf '%s\n' "$PW" | cryptsetup -q tcryptOpen --veracrypt --allow-discards "$OPEN" "$DM" || return 1
    udevadm settle 2>/dev/null
    local type options=nosuid,nodev,noexec
    type=$(blkid -p -s TYPE -o value "/dev/mapper/$DM")
    case "$type" in
        ntfs) type=ntfs3 ;;
        xfs) options=$options,nouuid ;;   # the original may be mounted at the same time
        btrfs) grep -q ' btrfs ' /proc/mounts && { say "a Btrfs volume is mounted; its copy must not be opened"; return 1; } ;;
    esac
    mount -t "$type" -o "$options" "/dev/mapper/$DM" "$POINT"
}
close_copy() { umount "$POINT" && cryptsetup close "$DM" && udevadm settle 2>/dev/null; [ ! -e "/dev/mapper/$DM" ]; }

on_disk() {   # what the copy takes up; ZFS counts only what it has written out
    sync -f "$POINT" 2>/dev/null; sync "$REAL"
    case "$REAL" in "$POOL"/*) [ "$(stat -f -c %T "$REAL")" = zfs ] && zpool sync "${POOL##*/}" ;; esac
    sleep 1
    echo $(( $(stat -c %b "$REAL") * 512 ))
}

round() {   # $1 title  $2 source  $3 real path of the copy  $4 path to open it by
    local title=$1 src=$2 size free used full kept gone before after again share i t0 t1 ms max=0 sum errors=0 sums
    say ""; say "== $title"
    [ -f "$src" ] || { say "skipped: $src does not exist"; return; }
    losetup -n -O BACK-FILE | grep -qF "/${src##*/}" && { say "skipped: $src is open"; return; }
    [ -e "$3" ] && stop "$3 exists already; look at it first"
    size=$(stat -c %s "$src")
    free=$(df -B1 --output=avail "$(dirname "$3")" | tail -1)
    [ "$free" -gt $(( size + 5368709120 )) ] || { say "skipped: less than 5 GB would stay free there"; return; }
    set -o noclobber; : > "$3" || { set +o noclobber; stop "could not create $3"; }; set +o noclobber
    REAL=$3 OPEN=$4
    cp --sparse=never "$src" "$REAL" || { FAILED=1; cleanup_round; return; }
    say "file $(mb "$size") MB on $(stat -f -c %T "$REAL"), opened as $OPEN"
    [ "$(stat -c %s "$OPEN" 2>/dev/null)" = "$size" ] || { say "FAILED: the copy is not visible as $OPEN"; FAILED=1; cleanup_round; return; }
    case "$OPEN" in /mnt/user/*) say "Unraid says it lies on: $(getfattr --absolute-names --only-values -n system.LOCATION "$OPEN" 2>/dev/null)" ;; esac
    open_copy || { say "FAILED: could not open the copy"; FAILED=1; cleanup_round; return; }

    full=$(df -B1 --output=size "$POINT" | tail -1); free=$(df -B1 --output=avail "$POINT" | tail -1)
    kept=$(( free / 10 / 1048576 )); gone=$(( free * 6 / 10 / 1048576 ))
    dd if=/dev/urandom of="$POINT/vcm-kept" bs=1M count=$kept status=none
    dd if=/dev/urandom of="$POINT/vcm-gone" bs=1M count=$gone status=none
    sync -f "$POINT"; sum=$(md5sum < "$POINT/vcm-kept")
    rm "$POINT/vcm-gone"
    before=$(on_disk)
    say "$(blkid -p -s TYPE -o value "/dev/mapper/$DM"): kept $kept MB, deleted $gone MB; on disk before: $(mb "$before") MB"

    size=$(blockdev --getsize64 "/dev/mapper/$DM"); sums=""
    for i in 0 1 2 3 4 5 6 7; do
        t0=$(date +%s%N)
        timeout 60 fstrim -o $(( size / 8 * i )) -l $(( size / 8 )) "$POINT" 2>"$WORK/err" || { errors=$((errors + 1)); [ $errors = 1 ] && say "slice $((i + 1)) says: $(head -1 "$WORK/err")"; }
        t1=$(date +%s%N); ms=$(( (t1 - t0) / 1000000 )); sums="$sums $ms"; [ $ms -gt $max ] && max=$ms
    done
    rm -f "$WORK/err"
    after=$(on_disk); share=$(( $(stat -c %b "$OPEN") * 512 ))
    used=$(df -B1 --output=used "$POINT" | tail -1)
    say "after 8 slices: $(mb "$after") MB on disk (seen by the opened path: $(mb "$share") MB), $(mb "$used") MB used inside; ms per slice:$sums; $errors errors"
    timeout 60 fstrim "$POINT" 2>/dev/null; again=$(on_disk)
    say "after one more full trim: $(mb "$again") MB on disk"

    if close_copy && open_copy && [ "$(md5sum < "$POINT/vcm-kept")" = "$sum" ]; then say "kept file intact after reopening"; else say "FAILED: kept file DAMAGED or the volume did not open again"; FAILED=1; fi
    if [ $(( (before - after) / 1048576 )) -ge $(( gone * 7 / 10 )) ]; then say "RESULT: WORKS, $(mb $((before - after))) MB given back"
    elif [ $(( (before - again) / 1048576 )) -ge $(( gone * 7 / 10 )) ]; then say "RESULT: ONLY AS A FULL TRIM, $(mb $((before - again))) MB given back"
    else say "RESULT: DOES NOT WORK, only $(mb $((before - again))) of $gone MB given back"; fi
    cleanup_round
}
cleanup_round() {
    if grep -q " $POINT " /proc/mounts; then umount "$POINT" || stop "could not unmount the copy"; fi
    if [ -e "/dev/mapper/$DM" ]; then cryptsetup close "$DM" || stop "could not close the copy"; fi
    udevadm settle 2>/dev/null
    rm -f "$REAL"; REAL=""
}

case "${1:-}" in paths|filesystems) ;; *) echo "Usage: bash trimtest-on-bob.sh <paths|filesystems>"; exit 1 ;; esac
IFS= read -r PW || [ -n "$PW" ] || stop "no password on standard input"
for p in cryptsetup fstrim blkid getfattr losetup; do command -v $p >/dev/null || stop "$p is missing"; done
grep -q '^mdState=STARTED' /proc/mdstat || stop "the array is not started"
grep -q '^mdResync=0' /proc/mdstat || stop "a parity check or rebuild is running"
[ ! -e "/dev/mapper/$DM" ] && [ ! -e "$WORK" ] || stop "something is left from an earlier run ($DM or $WORK)"
mkdir -p "$POINT"

# The array disk that holds the throwaway volumes.
SRC=/mnt/user/$DIR
DISK=$(getfattr --absolute-names --only-values -n system.LOCATION "$SRC/throwaway-xfs-copy" 2>/dev/null)
case "$DISK" in disk[0-9]*) DISK=/mnt/$DISK ;; *) stop "throwaway-xfs-copy is not on an array disk (Unraid says: ${DISK:-nothing})" ;; esac

if [ "$1" = paths ]; then
    f=$SRC/throwaway-xfs-copy
    round "array, share path" "$f" "$DISK/$DIR/$COPY" "/mnt/user/$DIR/$COPY"
    round "array, disk path"  "$f" "$DISK/$DIR/$COPY" "$DISK/$DIR/$COPY"
    if [ ! -d "$POOL/${DIR%%/*}" ]; then
        say ""; say "== pool: skipped, the share has no folder on $POOL"
    else
        if [ ! -d "$POOL/$DIR" ]; then
            mkdir "$POOL/$DIR" && MADE_DIR=$POOL/$DIR
            chown --reference="$DISK/$DIR" "$MADE_DIR"; chmod --reference="$DISK/$DIR" "$MADE_DIR"
        fi
        round "pool, share path" "$f" "$POOL/$DIR/$COPY" "/mnt/user/$DIR/$COPY"
        round "pool, disk path"  "$f" "$POOL/$DIR/$COPY" "$POOL/$DIR/$COPY"
    fi
else
    for v in throwaway-ntfs throwaway-exfat throwaway-fat throwaway-ext4 throwaway-btrfs-copy; do
        round "$v" "$SRC/$v" "$DISK/$DIR/$COPY" "/mnt/user/$DIR/$COPY"
    done
fi
cleanup
say ""
[ ! -e "$DISK/$DIR/$COPY" ] && [ ! -e "$POOL/$DIR/$COPY" ] && [ ! -e "/dev/mapper/$DM" ] && [ ! -e "$WORK" ] && say "Cleaned up: copy, device and folder are gone."
exit $FAILED
