#!/bin/bash
# trimengine-on-bob.sh: the finished TRIM (docs/DESIGN-trim.md) with real volumes and
# every file system. Started by "scripts/trimtest.sh engine", which puts this file and the
# development engine (vcmount, trim.php, format.php) into /tmp/vcmount-dev/trimengine on the server.
# The throwaway password comes on standard input and never appears in a command line.
#
# Why not the engine in the plugin folder: that one works on the server's real volumes.
# This test makes its own copies of the engine (one per file system, in RAM) and changes
# in them, before anything runs: the device names (vctrimtest-<name> instead of
# vcm-<name>, so neither engine sees the volumes of the other), the runtime folder with
# the lock, the settings file, the mount points (/tmp/vctrim/<name>), the names for Samba,
# notifications and the log. It then checks that nothing of the old names is left, and
# stops if there is. So the installed plugin, its volumes and its minute check are not
# touched, and need not be up to date.
#
# What it works on: copies of throwaway volumes, made next to them as
# vcm-trimengine-<name> on the same array disk and deleted at the end by their full names.
# With "engine <pool>" the copies go to that pool instead, into a folder of their own
# (/mnt/<pool>/vcm-trimengine-test, closed to everybody but root), which is made for the
# test and removed again. While it exists, Unraid shows it as a share.
# At the end one of the copies gets a second name for a moment (vcm-trimengine-link), and
# the folder of the copies is shown in a second place (/tmp/vctrim/twice, a bind mount), and in a third one through its share (/tmp/vctrim/plätze).
# The throwaway volumes themselves are only read. Nothing is forced. If something cannot
# be cleaned up, the script says so and leaves it alone.
#
# The volumes are small, so "worth it" starts at 8 MB here instead of 64 MB. All file
# systems are tested side by side; only the time measurement runs alone at the end.
# Do not stop the array meanwhile: the test would notice and end, but the stop waits for it.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
FROM=data/veracrypt          # the throwaway volumes
DIR=$FROM                   # the copies
POOL=${2:-}
[ -z "$POOL" ] || DIR=vcm-trimengine-test
SHARE=/mnt/user/$DIR
WORK=/tmp/vctrim            # mount points, and one folder per group
PREFIX=vctrimtest-          # must not begin with "vcm-", the plugin's own
STATE=/var/local/emhttp/var.ini
# group:throwaway volume. The group is also the name of the volume in the test's settings.
ALL="xfs:throwaway-400-xfs btrfs:throwaway-btrfs exfat:throwaway-exfat fat:throwaway-fat ext4:throwaway-ext4 ntfs:throwaway-ntfs"
# Two file systems with the same ID must not meet, so none of these may be open.
MUST_BE_CLOSED="throwaway-400-xfs throwaway-xfs-copy throwaway-btrfs throwaway-btrfs-copy throwaway-exfat throwaway-fat throwaway-ext4 throwaway-ntfs"

DISK="" MADE="" LINK="" NEW_DIR="" ZPOOL="" PIDS="" FAILED=0

stop() { echo "STOPPED: $*"; exit 1; }
# Without somebody to read it (Ctrl+C on the other side), end and clean up.
say() { echo "$*" 2> /dev/null || exit 1; }

# ---- Clean-up: also after a failure, Ctrl+C or a lost connection
mounted_here() { grep -q " $WORK/$1 " /proc/mounts; }
cleanup() {
    trap - EXIT; trap '' HUP INT TERM PIPE
    local g p f w i left=""
    if [ -n "$PIDS" ]; then
        : > "$WORK/abort"     # every group looks for it before its next step
        for i in $(seq 120); do
            for p in $PIDS; do kill -0 "$p" 2> /dev/null && { sleep 1; continue 2; }; done
            break
        done
    fi
    for g in $ALL; do
        g=${g%%:*}; w=$WORK/work-$g
        for i in 1 2 3; do
            if mounted_here "$g"; then umount "$WORK/$g" 2> /dev/null; fi
            if [ -e "/dev/mapper/$PREFIX$g" ] && ! mounted_here "$g"; then cryptsetup close "$PREFIX$g" 2> /dev/null; fi
            [ -e "/dev/mapper/$PREFIX$g" ] || break
            sleep 1
        done
        if [ -e "/dev/mapper/$PREFIX$g" ] || mounted_here "$g"; then
            left="$left $PREFIX$g"; continue    # its copy is still in use
        fi
        case " $MADE " in *" $g "*) rm -f "$DISK/$DIR/vcm-trimengine-$g" ;; esac
        [ ! -e "$WORK/$g" ] || rmdir "$WORK/$g"
        [ -d "$w" ] || continue
        for f in lock idle linked trimmed trimming yield cancel unlocking stop idle-error stray t-lock t-mark; do rm -f "$w/run/$f"; done
        for f in vcmount trim.php format.php engine-functions.php volumes.json out err finished; do rm -f "$w/$f"; done
        [ ! -d "$w/run" ] || rmdir "$w/run"
        rmdir "$w"
    done
    # Nothing is ever deleted in there: it is the real folder of the copies.
    for g in twice plätze; do
        if grep -q " $WORK/$g " /proc/mounts; then umount "$WORK/$g"; fi
        if [ -d "$WORK/$g" ]; then rmdir "$WORK/$g"; fi
    done
    if [ -d "$WORK" ]; then rm -f "$WORK/abort"; rmdir "$WORK"; fi
    if [ -n "$LINK" ]; then
        rm -f "$DISK/$DIR/vcm-trimengine-link"
        [ ! -e "$DISK/$DIR/vcm-trimengine-link" ] || left="$left $DISK/$DIR/vcm-trimengine-link"
    fi
    if [ -n "$NEW_DIR" ] && [ -d "$NEW_DIR" ]; then rmdir "$NEW_DIR" || left="$left $NEW_DIR"; fi
    for g in $MADE; do [ ! -e "$DISK/$DIR/vcm-trimengine-$g" ] || left="$left $DISK/$DIR/vcm-trimengine-$g"; done
    [ ! -e "$WORK" ] || left="$left $WORK"
    if [ -n "$left" ]; then echo "LEFT BEHIND:$left"; exit 1; fi
    echo "Cleaned up: copies, devices and folders are gone."
}

# ---- What a group uses. $G: its name. $W: its folder. $REAL and $FILE: its copy, by disk
# and by share path. $POINT: where it is mounted.
fails=0
ok() { echo "ok:   $G: $1"; }
bad() { echo "FAIL: $G: $1"; fails=$((fails + 1)); }
note() { echo "      $G: $1"; }
is() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3"; note "expected $1, got $2"; fi; }
mb() { case "$1" in ''|*[!0-9-]*) echo "?" ;; *) echo $(( $1 / 1000000 )) ;; esac; }
step() {
    [ ! -e "$WORK/abort" ] || exit 1
    grep -q '^fsState="Started"' "$STATE" || { bad "the array is being stopped, so this ends here"; exit 1; }
}
vc() { VCMOUNT_CONFIG=$W/volumes.json php "$W/vcmount" "$@"; }
# inside <PHP statements> [argument]: with every function of the group's engine.
inside() { VCMOUNT_CONFIG=$W/volumes.json php -r 'require $argv[1]; '"$1" "$W/engine-functions.php" "${2:-}"; }
# field <PHP expression on $a>: from the engine's JSON answer on standard input.
field() { php -r '$a = json_decode(stream_get_contents(STDIN), true); echo json_encode('"$1"', JSON_UNESCAPED_SLASHES);'; }
listed() { vc list --json | field '$a["volumes"][0]["'"$1"'"] ?? null'; }
remembered() { inside 'echo json_encode(trim_state($argv[2], live_volumes()[$argv[2]]["dm"])["'"$1"'"]);' "$G"; }
sectors() {   # read and written so far, as "123 456"
    local number; number=$(stat -L -c '%t:%T' "/dev/mapper/$PREFIX$G")   # the device's, in hexadecimal
    awk '{ print $3, $7 }' "/sys/dev/block/$((16#${number%:*})):$((16#${number#*:}))/stat"
}
options() { awk -v p="$POINT" '$2 == p { print $4 }' /proc/mounts; }
on_disk() {   # what the copy takes up
    ! mounted_here "$G" || sync -f "$POINT"
    sync "$REAL"
    # ZFS counts only when the pool writes out. That this is enough is checked at the end.
    [ -z "$ZPOOL" ] || zpool sync "$ZPOOL" || echo "zpool sync failed" >&2
    echo $(( $(stat -c %b "$REAL") * 512 ))
}
# From the disk, not from memory: that is what a wrong trim would have emptied.
kept_sum() { dd if="$POINT/kept" bs=1M iflag=direct status=none | sha256sum; }
unlock() {   # unlock and mount through the engine
    step
    local answer
    answer=$(printf '%s\n' "$PW" | vc mount "$G" --json 2> "$W/err")
    if [ "$(echo "$answer" | field '$a["ok"] ?? false')" = true ]; then
        # Or TRIM could not be switched on while it is open.
        is false "$(inside 'echo json_encode(looks_hidden(live_volumes()[$argv[2]]["dm"]));' "$G")" "it is not taken for a hidden volume"
        return
    fi
    bad "could not be mounted: $(echo "$answer" | field '$a["error"] ?? "no answer"')"
    exit 1
}
keep_file() {
    dd if=/dev/urandom of="$POINT/kept" bs=1M count=5 status=none && sync -f "$POINT" || bad "could not write the file to keep"
    SUM=$(kept_sum)
    is "$(sha256sum < "$POINT/kept")" "$SUM" "a file to keep is written and read back from the disk"
}
waste() {   # write as much as half of what is free, at most 120 MB, and delete it
    step
    GONE=$(( $(stat -f -c '%a * %S' "$POINT") / 2 / 1048576 )); [ "$GONE" -le 120 ] || GONE=120
    dd if=/dev/zero of="$POINT/gone" bs=1M count="$GONE" status=none || bad "could not write $GONE MB"
    sync -f "$POINT"; rm "$POINT/gone"; sync -f "$POINT"
    GONE=$(( GONE * 1048576 ))
}
# shrunk <before> <after> <text>: at least 70 % of what was deleted was given back.
shrunk() {
    local said="$3: $(mb "$1") MB on the disk before, $(mb "$2") MB after"
    if [ $(( $1 - $2 )) -ge $(( GONE * 7 / 10 )) ]; then ok "$said"; else bad "$said, although $(mb "$GONE") MB were deleted"; fi
}

# ---- The parts of a group
begin() {   # mount the copy and put a file to keep on it
    unlock
    is '"on"' "$(listed trim_state)" "mounted with TRIM, nothing is in the way"
    keep_file
}
by_command() {
    local before after answer
    waste; before=$(on_disk)
    note "deleted $(mb "$GONE") MB; the engine says $(mb "$(listed freeable_bytes)") MB can be freed"
    answer=$(vc trim "$G" --json 2>&1); after=$(on_disk)
    is '[true,true]' "$(echo "$answer" | field '[$a["ok"], $a["done"] ?? null]')" "vcmount trim runs to its end"
    shrunk "$before" "$after" "vcmount trim"
    is "$SUM" "$(kept_sum)" "the kept file is intact"
}
when_quiet() {
    local before after last now quiet=0 waited=0 a b c try since answer result=no
    waste; before=$(on_disk)
    # As after some minutes without use: until the file system itself is quiet, too.
    last=$(sectors)
    while [ $quiet -lt 5 ] && [ $waited -lt 45 ]; do
        step; sleep 1; waited=$((waited + 1)); now=$(sectors)
        if [ "$now" = "$last" ]; then quiet=$((quiet + 1)); else quiet=0; last=$now; fi
    done
    if [ $quiet -lt 5 ]; then bad "it still reads or writes by itself after $waited s"; else note "quiet by itself after $((waited - 5)) s"; fi
    a=$(sectors); sync -f "$POINT"; b=$(sectors); sleep 1; sync -f "$POINT"; c=$(sectors)
    [[ "$a" =~ ^[0-9]+\ [0-9]+$ ]] || bad "the sector counters cannot be read"
    is "$a, $a" "$b, $c" "sync on a quiet volume reads and writes no sectors"

    since=$(date +%s)
    for try in 1 2 3; do
        step
        vc check --json > /dev/null 2>&1       # notes the state of the volume
        inside '$s = idle_state(); $s[$argv[2]]["since"] = time() - 200; write_marker(IDLE_FILE, json_encode($s));' "$G"
        answer=$(vc check --json 2>&1)
        result=$(inside '$s = trim_state($argv[2], live_volumes()[$argv[2]]["dm"]); echo $s["next"] === 0 && $s["so_far"] === 0 && $s["at"] >= '"$since"' ? "yes" : "no";' "$G")
        [ "$result" = no ] || break
        note "check $try did not finish: trimmed $(echo "$answer" | field '$a["trimmed"] ?? null'), goes on at $(remembered next), busy $(remembered busy), later $(remembered later)"
    done
    after=$(on_disk)
    if [ "$result" = no ]; then bad "three minute checks did not trim it to its end"
    elif [ "$try" = 1 ]; then ok "the minute check trims it to its end"
    else ok "the minute check trims it to its end, but only at check $try: the file system read or wrote by itself"; fi
    is true "$(inside 'echo json_encode(time() - (idle_state()[$argv[2]]["since"] ?? time()) >= 200);' "$G")" "its own reading does not count as use"
    shrunk "$before" "$after" "minute check"
    is "$SUM" "$(kept_sum)" "the kept file is intact"
}
by_dismount() {
    local before after answer began
    waste; before=$(on_disk); step
    began=$SECONDS
    answer=$(vc dismount "$G" --json 2>&1)
    is true "$(echo "$answer" | field '$a["ok"] ?? false')" "dismounted, in $((SECONDS - began)) s"
    if [ -e "/dev/mapper/$PREFIX$G" ]; then bad "it is not locked"; exit 1; fi
    after=$(on_disk)
    shrunk "$before" "$after" "dismount"
    unlock
    is "$SUM" "$(kept_sum)" "mounted again: the kept file is intact"
}
finish() {
    step
    is true "$(vc dismount "$G" --json 2>&1 | field '$a["ok"] ?? false')" "dismounted at the end"
}

group_xfs() { begin; by_command; when_quiet; by_dismount; finish; }
group_btrfs() { group_xfs; }
group_exfat() { group_xfs; }
group_ext4() { begin; by_command; when_quiet; by_dismount; }   # stays mounted for the measurement at the end

# FAT32 and NTFS: the plugin never trims them, and nobody else can either.
never() {
    local before sum
    unlock
    is '"filesystem"' "$(listed trim_state)" "$G: not possible"
    is 0 "$(cat "/sys/block/$(basename "$(readlink -f "/dev/mapper/$PREFIX$G")")/queue/discard_max_bytes")" "its device takes no trims at all"
    case ",$(options)," in *,discard,*) bad "mounted without discard" ;; *) ok "mounted without discard" ;; esac
    waste; before=$(on_disk); sum=$(sha256sum < "$REAL")
    is '[false,3,"filesystem"]' "$(vc trim "$G" --json 2>&1 | field '[$a["ok"], $a["code"], $a["details"]["reason"] ?? null]')" "vcmount trim is refused"
    if fstrim "$POINT" 2> /dev/null; then bad "fstrim by hand is refused"; else ok "fstrim by hand is refused"; fi
    is "$before $sum" "$(on_disk) $(sha256sum < "$REAL")" "nothing was freed, and nothing in the volume file has changed"
    finish
    is "$before" "$(on_disk)" "dismounting frees nothing"
}
group_fat() { never; }
group_ntfs() { never; }

# ---- Checks before anything is changed
trap 'exit 1' HUP INT TERM
trap : PIPE                    # say() notices it and ends; then the clean-up runs
[ "$(id -u)" = 0 ] || stop "needs root"
IFS= read -r PW || [ -n "$PW" ] || stop "no password on standard input"
for p in php cryptsetup fstrim blkid getfattr awk sha256sum; do command -v $p > /dev/null || stop "$p is missing"; done
for f in vcmount trim.php format.php; do php -l "$HERE/$f" > /dev/null || stop "$HERE/$f is missing or has a fault"; done
grep -q '^mdState=STARTED' /proc/mdstat && grep -q '^fsState="Started"' "$STATE" || stop "the array is not started"
grep -q '^mdResync=0' /proc/mdstat || stop "a parity check or rebuild is running; the engine would not trim"
[ "$(awk '/^MemAvailable/ { print $2 }' /proc/meminfo)" -gt 4194304 ] || stop "less than 4 GB of memory free"
[ ! -e "$WORK" ] || stop "$WORK is left from an earlier run; look at it first"
for v in $MUST_BE_CLOSED; do
    ! cat /sys/block/loop*/loop/backing_file 2> /dev/null | grep -q "/$FROM/$v\$" || stop "$v is unlocked; lock it first"
done
need=0
for g in $ALL; do
    [ -f "/mnt/user/$FROM/${g#*:}" ] || stop "/mnt/user/$FROM/${g#*:} does not exist"
    [ ! -e "/dev/mapper/$PREFIX${g%%:*}" ] || stop "$PREFIX${g%%:*} is left from an earlier run; look at it first"
    [ ! -e "$SHARE/vcm-trimengine-${g%%:*}" ] || stop "$SHARE/vcm-trimengine-${g%%:*} exists already; look at it first"
    need=$(( need + $(stat -c %s "/mnt/user/$FROM/${g#*:}") ))
done
[ ! -e "$SHARE/vcm-trimengine-link" ] || stop "$SHARE/vcm-trimengine-link exists already; look at it first"
if [ -n "$POOL" ]; then
    # A pool is mounted at /mnt/<pool>, is no array disk and none of Unraid's own folders.
    [[ "$POOL" =~ ^[a-z][a-z0-9_-]*$ ]] && [[ ! "$POOL" =~ ^(disk[0-9]*|disks|remotes|addons|rootshare|user0?)$ ]] \
        && grep -q " /mnt/$POOL " /proc/mounts || stop "$POOL is not a pool"
    for d in /mnt/*/"$DIR"; do [ ! -e "$d" ] || stop "$d exists already; look at it first"; done
    ! pgrep -x mover > /dev/null || stop "the mover is running"
    DISK=$POOL
else
    DISK=$(getfattr --absolute-names --only-values -n system.LOCATION "$SHARE/throwaway-400-xfs" 2> /dev/null)
    [[ "$DISK" =~ ^disk[0-9]+$ ]] || stop "throwaway-400-xfs is not on an array disk (Unraid says: ${DISK:-nothing})"
fi
DISK=/mnt/$DISK
if [ "$(stat -f -c %T "$DISK")" = zfs ]; then
    ZPOOL=$(awk -v p="$DISK" '$2 == p { sub("/.*", "", $1); print $1 }' /proc/mounts)
    EVERY=$(cat /sys/module/zfs/parameters/zfs_txg_timeout) && [ -n "$ZPOOL" ] && command -v zpool > /dev/null \
        || stop "the ZFS pool of $DISK cannot be asked"
fi
[ "$(df -B1 --output=avail "$DISK" | tail -1)" -gt $(( need + 5368709120 )) ] || stop "less than 5 GB would stay free on $DISK"

mkdir "$WORK" || stop "could not create $WORK"
trap cleanup EXIT
if [ -n "$POOL" ]; then
    mkdir -m 700 "$DISK/$DIR" || stop "could not create $DISK/$DIR"
    NEW_DIR=$DISK/$DIR
    [ -d "$SHARE" ] || stop "$NEW_DIR is not visible as $SHARE"
fi

# ---- The engines of the test
for g in $ALL; do
    g=${g%%:*}; W=$WORK/work-$g
    mkdir "$W" || stop "could not create $W"
    # Not only where it is needed today: every place that names something of the plugin.
    # The engine wants mount points below /mnt, so there the first folder is swapped.
    sed -e "s|'/run/vcmount'|'$W/run'|" \
        -e "s|^const MAPPER_PREFIX = 'vcm-';|const MAPPER_PREFIX = '$PREFIX';|" \
        -e "s|'/boot/config/plugins/veracrypt.mount/volumes.json'|'$W/no-settings'|" \
        -e "s|^const NOTIFY_SCRIPT = .*|const NOTIFY_SCRIPT = '$W/no-notify';|" \
        -e "s|^const SHARE_DIR = .*|const SHARE_DIR = '$W/no-shares';|" \
        -e "s|^const SMB_HOOK = .*|const SMB_HOOK = '$W/no-smb.conf';|" \
        -e "s|openlog('veracrypt.mount'|openlog('vcm-trimengine-test'|" \
        -e "s|/mnt/addons|$WORK|g" \
        -e "s|return plain_mnt_path(\$point)\$|return plain_mnt_path(substr_replace(\$point, '/mnt', 0, 4))|" \
        "$HERE/vcmount" > "$W/vcmount"
    sed -e "s|^const TRIM_MIN = [0-9]*;|const TRIM_MIN = 8000000;|" "$HERE/trim.php" > "$W/trim.php"
    cp "$HERE/format.php" "$W/format.php"
    if [ "$g" = ext4 ]; then   # for the measurement: when it got the lock, and when it says so
        sed -i -e "/^function command_trim(/,/^}/ s|^    \$lock = take_lock(false);|&\n    file_put_contents(RUN_DIR . '/t-lock', sprintf('%.6F', microtime(true)));|" \
            -e "s|^        return trim_pass(|        file_put_contents(RUN_DIR . '/t-mark', sprintf('%.6F', microtime(true)));\n&|" "$W/trim.php"
        [ "$(grep -c "'/t-lock'\|'/t-mark'" "$W/trim.php")" = 2 ] || stop "the engine has changed: the time cannot be measured"
    fi
    [ "$(tail -1 "$W/vcmount")" = 'exit(main($argv));' ] || stop "the engine has changed: its functions cannot be loaded alone"
    sed -e '1d' -e '$d' "$W/vcmount" > "$W/engine-functions.php"
    echo '{"volumes":[{"name":"'"$g"'","file":"'"$SHARE/vcm-trimengine-$g"'","trim":true}]}' > "$W/volumes.json"
    # No engine has been started yet. See that they really are apart from the plugin.
    want="$W/run $W/run/lock $W/run/trimming $PREFIX $W/no-settings $W/no-notify $W/no-shares $W/no-smb.conf 8000000 $WORK/$g"
    have=$(inside 'echo implode(" ", [RUN_DIR, LOCK_FILE, TRIM_FILE, MAPPER_PREFIX, DEFAULT_CONFIG, NOTIFY_SCRIPT, SHARE_DIR,
        SMB_HOOK, TRIM_MIN, load_config()[$argv[2]]["mount_at"]]);' "$g")
    [ "$have" = "$want" ] || stop "the test's engine is not apart from the plugin: $have"
    ! grep -n "/mnt/addons\|'/run/vcmount\|'vcm-'\|/mapper/vcm-'\|openlog('veracrypt" "$W/vcmount" "$W/trim.php" \
        || stop "the test's engine still names something of the plugin (see above)"
done

# ---- The copies
say "Disk: ${DISK##*/} ($(stat -f -c %T "$DISK")). Copying $(( need / 1000000 )) MB of throwaway volumes."
for g in $ALL; do
    src=/mnt/user/$FROM/${g#*:}; g=${g%%:*}; to=$DISK/$DIR/vcm-trimengine-$g
    set -o noclobber; : > "$to" || { set +o noclobber; stop "could not create $to"; }; set +o noclobber
    MADE="$MADE $g"
    cp --sparse=never "$src" "$to" && sync "$to" || stop "could not copy ${src##*/}"
    [ "$(stat -c %s "$SHARE/vcm-trimengine-$g" 2> /dev/null)" = "$(stat -c %s "$src")" ] || stop "the copy of ${src##*/} is not visible in the share"
done
say "Copied after $SECONDS s. Now testing all file systems side by side."

# ---- The groups, each with its own engine and its own lock
for g in $ALL; do
    g=${g%%:*}
    (
        trap - EXIT; trap '' HUP INT PIPE    # the clean-up ends them, between two steps
        G=$g W=$WORK/work-$g REAL=$DISK/$DIR/vcm-trimengine-$g FILE=$SHARE/vcm-trimengine-$g POINT=$WORK/$g
        "group_$g"
        : > "$W/finished"
    ) > "$WORK/work-$g/out" 2>&1 < /dev/null &
    PIDS="$PIDS $!"
done
while :; do
    alive=""
    for p in $PIDS; do ! kill -0 "$p" 2> /dev/null || alive=yes; done
    [ -n "$alive" ] || break
    busy=""
    for g in $ALL; do g=${g%%:*}; [ -e "$WORK/work-$g/finished" ] || busy="$busy $g"; done
    say "... $SECONDS s, at work:$busy"
    sleep 3
done
wait
PIDS=""
for g in $ALL; do
    G=${g%%:*} W=$WORK/work-${g%%:*}
    say ""; say "== $G (${g#*:})"
    say "$(cat "$W/out")"
    FAILED=$(( FAILED + $(grep -c '^FAIL' "$W/out") ))
    [ -e "$W/finished" ] || { say "FAIL: $G: ended before all its checks were done"; FAILED=$((FAILED + 1)); }
done

# ---- What needs the machine for itself, on the ext4 copy
say ""; say "== The rest"
G=ext4 W=$WORK/work-ext4 REAL=$DISK/$DIR/vcm-trimengine-ext4 FILE=$SHARE/vcm-trimengine-ext4 POINT=$WORK/ext4
# As the engine asks: about the open file, as the kernel names it.
is "\"${DISK##*/}\"" "$(inside 'echo json_encode(disk_of((string) live_volumes()["ext4"]["file"]));')" "the engine knows on which disk the file lies"
is "${ZPOOL:+\"$ZPOOL\"}" "$(inside 'echo ltrim(json_encode(zpool_of((string) live_volumes()["ext4"]["file"])), "nul");')" "and in which ZFS pool, if in one"
if mounted_here ext4; then
    slowest=0
    for i in 1 2 3 4 5; do
        rm -f "$W/run/t-lock" "$W/run/t-mark"
        vc trim ext4 --json > /dev/null 2>&1
        took=$(php -r '$t = array_map(fn($f) => (float) @file_get_contents("$argv[1]/run/$f"), ["t-lock", "t-mark"]);
            echo $t[0] && $t[1] ? (int) round(($t[1] - $t[0]) * 1000) : 99999;' "$W")
        [ "$took" -le "$slowest" ] || slowest=$took
    done
    if [ "$slowest" -lt 200 ]; then ok "from the lock to the mark of a trim: at most $slowest ms"; else bad "from the lock to the mark of a trim: $slowest ms, must be below 200"; fi
    if [ -n "$ZPOOL" ]; then
        waste; vc trim ext4 --json > /dev/null 2>&1; now=$(on_disk)
        note "the pool writes out every $EVERY s; waiting for that once"
        step; sleep $((EVERY + 3))
        later=$(( $(stat -c %b "$REAL") * 512 ))
        if [ $((later - now)) -lt 1000000 ] && [ $((now - later)) -lt 1000000 ]; then ok "the size right after zpool sync was the final one: $(mb "$now") MB"
        else bad "the size right after zpool sync was $(mb "$now") MB, but $(mb "$later") MB later"; fi
    fi
    # Which disk the warning about a full disk looks at. It must not take the free space of
    # the share, which is that of all its disks together.
    seen=$(inside '$d = low_disk_now(live_volumes()["ext4"]); $f = disk_free_space($argv[2]);
        echo json_encode([$d["disk"], abs($d["free"] - $f) < 1e9, $d["low"], $d["grow"] > 8000000]);' "$DISK")
    is "[\"${DISK##*/}\",true,false,true]" "$seen" "the full-disk warning looks at this disk, and the file can grow"
    finish
else
    bad "not mounted, so the time until the mark could not be measured"
fi
# Does the engine see through /mnt/user that two names are one file? What it does not
# see there is a limit to be named in the documents, not a fault.
step
LINK=yes   # before it is made, so that the clean-up knows it in any case
if ln "$REAL" "$DISK/$DIR/vcm-trimengine-link"; then
    for names in "$SHARE $SHARE" "$DISK/$DIR $SHARE" "$DISK/$DIR $DISK/$DIR"; do
        one=${names% *}/vcm-trimengine-ext4 two=${names#* }/vcm-trimengine-link
        seen=$(inside '[$one, $two] = explode(" ", $argv[2]); echo find_same_file($one, [$two], file_looker(LOOK_TIMEOUT))["how"] ?? "two files";' "$one $two")
        ids="device:inode $(stat -c %d:%i "$one") and $(stat -c %d:%i "$two")"
        if [ "$seen" = same ]; then ok "a hard link is recognised: $one, $two ($ids)"
        else note "FINDING: a hard link is NOT recognised ($seen): $one, $two ($ids)"; fi
    done
    # By a path that no share leads to: only the number of the file on its disk tells.
    if mkdir "$WORK/twice" && mount --bind "$DISK/$DIR" "$WORK/twice"; then
        for name in ext4 link xfs; do
            seen=$(inside '[$one, $two] = explode(" ", $argv[2]); echo find_same_file($one, [$two], file_looker(LOOK_TIMEOUT))["how"] ?? "two files";' \
                "$SHARE/vcm-trimengine-ext4 $WORK/twice/vcm-trimengine-$name")
            case $name in
                ext4) is same "$seen" "outside the shares: the same file is recognised" ;;
                link) is same "$seen" "outside the shares: a hard link is recognised" ;;
                xfs) is "two files" "$seen" "outside the shares: another file is another file" ;;
            esac
        done
        # And the folder of the share in a third place, with an umlaut in its name. Only
        # the kernel's mount table says what is shown there.
        if mkdir "$WORK/plätze" && mount --bind "$SHARE" "$WORK/plätze"; then
            for name in link xfs; do
                seen=$(inside '[$one, $two] = explode(" ", $argv[2]); echo find_same_file($one, [$two], file_looker(LOOK_TIMEOUT))["how"] ?? "two files";' \
                    "$WORK/plätze/vcm-trimengine-ext4 $WORK/twice/vcm-trimengine-$name")
                case $name in
                    link) is same "$seen" "the share in a place with an umlaut: a hard link is recognised" ;;
                    xfs) is "two files" "$seen" "the share in a place with an umlaut: another file is another file" ;;
                esac
            done
            umount "$WORK/plätze" || bad "the third place could not be unmounted"
        else
            bad "the share could not be shown in a third place"
        fi
        umount "$WORK/twice" || bad "the second place could not be unmounted"
    else
        bad "the folder could not be shown in a second place"
    fi
    rm -f "$DISK/$DIR/vcm-trimengine-link"
    if [ -e "$DISK/$DIR/vcm-trimengine-link" ]; then bad "the hard link could not be deleted"; else LINK=""; fi
else
    LINK=""; note "FINDING: no hard link can be made on ${DISK##*/}, so none can be in the way"
fi
FAILED=$((FAILED + fails))
note "no cipher chain tested: no known throwaway or sample volume that is large enough has one"
say ""
cleanup
if [ "$FAILED" = 0 ]; then say "PASS, all checks, $SECONDS s"; else say "FAILED: $FAILED checks, $SECONDS s"; exit 1; fi
