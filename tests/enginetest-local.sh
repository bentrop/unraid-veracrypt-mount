#!/bin/bash
# enginetest-local.sh: engine tests that need no Unraid server and no password.
#
# Usage, on any Linux with php and dmsetup, as root (from Windows: scripts/localtest.sh):
#   unshare -m --propagation private bash tests/enginetest-local.sh [trim|format]
# With "trim" or "format" only those sections run, without it everything.
#
# It must run in its own mount namespace (unshare -m): /run, /mnt, /etc/samba and
# /usr/bin are covered there with throwaway copies, so nothing on this computer
# is changed. "Unlocked volumes" are real device-mapper devices on small loop
# files, stacked as cryptsetup stacks them for a cipher chain (tcrypt.c,
# TCRYPT_activate: <name>_2 on the file, <name>_1 on it, <name> on top).
# docker and cryptsetup are small stand-ins. All devices are removed at the end.

set -u
[ "$(id -u)" = 0 ] || { echo "Run as root."; exit 1; }
[ "$(readlink /proc/self/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ] || { echo "Run with: unshare -m --propagation private bash $0"; exit 1; }
ONLY="${1:-}"
case "$ONLY" in ''|trim|format) ;; *) echo "There are no tests called \"$ONLY\"."; exit 1 ;; esac
PLUGIN="$(cd "$(dirname "$0")/.." && pwd)/src/usr/local/emhttp/plugins/veracrypt.mount"
set -- /dev/mapper/vcm-*
[ ! -e "$1" ] || { echo "There are vcm- devices here already; not touching them."; exit 1; }

fails=0
ok() { echo "ok:   $1"; }
bad() { echo "FAIL: $1"; fails=$((fails + 1)); }
same() { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3"; echo "      expected: $1"; echo "      got:      $2"; fi; }

# ---- The sandbox ----------------------------------------------------------
mount -t tmpfs tmpfs /run || exit 1
mkdir -p /run/t/{upper,work,bin,docker,code,vol} /run/udev
cp -r "$PLUGIN/scripts" "$PLUGIN/include" /run/t/code/
cp "$PLUGIN/include/actions.php" /run/t/actions.original   # /mnt is covered below
E=/run/t/code/scripts/vcmount
sed -i 's/\r$//' "$E"; chmod +x "$E"
mkdir -p /run/t/samba
[ -d /etc/samba ] && mount --bind /run/t/samba /etc/samba
mount -t tmpfs tmpfs /mnt || exit 1
mkdir -p /mnt/user/data /mnt/addons /mnt/cache/data
export VCMOUNT_CONFIG=/run/t/volumes.json
export DM_DISABLE_UDEV=1

cat > /run/t/upper/docker <<'STUB'
#!/bin/bash
# Stand-in for docker: a container is a file holding true or false.
S=/run/t/docker
case "$1" in
    version) echo 1 ;;
    inspect)
        name="${!#}"
        [ -f "$S/$name" ] || exit 1
        case "$*" in *Running*) cat "$S/$name" ;; *ExitCode*) echo 0 ;; *) echo "/$name" ;; esac ;;
    stop) name="${!#}"; sleep "$(cat "$S/$name.slow" 2> /dev/null || echo 0)"; echo false > "$S/$name" ;;
    start) echo true > "$S/$2" ;;
    # Only the running ones; -a, for the list of all, is not needed here.
    ps) [ "$2" = -a ] || for f in "$S"/*; do [ "$(cat "$f" 2> /dev/null)" != true ] || echo "${f##*/} "; done ;;
esac
STUB
cat > /run/t/upper/cryptsetup <<'STUB'
#!/bin/bash
# Stand-in for cryptsetup: notes how it was called. Close does something: the
# top device goes, then its helpers. With /run/t/opens it also unlocks, and
# notes the loop device in /run/t/loops.
echo "$*" >> /run/t/cryptsetup.log
if [ "$1" = tcryptOpen ] && [ -e /run/t/opens ]; then
    args=("$@")
    loop=$(losetup -f --show "${args[-2]}") || exit 1
    echo "$loop" >> /run/t/loops
    exec dmsetup create "${args[-1]}" --table "0 $(($(blockdev --getsz "$loop") - 512)) linear $loop 0"
fi
[ "$1" = close ] || exit 0
dmsetup remove "$2" || exit 5
for i in 1 2; do [ ! -e "/dev/mapper/$2_$i" ] || dmsetup remove "$2_$i"; done
STUB
chmod +x /run/t/upper/*
mount -t overlay overlay -o lowerdir=/usr/bin,upperdir=/run/t/upper,workdir=/run/t/work /usr/bin || exit 1

LOOPS=""
cleanup() {
    cd /
    # The disk that does not answer, or nothing here would ever end.
    if [ -e /dev/mapper/t-dead ]; then
        dmsetup resume t-dead; wait 2> /dev/null; umount /mnt/disk3 2> /dev/null; dmsetup remove --retry t-dead
    fi
    for p in /mnt/addons/*; do mountpoint -q "$p" && umount "$p"; done
    # There were none when this started, so every vcm- device is ours. A device
    # under another one only goes after it: three passes for a cipher chain.
    for _ in 1 2 3; do
        for d in /dev/mapper/vcm-*; do
            [ ! -e "$d" ] || dmsetup remove "${d##*/}" 2> /dev/null
        done
    done
    for l in $LOOPS; do losetup -d "$l"; done
    # Those of the cryptsetup stand-in, unless they were detached already.
    [ ! -e /run/t/loops ] || losetup -d "$(tail -1 /run/t/loops)" 2> /dev/null
}
trap cleanup EXIT

# linear <name> <device below>: on a loop device 512 sectors smaller, as an ordinary
# VeraCrypt volume is than its file. They are cut off at the end here, so that the
# file system can be made in the file; headers <file> adds them.
linear() {
    local size; size=$(blockdev --getsz "$2")
    case "$2" in /dev/loop*) size=$((size - 512)) ;; esac
    dmsetup create "$1" --table "0 $size linear $2 0"
}
headers() { truncate -s +256K "$1"; }
# unlocked <name> <file> [chain|""] [size]: what an unlocked volume looks like.
unlocked() {
    truncate -s "${4:-16M}" "$2"; mkfs.ext4 -q -F "$2"; headers "$2"
    local loop; loop=$(losetup -f --show "$2") || exit 1
    LOOPS="$LOOPS $loop"
    if [ "${3:-}" = chain ]; then
        linear "vcm-$1_2" "$loop"; linear "vcm-$1_1" "/dev/mapper/vcm-$1_2"; linear "vcm-$1" "/dev/mapper/vcm-$1_1"
    else
        linear "vcm-$1" "$loop"
    fi
}
mounted() { mkdir -p "/mnt/addons/$1"; mount "/dev/mapper/vcm-$1" "/mnt/addons/$1"; }
# field <PHP expression on $a>: read the engine's JSON answer from standard input.
field() { php -r '$a = json_decode(stream_get_contents(STDIN), true); echo json_encode('"$1"', JSON_UNESCAPED_SLASHES);'; }
# web <action> <name>: the answer the page gets from include/actions.php.
web() { php -r 'require "/run/t/code/include/actions.php"; $p = ["action" => $argv[1], "name" => $argv[2]]; echo json_encode(vcm_handle($p, true, "'"$E"'"));' "$1" "$2"; }

echo '{"volumes": []}' > "$VCMOUNT_CONFIG"

# ---- Everything but TRIM --------------------------------------------------
if [ -z "$ONLY" ]; then

echo "--- a volume with a cipher chain is one volume"
unlocked chain /mnt/user/data/chain.hc chain
mounted chain
list=$("$E" list --json)
same '["chain"]' "$(echo "$list" | field 'array_column($a["volumes"], "name")')" "the list shows the volume once"
same '"/mnt/user/data/chain.hc"' "$(echo "$list" | field '$a["volumes"][0]["file"]')" "its file is found through the chain"

echo "--- a volume whose own name ends in _1 is still shown"
unlocked single_1 /mnt/user/data/single.hc
mounted single_1
same '["chain","single_1"]' "$("$E" list --json | field 'array_column($a["volumes"], "name")')" "both are listed"

echo "--- dismount --all reports each volume once"
same '["chain","single_1"]' "$("$E" dismount --all --json | field 'array_column($a["results"], "name")')" "one result per volume"
same '[]' "$("$E" list --json | field 'array_column($a["volumes"], "name")')" "nothing is left unlocked"

echo "--- the file shown is the one that is open"
unlocked moved /mnt/user/data/old.hc
mounted moved
truncate -s 1M /mnt/user/data/new.hc
echo '{"volumes": [{"name": "moved", "file": "/mnt/user/data/new.hc"}]}' > "$VCMOUNT_CONFIG"
same '"/mnt/user/data/old.hc"' "$("$E" list --json | field '$a["volumes"][0]["file"]')" "mounted: the open file, not the newly saved path"
same 17039360 "$("$E" info moved --json | field '$a["file"]["size_bytes"]')" "the information window measures the open file"
# The same file through its share and through its disk is no change.
echo '{"volumes": [{"name": "moved", "file": "/mnt/cache/data/old.hc"}]}' > "$VCMOUNT_CONFIG"
same '"/mnt/cache/data/old.hc"' "$("$E" list --json | field '$a["volumes"][0]["file"]')" "the same file by its disk path keeps the saved path"
echo '{"volumes": [{"name": "moved", "file": "/mnt/user/data/new.hc"}]}' > "$VCMOUNT_CONFIG"
"$E" dismount moved > /dev/null
same '"/mnt/user/data/new.hc"' "$("$E" list --json | field '$a["volumes"][0]["file"]')" "locked: the saved path"

echo "--- a dismount that outlasts the web request is finished, not cut off"
sed -i 's/^const VCM_TIMEOUT = .*/const VCM_TIMEOUT = 2;/; s/\r$//' /run/t/code/include/actions.php
echo '{"volumes": [{"name": "slow", "file": "/mnt/user/data/slow.hc", "dependents": [{"container": "app", "grace": 60}]}]}' > "$VCMOUNT_CONFIG"
for action in dismount dismount-force dismount-all; do
    echo true > /run/t/docker/app; echo 5 > /run/t/docker/app.slow
    unlocked slow /mnt/user/data/slow.hc
    mounted slow
    same '[true,true]' "$(web $action slow | field '[$a["timed_out"] ?? false, $a["still_running"] ?? false]')" "$action: the page is told it still runs"
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do "$E" busy --json | grep -q '"busy":true' || break; sleep 1; done
    same '"locked"' "$("$E" status slow --json | field '$a["volume"]["state"]')" "$action: the volume ends up locked"
    # Whatever went wrong: a clean start for the next one.
    mountpoint -q /mnt/addons/slow && umount /mnt/addons/slow
    [ ! -e /dev/mapper/vcm-slow ] || dmsetup remove vcm-slow
done

fi

# ---- Formatting a volume without a file system (docs/DESIGN-format.md) ----
if [ "$ONLY" != trim ]; then

cp /run/t/actions.original /run/t/code/include/actions.php   # an earlier test shortens its time limit
# Stand-ins: XFS and Btrfs tools are not on every PC, and only note how they were
# called. With /run/t/<name>.fake, that is run instead. blkid is the real one unless faked.
mkdir -p /run/t/sbin /run/t/sbinwork
for tool in mkfs.xfs mkfs.btrfs; do
    printf '#!/bin/bash\necho "%s $*" >> /run/t/mkfs.log\n[ ! -e /run/t/%s.fake ] || . /run/t/%s.fake\nexit 0\n' $tool $tool $tool > /run/t/sbin/$tool
done
cp "$(readlink -f "$(command -v blkid)")" /run/t/blkid.real
printf '#!/bin/bash\n[ ! -e /run/t/blkid.fake ] || . /run/t/blkid.fake\nexec /run/t/blkid.real "$@"\n' > /run/t/sbin/blkid
chmod +x /run/t/sbin/*
mount -t overlay overlay -o lowerdir=/usr/sbin,upperdir=/run/t/sbin,workdir=/run/t/sbinwork /usr/sbin || exit 1
touch /run/t/opens

new=/mnt/user/data/new.hc
echo '{"volumes":[{"name":"new","file":"'$new'"}]}' > "$VCMOUNT_CONFIG"
noise() { rm -f "$new"; head -c "$1" /dev/urandom > "$new"; }
# The loop devices of earlier unlocks go first: the stand-in leaves them behind.
free_loops() { local l; for l in $(cat /run/t/loops 2> /dev/null); do losetup -d "$l" 2> /dev/null; done; rm -f /run/t/loops; }
open_new() { free_loops; "$E" mount new --json "$@" < /dev/null > /run/t/a; }
got() { field "$1" < /run/t/a; }
locked() { [ -e /dev/mapper/vcm-new ] && echo no || echo yes; }

echo "--- format: a volume without a file system"
noise 64M
open_new
same '[false,4,"no_filesystem",66846720]' "$(got '[$a["ok"], $a["code"], $a["details"]["reason"], $a["details"]["size_bytes"]]')" "the answer says so, and how large it is"
same '[["xfs",false],["btrfs",false],["ext4",true]]' "$(got 'array_map(fn($f) => [$f["type"], $f["fits"]], $a["details"]["formats"])')" "and which file systems fit"
same yes "$(locked)" "it is locked again"
truncate -s 0 "$new"; truncate -s 200M "$new"
open_new
same '["no_filesystem",[false,true,true]]' "$(got '[$a["details"]["reason"], array_column($a["details"]["formats"], "fits")]')" "one full of zeros counts as empty, too"
free_loops
same true "$("$E" mount new < /dev/null 2>&1 | grep -q -- '--format' && echo true)" "over SSH it names the option"

echo "--- format: ext4"
noise 64M
before=$(tail -c 256K "$new" | sha256sum)
open_new --format ext4
same '[true,0,"ext4","ext4","mounted"]' "$(got '[$a["ok"], $a["code"], $a["formatted"], $a["volume"]["filesystem"], $a["volume"]["state"]]')" "formatted and mounted"
same '99:100 777' "$(stat -c '%u:%g %a' /mnt/addons/new)" "the top folder is writable for a share"
echo precious > /mnt/addons/new/file
"$E" dismount new > /dev/null
same "$before" "$(tail -c 256K "$new" | sha256sum)" "what lies outside the unlocked part is untouched"
open_new --format ext4
same '[false,3,"has_filesystem"]' "$(got '[$a["ok"], $a["code"], $a["details"]["reason"]]')" "asked again: refused"
same yes "$(locked)" "and locked"
open_new
same '[true,null,"precious"]' "[$(got '$a["ok"]'),$(got '$a["formatted"]'),\"$(cat /mnt/addons/new/file)\"]" "the file is still there"
"$E" dismount new > /dev/null

echo "--- format: not if it may be damaged"
damaged() {   # damaged <what>
    local sum; sum=$(sha256sum < "$new")
    open_new
    same '[4,"not_empty",null]' "$(got '[$a["code"], $a["details"]["reason"], $a["details"]["formats"] ?? null]')" "$1: no offer"
    open_new --format ext4
    same '[4,"not_empty"]' "$(got '[$a["code"], $a["details"]["reason"]]')" "$1: refused"
    same "$sum yes" "$(sha256sum < "$new") $(locked)" "$1: nothing was written, and it is locked"
}
dd if=/dev/urandom of="$new" bs=64K count=1 conv=notrunc status=none
damaged "the start of a file system is overwritten"
noise 64M
yes 'some text' | head -c 4096 | dd of="$new" bs=4K seek=$((66846720 * 3 / 4 / 4096)) conv=notrunc status=none
damaged "something at three quarters"
noise 64M
yes 'some text' | head -c 512 | dd of="$new" bs=512 seek=$((66846720 / 512 - 1)) conv=notrunc status=none
damaged "something in the last sector"
noise 64M
echo 'exit 8' > /run/t/blkid.fake
open_new --format ext4
same '[4,"unclear"]' "$(got '[$a["code"], $a["details"]["reason"]]')" "contradictory signs: refused"
echo 'exit 4' > /run/t/blkid.fake
open_new
same '[4,"unclear"]' "$(got '[$a["code"], $a["details"]["reason"]]')" "the check fails: not taken for empty"
rm /run/t/blkid.fake

echo "--- format: refused"
noise 64M
sum=$(sha256sum < "$new")
open_new --read-only
same '["read_only",null]' "$(got '[$a["details"]["reason"], $a["details"]["formats"] ?? null]')" "read-only: no offer"
open_new --read-only --format ext4
same 1 "$(got '$a["code"]')" "read-only and --format"
open_new --format ntfs
same 1 "$(got '$a["code"]')" "a file system that is not offered"
open_new --format xfs
same '[3,true]' "$(got '[$a["code"], str_contains($a["error"], "too small")]')" "too small for XFS"
noise 4M; small=$(sha256sum < "$new")
open_new
same '["too_small",null,"yes"]' "$(got '[$a["details"]["reason"], $a["details"]["formats"] ?? null, "'"$(locked)"'"]')" "too small for any: no offer"
open_new --format ext4
same "true $small yes" "$(got '$a["code"] !== 0') $(sha256sum < "$new") $(locked)" "too small for any: refused, and nothing written"
noise 64M; sum=$(sha256sum < "$new")
echo '{"volumes":[{"name":"new","file":"'$new'"},{"name":"inner","file":"'$new'","hidden":true}]}' > "$VCMOUNT_CONFIG"
open_new
same '["hidden",null]' "$(got '[$a["details"]["reason"], $a["details"]["formats"] ?? null]')" "another volume opens a hidden one in this file: no offer"
open_new --format ext4
same '[3,"hidden"]' "$(got '[$a["code"], $a["details"]["reason"]]')" "and refused"
echo '{"volumes":[{"name":"new","file":"'$new'"}]}' > "$VCMOUNT_CONFIG"
id=0123456789abcdef0123456789abcdef
echo "'$E' cancel-unlock --unlock-id $id > /dev/null" > /run/t/blkid.fake
open_new --format ext4 --unlock-id $id
same '[2,"Unlocking was cancelled. The volume was locked again."]' "$(got '[$a["code"], $a["error"]]')" "a cancel after the password was accepted, before formatting"
rm /run/t/blkid.fake
same "$sum yes" "$(sha256sum < "$new") $(locked)" "none of them wrote anything"

echo "--- format: a hidden volume itself"
echo '{"volumes":[{"name":"new","file":"'$new'","hidden":true}]}' > "$VCMOUNT_CONFIG"
rm -f /run/t/cryptsetup.log
open_new --format ext4
same '[true,"ext4"]' "$(got '[$a["ok"], $a["formatted"]]')" "it may be formatted"
same true "$(grep '^tcryptOpen ' /run/t/cryptsetup.log | grep -q -- '--tcrypt-hidden' && echo true)" "and it is the hidden one that was opened"
"$E" dismount new > /dev/null
echo '{"volumes":[{"name":"new","file":"'$new'"}]}' > "$VCMOUNT_CONFIG"

echo "--- format: XFS and Btrfs"
truncate -s 0 "$new"; truncate -s 400M "$new"
rm -f /run/t/mkfs.log
open_new --format xfs
same '["mkfs.xfs -q -K /dev/mapper/vcm-new"]' "$(php -r 'echo json_encode(file("/run/t/mkfs.log", FILE_IGNORE_NEW_LINES), JSON_UNESCAPED_SLASHES);')" "XFS: not forced, nothing discarded"
same '[4,"format_failed"]' "$(got '[$a["code"], $a["details"]["reason"]]')" "a tool that made nothing is noticed"
echo 'echo "no space" >&2; exit 1' > /run/t/mkfs.btrfs.fake; rm /run/t/mkfs.log
open_new --format btrfs
same '["mkfs.btrfs -q -K /dev/mapper/vcm-new"]' "$(php -r 'echo json_encode(file("/run/t/mkfs.log", FILE_IGNORE_NEW_LINES), JSON_UNESCAPED_SLASHES);')" "Btrfs: the same"
same '[4,"format_failed",true,"yes"]' "$(got '[$a["code"], $a["details"]["reason"], str_contains($a["error"], "no space"), "'"$(locked)"'"]')" "a tool that fails: its message, and locked"

echo "--- format: the array is stopped meanwhile"
truncate -s 0 "$new"; truncate -s 400M "$new"
echo 'touch /run/t/formatting; exec sleep 20' > /run/t/mkfs.xfs.fake
begun=$(date +%s)
open_new --format xfs & one=$!
for _ in $(seq 100); do [ -e /run/t/formatting ] && break; sleep 0.1; done
"$E" cancel-unlock --array-stop > /dev/null; wait "$one"
same '["format_failed",true,"yes"]' "$(got '[$a["details"]["reason"], str_contains($a["error"], "being stopped"), "'"$(locked)"'"]')" "formatting is ended, and the volume locked"
same true "$([ $(($(date +%s) - begun)) -lt 10 ] && echo true)" "at once"
rm -f /run/vcmount/stop /run/t/mkfs.xfs.fake /run/t/formatting

echo "--- format: from the page, and without saving"
noise 64M
free_loops
page_mount() { php -r 'require "/run/t/code/include/actions.php"; parse_str($argv[1], $p); echo json_encode(vcm_handle($p, true, "'"$E"'"));' "$1" > /run/t/a; }
page_mount 'action=mount&name=new&password=x&format=swap'
same '[false,"That is not a file system the plugin can make."]' "$(got '[$a["ok"], $a["error"]]')" "an unknown file system"
page_mount 'action=mount&name=new&password=x'
same '"no_filesystem"' "$(got '$a["details"]["reason"]')" "the page is told"
free_loops
page_mount 'action=mount&name=new&password=x&format=ext4'
same '[true,"ext4"]' "$(got '[$a["ok"], $a["formatted"]]')" "and can have it formatted"
"$E" dismount new > /dev/null
noise 64M; free_loops
page_mount "action=mount-once&name=once&file=$new&password=x&format=ext4"
same '[true,"ext4",false]' "$(got '[$a["ok"], $a["formatted"], $a["volume"]["saved"]]')" "a file mounted once"
"$E" dismount once > /dev/null
free_loops
rm -f /run/t/opens "$new" /run/t/cryptsetup.log /run/t/mkfs.btrfs.fake
echo '{"volumes": []}' > "$VCMOUNT_CONFIG"
umount /usr/sbin

fi
if [ "$ONLY" = format ]; then
    echo
    [ "$fails" = 0 ] && echo "PASS" || echo "FAIL: $fails check(s) failed"
    [ "$fails" = 0 ]; exit
fi

# ---- TRIM -----------------------------------------------------------------
# save: new settings from standard input, over whatever is there now.
save() { "$E" save-config --json --revision "$("$E" config --json | field '$a["revision"]' | tr -d '"')"; }
# discards <mount arguments>: whether the unlock asked cryptsetup to pass trims
# on. The mount itself fails afterwards: the stand-in creates no device.
discards() {
    rm -f /run/t/cryptsetup.log
    "$E" mount "$@" < /dev/null > /dev/null 2>&1
    local call; call=$(grep '^tcryptOpen ' /run/t/cryptsetup.log 2> /dev/null) || { echo "not unlocked at all"; return; }
    case " $call " in *" --allow-discards "*) echo yes ;; *) echo no ;; esac
}

echo "--- TRIM is a setting of each volume, off unless switched on"
truncate -s 1M /mnt/user/data/a.hc
one() { echo '{"volumes":[{"name":"a","file":"/mnt/user/data/a.hc"'"$1"'}]}'; }
same true  "$(one '' | save | field '$a["ok"]')" "a volume without the field can be saved"
same false "$("$E" list --json | field '$a["volumes"][0]["trim"]')" "the list shows it as off"
same no    "$(discards a)" "off: unlocked without discards"
same true  "$(one ',"trim":true' | save | field '$a["ok"]')" "trim can be saved"
same true  "$("$E" list --json | field '$a["volumes"][0]["trim"]')" "the list shows it"
same true  "$("$E" config --json | field '$a["volumes"][0]["trim"]')" "it is kept in the saved settings"
refused=$(one ',"trim":true,"hidden":true' | save 2>&1)
same false "$(echo "$refused" | field '$a["ok"]')" "refused together with a hidden volume"
same '"The volume \"a\" cannot have both \"hidden volume\" and TRIM: trimming would destroy the hidden volume."' \
    "$(echo "$refused" | field '$a["error"]')" "the refusal says why"

echo "--- discards are allowed only for a writable, saved volume with TRIM on"
same yes "$(discards a)" "on: unlocked with discards"
same no  "$(discards a --read-only)" "mounted read-only: no discards"
same true "$(one ',"trim":true,"read_only":true' | save | field '$a["ok"]')" "trim on a read-only volume can be saved"
same no  "$(discards a)" "saved as read-only: no discards"
echo '{"volumes":[]}' | save > /dev/null
same no  "$(discards --file /mnt/user/data/a.hc --name once)" "a file mounted once: no discards"

echo "--- TRIM and the hidden volume of the same file, as two volumes"
# two <file with TRIM> <file opened as hidden> [more for the first]
two() { echo '{"volumes":[{"name":"2026","file":"'"$1"'"'"${3-,\"trim\":true}"'},{"name":"inner","file":"'"$2"'","hidden":true},{"name":"b","file":"/mnt/user/data/b.hc","trim":true}]}'; }
saved_ok() { save 2>&1 | field '$a["ok"]'; }
u=/mnt/user/data/a.hc
ln -s a.hc /mnt/user/data/link.hc
same '[false,"\"2026\" has TRIM and \"inner\" opens the hidden volume in the same file: trimming would destroy the hidden volume. Switch TRIM off for \"2026\"."]' \
    "$(two "$u" "$u" | save 2>&1 | field '[$a["ok"], $a["error"]]')" "refused, with both names and what to do"
# There is no /mnt/disk1 here: a disk that is not there must not hide it.
same false "$(two "$u" /mnt/disk1/data/a.hc | saved_ok)" "the hidden one by its disk path"
same false "$(two /mnt/disk1/data/a.hc "$u" | saved_ok)" "TRIM by the disk path"
same false "$(two /mnt/user/data/none.hc /mnt/cache/data/none.hc | saved_ok)" "a file that does not exist now"
same false "$(two "$u" /mnt/user/data/link.hc | saved_ok)" "a link to it"
same false "$(two "$u" /mnt/disk1/data/a.hc ',"trim":true,"read_only":true' | saved_ok)" "also if it is read-only"
same true  "$(two "$u" /mnt/user/data/other.hc | saved_ok)" "another file is no obstacle"
same true  "$(two "$u" /mnt/disk1/data/a.hc '' | saved_ok)" "nor the same one without TRIM"
# A settings file changed by hand.
two "$u" /mnt/disk1/data/a.hc > "$VCMOUNT_CONFIG"
truncate -s 1M /mnt/user/data/b.hc
same '[["2026",false,"off"],["inner",false,"off"],["b",true,"on"]]' \
    "$("$E" list --json | field 'array_map(fn($v) => [$v["name"], $v["trim"], $v["trim_state"]], $a["volumes"])')" "in the file by hand: TRIM counts as off there, and only there"
same '["no","yes"]' "[\"$(discards 2026)\",\"$(discards b)\"]" "it is unlocked without discards, the other volume as before"
same true "$("$E" config --json | saved_ok)" "the page can save the settings again"
one ',"trim":true,"hidden":true' > "$VCMOUNT_CONFIG"
same '[true,"off"]' "$("$E" list --json | field '[$a["ok"], $a["volumes"][0]["trim_state"]]')" "both in one volume by hand: the same"
same no "$(discards a)" "and no discards"
echo '{"volumes":[]}' > "$VCMOUNT_CONFIG"
# Mounted once.
one ',"trim":true' | save > /dev/null
once() { "$E" mount --file "$1" --name once --hidden --json < /dev/null | field '[$a["code"], $a["error"]]'; }
refused='[3,"Refused: \"a\" has the same file and TRIM switched on, which would destroy the hidden volume. Switch TRIM off for \"a\" first."]'
same "$refused" "$(once "$u")" "mounted once as hidden: refused, and why"
same "$refused" "$(once /mnt/cache/data/a.hc)" "also by its disk path"
same "not unlocked at all" "$(discards --file "$u" --name once --hidden)" "it is not unlocked"
one '' | save > /dev/null
same no "$(discards --file "$u" --name once --hidden)" "without TRIM there it is"
# The same file by ways that the path does not show.
kept_by() { echo "$1" | save > /dev/null; }
mkdir -p /mnt/disk1/data /mnt/disk2/data /mnt/rootshare/tower; mount --bind /mnt/user /mnt/rootshare/tower
ln "$u" /mnt/user/data/hard.hc; cp "$u" /mnt/user/data/copy.hc; cp "$u" /mnt/cache/data/a.hc
same false "$(two "$u" /mnt/rootshare/tower/data/a.hc | saved_ok)" "the same folder mounted elsewhere"
same false "$(two /mnt/cache/data/a.hc /mnt/rootshare/tower/data/a.hc | saved_ok)" "that, and the path by its disk"
same false "$(two "$u" /mnt/user/data/hard.hc | saved_ok)" "a hard link"
same true  "$(two "$u" /mnt/user/data/copy.hc | saved_ok)" "a copy is another file"
one ',"trim":true' | save > /dev/null
same "$refused" "$(once /mnt/user/data/hard.hc)" "mounted once as hidden by a hard link: refused"
echo '{"volumes":[]}' | save > /dev/null
d=/mnt/disk1/data/d.hc; g=/mnt/disk2/data/d.hc; truncate -s 1M "$d" "$g"
same true "$(two "$d" "$g" | saved_ok)" "the same path on two disks, both there: two files"
same yes "$(discards 2026)" "TRIM is allowed"
rm "$g"
same no "$(discards 2026)" "one of them is gone, perhaps moved to the other: no TRIM"
same '["on","off"]' "$("$E" list --json | field 'array_slice(array_column($a["volumes"], "trim_state"), 0, 2)')" "the list does not look"
same true "$("$E" config --json | field '["volumes" => array_merge($a["volumes"], [["name" => "new", "file" => "/mnt/user/data/new.hc"]])]' | saved_ok)" "other changes can be saved"
truncate -s 1M "$g"
same yes "$(discards 2026)" "it is back: TRIM as before"
rm "$g"; echo '{"volumes":[]}' | save > /dev/null
same '[false,true]' "$(two "$d" "$g" | save 2>&1 | field '[$a["ok"], str_contains($a["error"], "is not there")]')" "saved anew while it is gone: refused, and why"
echo '{"volumes":[]}' | save > /dev/null
umount /mnt/rootshare/tower; rm /mnt/user/data/{link,b,hard,copy}.hc /mnt/cache/data/a.hc; rm -r /mnt/disk1 /mnt/disk2 /mnt/rootshare

echo "--- TRIM and a hidden volume: a file has other numbers in its share than on its disk"
# As on Unraid. The stand-ins give what lies below /mnt/user, or below the same thing
# mounted elsewhere, a device of its own, and say on which disk it is.
mkdir -p /mnt/disk7/vault '/mnt/disk7/Bü ro' /mnt/user/vault /mnt/disks/twice /mnt/shares /mnt/plätze /mnt/loose
truncate -s 1M /mnt/disk7/vault/a.hc; ln /mnt/disk7/vault/a.hc /mnt/disk7/top.hc; cp /mnt/disk7/vault/a.hc /mnt/disk7/copy.hc
mount --bind /mnt/disk7/vault /mnt/user/vault; mount --bind /mnt/disk7/vault /mnt/disks/twice; mount --bind /mnt/user /mnt/shares; mount --bind /mnt/disk7/vault /mnt/shares/vault
echo 1 > '/mnt/disk7/Bü ro/u.hc'; ln '/mnt/disk7/Bü ro/u.hc' /mnt/disk7/utop.hc; echo 2 > /mnt/disk7/ucopy.hc; mount --bind '/mnt/disk7/Bü ro' /mnt/plätze
truncate -s 1M /mnt/loose/a.hc /mnt/loose/b.hc
cp /usr/bin/stat /run/t/stat-disk
printf '#!/bin/bash\ncase "${!#}" in /mnt/user/*|/mnt/shares/*|/mnt/plätze/*) o=$(/run/t/stat-disk "$@") || exit; echo "99$o" ;; *) exec /run/t/stat-disk "$@" ;; esac\n' > /run/t/stat-share
printf '#!/bin/bash\ncase "${!#}" in /mnt/user/*|/mnt/shares/*|/mnt/plätze/*|/mnt/loose/*) printf disk7 ;; *) echo "no such attribute" >&2; exit 1 ;; esac\n' > /usr/bin/getfattr
# The mount table as on Unraid: it writes a space as \040, but umlauts as they are.
cat > /run/t/mountinfo <<'TABLE'
22 1 0:20 / / rw shared:1 - rootfs rootfs rw
40 22 9:7 / /mnt/disk7 rw,noatime shared:5 - xfs /dev/md7p1 rw
50 22 0:44 / /mnt/user rw,nosuid shared:6 - fuse.shfs shfs rw,user_id=0
51 22 0:44 / /mnt/shares rw,nosuid shared:6 - fuse.shfs shfs rw,user_id=0
52 22 0:44 /Bü\040ro /mnt/plätze rw,nosuid shared:6 - fuse.shfs shfs rw,user_id=0
TABLE
sed -i "s|^const MOUNT_TABLE = .*|const MOUNT_TABLE = '/run/t/mountinfo';|" "$E"
chmod +x /run/t/stat-share /usr/bin/getfattr
mount --bind /run/t/stat-share /usr/bin/stat
s=/mnt/user/vault/a.hc
same false "$(two "$s" /mnt/disk7/top.hc | saved_ok)" "a hard link outside every share"
same false "$(two /mnt/disk7/top.hc "$s" | saved_ok)" "the other way round"
same false "$(two "$s" /mnt/disks/twice/a.hc | saved_ok)" "the folder of the disk mounted a second time"
same false "$(two /mnt/shares/vault/a.hc /mnt/disk7/top.hc | saved_ok)" "a hard link, and all shares mounted a second time"
same true  "$(two "$s" /mnt/disk7/copy.hc | saved_ok)" "a copy outside every share is another file"
same false "$(two /mnt/plätze/u.hc /mnt/disk7/utop.hc | saved_ok)" "a hard link, and a folder with a space and an umlaut mounted a second time"
same true  "$(two /mnt/plätze/u.hc /mnt/disk7/ucopy.hc | saved_ok)" "another file is another file there, too"
same true  "$(two /mnt/loose/a.hc /mnt/loose/b.hc | saved_ok)" "where the place on the disk cannot be told, two files stay two"
echo '{"volumes":[]}' > "$VCMOUNT_CONFIG"
share_loop=$(losetup -f --show "$s")
same '[3,true]' "$("$E" mount --file /mnt/disk7/top.hc --name once --json < /dev/null | field '[$a["code"], str_contains($a["error"], "already in use")]')" "nor can it be opened a second time by that link"
losetup -d "$share_loop"
sed -i "s|^const MOUNT_TABLE = .*|const MOUNT_TABLE = '/proc/self/mountinfo';|" "$E"
umount /usr/bin/stat /mnt/plätze /mnt/shares/vault /mnt/shares /mnt/disks/twice /mnt/user/vault
rm /usr/bin/getfattr; rm -r /mnt/disk7 /mnt/loose; rmdir /mnt/plätze /mnt/user/vault /mnt/disks/twice /mnt/disks /mnt/shares

echo "--- TRIM is not saved while a hidden volume of that file is open"
truncate -s 64M /mnt/user/data/out.hc; ln /mnt/user/data/out.hc /mnt/user/data/hard.hc
hidden_loop=$(losetup -f --show /mnt/user/data/out.hc); LOOPS="$LOOPS $hidden_loop"
# opened_as <sectors> <offset>: what cryptsetup makes of it. 64 MB are 131072 sectors.
opened_as() { [ ! -e /dev/mapper/vcm-once ] || dmsetup remove vcm-once; dmsetup create vcm-once --table "0 $1 linear $hidden_loop $2"; }
out() { echo '{"volumes":[{"name":"'"$1"'","file":"'"${2:-/mnt/user/data/out.hc}"'"'"${3-,\"trim\":true}"'}]}'; }
opened_as 130560 256
same true "$(out x | saved_ok)" "an ordinary volume is open: allowed"
kept_by '{"volumes":[]}'
opened_as 131071 1
same true "$(out x | saved_ok)" "one in the old TrueCrypt format: allowed"
kept_by '{"volumes":[]}'
for less in 0 2 511 513; do
    opened_as $((131072 - less)) 0
    same 3 "$(out x | save 2>&1 | field '$a["code"]')" "smaller by $less sectors, as no ordinary one is: refused"
done
opened_as 40960 90000
said='[3,"Refused: \"once\" is open and looks like a hidden volume in the file of \"x\", which TRIM would destroy. Leave TRIM off for \"x\"."]'
same "$said" "$(out x | save 2>&1 | field '[$a["code"], $a["error"]]')" "a hidden one is open: refused, and why"
same 3 "$(out x /mnt/user/data/hard.hc | save 2>&1 | field '$a["code"]')" "also by another path"
same true "$(out x '' '' | saved_ok)" "without TRIM: allowed"
kept_by '{"volumes":[]}'
kept_by "$(out once '' ',"hidden":true')"
same 3 "$(out once | save 2>&1 | field '$a["code"]')" "opened by the entry that is changed now: refused"
out once > "$VCMOUNT_CONFIG"
same true "$("$E" config --json | field '["volumes" => array_merge($a["volumes"], [["name" => "new", "file" => "/mnt/user/data/new.hc"]])]' | saved_ok)" "TRIM that is saved already does not stop other changes"
dmsetup remove vcm-once; losetup -d "$hidden_loop"; LOOPS="${LOOPS% *}"
echo '{"volumes":[]}' > "$VCMOUNT_CONFIG"
rm /mnt/user/data/{out,hard}.hc

# unit <PHP expression>: a function of trim.php, loaded alone.
unit() { php -r 'define("RUN_DIR", "/run/vcmount"); require "/run/t/code/scripts/trim.php"; echo json_encode('"$1"');'; }
# inside <PHP statements>: the same with every function of the engine, loaded
# from a copy that does not start a command.
sed '/^exit(main(\$argv));$/d' "$E" > /run/t/code/scripts/engine-functions.php
inside() { php -r 'require "/run/t/code/scripts/engine-functions.php"; '"$1" | sed '/^#!/d'; }

echo "--- TRIM: what counts as worth it, a nearly full disk, a parity check"
same 64000000   "$(unit 'trim_worth(105000000)')"     "small volume: never below 64 MB"
same 500000000  "$(unit 'trim_worth(5000000000)')"    "medium: a tenth"
same 1000000000 "$(unit 'trim_worth(900000000000)')"  "large: 1 GB"
same true  "$(unit 'trim_low_disk(4000000000, 1000000000000, 9000000000)')" "4 GB free and 9 GB still to grow: warn"
same false "$(unit 'trim_low_disk(4000000000, 1000000000000, 3000000000)')" "it cannot outgrow the disk: no warning"
same false "$(unit 'trim_low_disk(60000000000, 1000000000000, 90000000000)')" "more than 5 % free: no warning"
printf 'mdState=STARTED\nmdResync=0\nmdResyncPos=0\n' > /run/t/mdstat.idle
printf 'mdState=STARTED\nmdResync=976762552\nmdResyncPos=1234\n' > /run/t/mdstat.check
same false "$(unit 'parity_running("/run/t/mdstat.idle")')"  "no parity check"
same true  "$(unit 'parity_running("/run/t/mdstat.check")')" "a parity check runs"
same false "$(unit 'parity_running("/run/t/mdstat.none")')"  "no array at all: none runs"
same '["disk8","cache",null]' "$(unit '[disk_of("/mnt/disk8/data/a.hc"), disk_of("/mnt/cache/data/a.hc"), disk_of("/root/a.hc")]')" \
    "the disk is read from a disk or pool path"

echo "--- TRIM: a volume named 2026 is measured"
# From here on the engine reads the parity state from a file of the test.
sed -i "s|'/proc/mdstat'|'/run/t/mdstat'|" /run/t/code/scripts/trim.php
file=/mnt/user/data/2026.hc
vol() { echo '{"volumes":[{"name":"2026","file":"'"$file"'"'"$1"'}]}' | save > /dev/null; }
listed() { "$E" list --json | field "$1"; }
unlocked 2026 "$file" "" 600M
mounted 2026
dd if=/dev/urandom of=/mnt/addons/2026/big bs=1M count=300 status=none
sync; rm /mnt/addons/2026/big; sync
vol ',"trim":true'
v='$a["volumes"][0]'
same '"2026"' "$(listed "$v"'["name"]')" "the list shows it under its name"
same true "$(listed "$v"'["on_disk_bytes"] > 300000000')" "what the file takes on the disk"
same true "$(listed "$v"'["freeable_bytes"] >= 280000000 && '"$v"'["freeable_bytes"] <= 330000000')" \
    "what a trim could free: the deleted file"
same true "$(listed "$v"'["can_grow_bytes"] == 600*1048576 + 262144 - '"$v"'["on_disk_bytes"]')" "what the file can still grow by"
same '["on",null,false]' "$(listed '['"$v"'["trim_state"], '"$v"'["trim_last"], '"$v"'["low_disk"]]')" \
    "nothing in the way, nothing remembered"
same true "$(inside '$live = live_volumes()["2026"]; echo json_encode(trim_due(load_config()["2026"], $live));')" \
    "a trim is due"

echo "--- TRIM: why it cannot work"
dm=$(inside 'echo dm_name("/dev/mapper/vcm-2026");')
# Never set the limit of a loop device to 0: the kernel then refuses every other
# value, also after the device is detached. A dm device gets it back with a new
# table.
echo 0 > "/sys/block/$dm/queue/discard_max_bytes"
same '"next_mount"' "$(listed "$v"'["trim_state"]')" "unlocked without discards: from the next mount on"
table=$(dmsetup table vcm-2026)
dmsetup suspend vcm-2026; dmsetup reload vcm-2026 --table "$table"; dmsetup resume vcm-2026
same '"on"' "$(listed "$v"'["trim_state"]')" "unlocked with them: nothing in the way"
# ramfs cannot punch holes, so a loop device on a file there takes no discards.
mkdir -p /mnt/ramfs; mount -t ramfs ramfs /mnt/ramfs
unlocked ramfs /mnt/ramfs/ramfs.hc
mounted ramfs
# (2026 stays saved: a mounted volume cannot be removed from the settings.)
echo '{"volumes":[{"name":"2026","file":"'"$file"'","trim":true},{"name":"ramfs","file":"/mnt/ramfs/ramfs.hc","trim":true}]}' | save > /dev/null
same '"disk"' "$("$E" list --json | field 'array_column($a["volumes"], "trim_state", "name")["ramfs"]')" \
    "the disk under it takes no discards"
"$E" dismount ramfs > /dev/null
vol ',"trim":true'
cp /run/t/mdstat.check /run/t/mdstat
same '"parity"' "$(listed "$v"'["trim_state"]')" "a parity check, and the disk of the file is not known"
cp /run/t/mdstat.idle /run/t/mdstat
same '"on"' "$(listed "$v"'["trim_state"]')" "the check is over"
# Filesystems this computer cannot make: the live entry says what it is.
why() { inside '$live = live_volumes()["2026"]; '"$1"' echo json_encode(trim_obstacle(load_config()["2026"], $live));'; }
same '"filesystem"'  "$(why '$live["filesystem"] = "vfat";')" "FAT32: never"
same '"filesystem"'  "$(why '$live["filesystem"] = "ntfs";')" "NTFS: never"
same null            "$(why '$live["filesystem"] = "exfat";')" "exFAT: yes"
same '"read_only"'   "$(why '$live["read_only"] = true;')" "mounted read-only: no"
# A parity check reads the array disks only: a file on a pool is not held back.
cp /run/t/mdstat.check /run/t/mdstat
same null            "$(why '$live["file"] = "/mnt/cache/data/2026.hc";')" "a parity check: a file on a pool is trimmed"
same '"parity"'      "$(why '$live["file"] = "/mnt/disk8/data/2026.hc";')" "a parity check: a file on an array disk waits"
cp /run/t/mdstat.idle /run/t/mdstat

echo "--- TRIM: what is remembered belongs to one unlocked device"
remember() { inside 'save_trim_state("2026", ["dm" => "'"$1"'", "next" => 0, "left" => '"$2"', "at" => 1000, "freed" => 5, "why" => '"$3"', "low" => true]);'; }
remember "$dm" 0 '"disk"'
same '["disk",{"at":1000,"freed":5},true]' "$(listed '['"$v"'["trim_state"], '"$v"'["trim_last"], '"$v"'["low_disk"]]')" \
    "the list shows it"
remember dm-999 0 '"disk"'
same '["on",null,false]' "$(listed '['"$v"'["trim_state"], '"$v"'["trim_last"], '"$v"'["low_disk"]]')" \
    "another device: start afresh"
remember "$dm" 300000000 null
same false "$(inside 'echo json_encode(trim_due(load_config()["2026"], live_volumes()["2026"]));')" \
    "what a trim could not free is not tried again"
same '[]' "$(inside 'clear_trim_state("2026"); echo json_encode(array_keys(trim_states()));')" "it can be forgotten"

echo "--- TRIM: what the list says without it, and for a locked volume"
vol ''
same '["off",true,null]' "$(listed '['"$v"'["trim_state"], '"$v"'["on_disk_bytes"] > 0, '"$v"'["freeable_bytes"]]')" \
    "off: only the size on the disk"
vol ',"trim":true'
"$E" dismount 2026 > /dev/null
same '["on",null,null,null]' "$(listed '['"$v"'["trim_state"], '"$v"'["on_disk_bytes"], '"$v"'["freeable_bytes"], '"$v"'["can_grow_bytes"]]')" \
    "locked: nothing is measured"

# ---- TRIM: the work itself
# The real fstrim, and stand-ins laid over it: the engine looks in /sbin first,
# which here is a link to /usr/sbin. Each stand-in notes its arguments.
cp /usr/sbin/fstrim /run/t/fstrim-real
fake() {   # fake <shell lines>: until "real" is called
    printf '#!/bin/bash\necho "$*" >> /run/t/fstrim.log\n%s\n' "$1" > /run/t/fstrim-fake
    chmod +x /run/t/fstrim-fake; rm -f /run/t/fstrim.log
    mount --bind /run/t/fstrim-fake /usr/sbin/fstrim
}
real() { umount /usr/sbin/fstrim; }
# constant <name> <value>: change a constant of trim.php in the throwaway copy.
constant() { sed -i "s/^const $1 = [^;]*;/const $1 = $2;/" /run/t/code/scripts/trim.php; }
trim() { "$E" trim 2026 --json 2>&1; }
# waste [MB]: write that much and delete it again.
waste() {
    dd if=/dev/zero of=/mnt/addons/2026/big bs=1M count="${1:-300}" status=none
    sync -f /mnt/addons/2026; rm /mnt/addons/2026/big; sync -f /mnt/addons/2026
}
# full_volume: the volume made anew. As with a real one, the file is on the disk
# in full before anything is trimmed.
full_volume() {
    umount /mnt/addons/2026
    dd if=/dev/zero of=/dev/mapper/vcm-2026 bs=1M oflag=direct status=none 2> /dev/null
    mkfs.ext4 -q -F -E nodiscard /dev/mapper/vcm-2026
    mounted 2026; forget
}
forget() { inside 'clear_trim_state("2026");'; }
state() { inside 'echo json_encode(trim_state("2026", live_volumes()["2026"]["dm"])["'"$1"'"]);'; }
# worked <PHP arguments after $live>: trim_volume() as the engine calls it.
worked() { inside 'echo json_encode(trim_volume("2026", live_volumes()["2026"], '"$1"'));'; }
# slices: offset:length of every call to the stand-in, in units of 64 MiB.
calls() { cat /run/t/fstrim.log 2> /dev/null | wc -l; }   # how many there were
slices() { awk '{ printf "%s%g:%.4g", (NR > 1 ? " " : ""), $2 / 67108864, $4 / 67108864 }' /run/t/fstrim.log; }
# remembered <PHP expression on $s>: what is remembered about the volume.
remembered() { inside '$s = trim_state("2026", live_volumes()["2026"]["dm"]); echo json_encode('"$1"');'; }
# The log socket lies below /run, so here it is a throwaway one.
log_on() {
    mkdir -p /run/systemd/journal; rm -f /run/t/syslog /run/systemd/journal/dev-log; : > /run/t/syslog
    php -r '$s = stream_socket_server("udg:///run/systemd/journal/dev-log", $n, $e, STREAM_SERVER_BIND);
            while (($l = stream_socket_recvfrom($s, 4096)) !== false) { file_put_contents("/run/t/syslog", "$l\n", FILE_APPEND); }' &
    logger=$!
    for _ in $(seq 50); do [ -S /run/systemd/journal/dev-log ] && return; sleep 0.1; done
}
log_off() { sleep 0.3; kill "$logger"; wait "$logger" 2> /dev/null; rm -rf /run/systemd; }
# An array stop counts for everything begun in the same second, so also for the
# checks that follow: take the request away again.
over_stop() { rm /run/vcmount/stop; }
trimming() { for _ in $(seq 50); do [ -e /run/vcmount/trimming ] && return; sleep 0.1; done; echo "no trim began"; }

echo "--- TRIM: the limits are those of the plan"
same '[1073741824,67108864,68719476736,0.5,2,600,1000000,6]' \
    "$(inside 'echo json_encode([TRIM_SLICE, TRIM_SLICE_MIN, TRIM_SLICE_MAX, TRIM_FAST, TRIM_SLOW, TRIM_CALL_TIMEOUT, TRIM_NOTICEABLE, TRIM_COUNTS_LATE]);')" \
    "slices, time limits, what counts as nothing"
same 20 "$(inside 'echo TRIM_AT_DISMOUNT;')" "seconds for it in a dismount"
constant TRIM_COUNTS_LATE 2   # shorter, or the checks below would wait too long

echo "--- TRIM: vcmount trim frees the space of deleted files"
unlocked 2026 "$file" "" 600M
mounted 2026
dd if=/dev/urandom of=/mnt/addons/2026/keep bs=1M count=50 status=none
kept=$(sha256sum < /mnt/addons/2026/keep)
waste
answer=$(trim)
same '[true,0,true,false]' "$(echo "$answer" | field '[$a["ok"], $a["code"], $a["done"], $a["gave_way"]]')" "it runs to its end"
same true "$(echo "$answer" | field '$a["freed_bytes"] > 280000000')" "it says how much was freed"
same true "$(echo "$answer" | field 'preg_match("/\\AFreed 3[0-9][0-9] MB of \"2026\"\\.\\z/", $a["message"]) === 1')" "and in words"
same true "$(listed "$v"'["on_disk_bytes"] < 150000000')" "the file takes less on the disk"
same true "$(listed "$v"'["trim_last"]["freed"] > 280000000 && time() - '"$v"'["trim_last"]["at"] < 10')" "the list has the last result"
same 0 "$(listed "$v"'["freeable_bytes"]')" "the list does not promise what a trim could not free"
same '["on",null]' "$(listed '['"$v"'["trim_state"], '"$v"'["trim_percent"]]')" "the list says it is over"
[ ! -e /run/vcmount/trimming ] && ok "no mark is left behind" || bad "no mark is left behind"
umount /mnt/addons/2026; mounted 2026
same "$kept" "$(sha256sum < /mnt/addons/2026/keep)" "the kept file is intact"
same '[true,0,"There is nothing worth freeing on \"2026\"."]' "$(trim | field '[$a["ok"], $a["code"], $a["message"]]')" "a second time there is nothing to do"

echo "--- TRIM: the log line"
log_on
waste; trim > /dev/null
waste 20; trim > /dev/null
log_off
same 1 "$(grep -c 'freed .* of' /run/t/syslog)" "one line for a trim that was worth it, none for a small one"
same 1 "$(grep -c 'freed 3[0-9][0-9] MB of (name hidden)' /run/t/syslog)" "it says how much, without the name"

echo "--- TRIM: slices"
constant TRIM_SLICE 67108864
fake 'exec /run/t/fstrim-real "$@"'
forget; waste
same true "$(trim | field '$a["freed_bytes"] > 280000000')" "in small slices, too"
same '0:1 1:2 3:4 7:2.379' "$(slices)" "they double while they are quick, the last one takes the rest"
constant TRIM_SLICE 268435456; constant TRIM_FAST 0; constant TRIM_SLOW 0
rm /run/t/fstrim.log; waste; trim > /dev/null
same '0:4 4:2 6:1 7:1 8:1 9:0.3789' "$(slices)" "they halve when they are slow, not below 64 MiB"
constant TRIM_FAST 0.5; constant TRIM_SLOW 2; constant TRIM_SLICE 67108864

# This computer cannot make Btrfs: only the kind is pretended.
rm /run/t/fstrim.log; waste
same true "$(inside '$live = live_volumes()["2026"]; $live["filesystem"] = "btrfs"; echo json_encode(trim_volume("2026", $live, null, true));' | field '$a["done"] && $a["freed"] > 280000000')" \
    "Btrfs is trimmed, too"
same /mnt/addons/2026 "$(cat /run/t/fstrim.log)" "in one go, without places"
real
echo "--- TRIM: ended by its time limit, and on from the same place"
waste
fake '[ "$(wc -l < /run/t/fstrim.log)" -le 2 ] || exec sleep 30
exec /run/t/fstrim-real "$@"'
began=$(date +%s)
log_on
same '[false,false]' "$(worked 'microtime(true) + 3, true' | field '[$a["done"], $a["gave_way"]]')" "no error, only not done"
same true "$(field '$a < 6' <<< $(( $(date +%s) - began )))" "it keeps to its time"
same 201326592 "$(state next)" "the slice that was cut short does not count"
real
fake 'exec /run/t/fstrim-real "$@"'
same '[true,false]' "$(worked 'null, true' | field '[$a["done"], $a["gave_way"]]')" "the next one gets to the end"
same '3:1' "$(slices | cut -d' ' -f1)" "it went on where the first one stopped"
same '[0,true]' "$(inside '$s = trim_state("2026", live_volumes()["2026"]["dm"]); echo json_encode([$s["next"], $s["freed"] > 280000000]);')" \
    "what is remembered covers both parts"
log_off
same 1 "$(grep -c 'freed .* of' /run/t/syslog)" "one log line for both parts"
same 1 "$(grep -c 'freed 3[0-9][0-9] MB of' /run/t/syslog)" "with all that was freed"
real
# An interrupted pass, and nothing left to free by now: that ends it.
log_on
inside 'save_trim_state("2026", ["next" => 469762048, "so_far" => 90000000, "freed" => 5] + trim_state("2026", live_volumes()["2026"]["dm"]));'
same '[0,true]' "$(worked 'null, true' | field '[$a["freed"], $a["done"]]')" "nothing left to free"
log_off
same '[0,0,90000000]' "$(remembered '[$s["next"], $s["so_far"], $s["freed"]]')" "the interrupted pass is closed"
same 1 "$(grep -c 'freed 90 MB of' /run/t/syslog)" "and logged"

echo "--- TRIM: a file deleted in the part a pass has already gone through"
# end_of <file>: where its last piece ends on the volume, in bytes.
end_of() { filefrag -b1 -v "$1" | awk -F'[: .]+' '/^ *[0-9]+:/ { if ($6 + 0 > e) e = $6 + 0 } END { print e }'; }
hanging='[ "$(wc -l < /run/t/fstrim.log)" -le 3 ] || exec sleep 30
exec /run/t/fstrim-real "$@"'
full_volume
dd if=/dev/urandom of=/mnt/addons/2026/early bs=1M count=100 status=none; sync -f /mnt/addons/2026
same true "$(field '$a > 100000000 && $a < 469762048' <<< "$(end_of /mnt/addons/2026/early)")" "the file lies in the first three slices"
fake "$hanging"
worked 'microtime(true) + 3, true' > /dev/null
same 469762048 "$(state next)" "the pass was interrupted behind it"
real
rm /mnt/addons/2026/early
# (Not all 150 MB: ext4 trims a free stretch to its end, also beyond the slice.)
same true "$(trim | field '$a["done"] && $a["freed_bytes"] > 80000000')" "the rest of the pass is freed"
same true "$(listed "$v"'["freeable_bytes"] > 100000000 && '"$v"'["freeable_bytes"] < 130000000')" "the list still offers the deleted file"
same true "$(trim | field '$a["done"] && $a["freed_bytes"] > 100000000')" "the next trim frees it"
same 0 "$(listed "$v"'["freeable_bytes"]')" "then nothing is left to offer"
# The same with little to free: then it is given up, or it would never end.
dd if=/dev/urandom of=/mnt/addons/2026/early bs=1M count=30 status=none; sync -f /mnt/addons/2026
same true "$(field '$a > 30000000 && $a < 469762048' <<< "$(end_of /mnt/addons/2026/early)")" "a small file in the first three slices"
waste 20
fake "$hanging"
worked 'microtime(true) + 3, true' > /dev/null
same 469762048 "$(state next)" "interrupted behind it again"
real
rm /mnt/addons/2026/early
worked 'null, true' > /dev/null
same '[0,true]' "$(inside '$s = trim_state("2026", live_volumes()["2026"]["dm"]); echo json_encode([$s["next"], $s["left"] > 30000000]);')" \
    "a pass that freed little remembers what it left"
same 0 "$(listed "$v"'["freeable_bytes"]')" "and the list does not offer it"
# Freed little itself, but much was deleted behind it.
dd if=/dev/urandom of=/mnt/addons/2026/early bs=1M count=100 status=none; sync -f /mnt/addons/2026
same true "$(field '$a > 100000000 && $a < 469762048' <<< "$(end_of /mnt/addons/2026/early)")" "a large file in the first three slices"
forget; waste 20
fake "$hanging"
worked 'microtime(true) + 3, true' > /dev/null
same 469762048 "$(state next)" "interrupted behind it once more"
real
rm /mnt/addons/2026/early
worked 'null, true' > /dev/null
same true "$(listed "$v"'["freeable_bytes"] > 100000000')" "much is left: the list offers it"
same true "$(trim | field '$a["done"] && $a["freed_bytes"] > 100000000')" "and the next trim frees it"
# Without an interruption, and as much is deleted as the pass frees.
dd if=/dev/urandom of=/mnt/addons/2026/early bs=1M count=100 status=none; sync -f /mnt/addons/2026
same true "$(field '$a > 100000000 && $a < 469762048' <<< "$(end_of /mnt/addons/2026/early)")" "a large file there again"
forget; waste 100
fake '[ "$(wc -l < /run/t/fstrim.log)" != 4 ] || { rm /mnt/addons/2026/early; sync -f /mnt/addons/2026; }
exec /run/t/fstrim-real "$@"'
same '[true,true]' "$(worked 'null, true' | field '[$a["done"], $a["freed"] > 100000000]')" "deleted behind a pass in one go"
real
same null "$(state why)" "the disk is not blamed for it"
same true "$(listed "$v"'["freeable_bytes"] > 100000000')" "the list offers what was deleted"
same true "$(trim | field '$a["done"] && $a["freed_bytes"] > 100000000')" "and the next trim frees it"

echo "--- TRIM: a rest that cannot be freed"
full_volume
fake '[ "$2" -lt 469762048 ] || exit 0
exec /run/t/fstrim-real "$@"'
same true "$(worked 'null, true' | field '$a["done"] && $a["freed"] > 300000000')" "most is freed"
same '[0,null]' "$(remembered '[$s["left"], $s["why"]]')" "worth another pass"
same '[true,true]' "$(worked 'null, true' | field '[$a["done"], $a["freed"] < 1000000]')" "which frees nothing"
same '[true,null]' "$(remembered '[$s["left"] > 64000000, $s["why"]]')" "so the rest is given up, without blaming the disk"
same false "$(inside 'echo json_encode(trim_due(load_config()["2026"], live_volumes()["2026"]));')" "and no further pass is due"
same true "$(listed "$v"'["trim_last"]["freed"] > 300000000')" "the last result stays the one that freed something"
real
fake 'exit 0'
waste 100
same '[true,true]' "$(worked 'null, true' | field '[$a["done"], $a["freed"] < 1000000]')" "then more is deleted that cannot be freed"
same '[true,null]' "$(remembered '[$s["left"] > 160000000, $s["why"]]')" "given up as well, still without blaming the disk"
real

echo "--- TRIM: a disk that counts late"
# As ZFS does: the space is gone from the file a second after fstrim is back.
fake '( sleep 1; exec /run/t/fstrim-real "$@" ) > /dev/null 2>&1 &'
forget; trim > /dev/null   # what the section before left behind
for round in first second third; do
    waste
    same '[true,true]' "$(trim | field '[$a["done"], $a["freed_bytes"] > 280000000]')" "$round trim: what was freed is reported"
    same '[0,true]' "$(listed '['"$v"'["freeable_bytes"], '"$v"'["trim_last"]["freed"] > 280000000]')" "$round trim: and remembered"
done
waste 20
same '[true,true]' "$(worked 'microtime(true) + 2, true' | field '[$a["done"], $a["freed"] > 15000000]')" "a small amount, and past the time limit"
real
fake 'exit 0'
forget; waste
began=$(date +%s)
same '[true,0]' "$(worked 'microtime(true) + 20, false' | field '[$a["done"], $a["freed"]]')" "in a dismount"
same true "$(field '$a < 2' <<< $(( $(date +%s) - began )))" "it does not wait for the count"
same '[0,0,null]' "$(remembered '[$s["next"], $s["left"], $s["why"]]')" "and draws no conclusion"
trim > /run/t/first &
trimming; sleep 1.2; "$E" cancel-unlock --array-stop > /dev/null
wait $!
same '[true,true,"Stopped before it was clear how much was freed of \"2026\"."]' \
    "$(field '[$a["ok"], $a["gave_way"], $a["message"]]' < /run/t/first)" "asked to stop while it waits"
same '[0,0,null,null]' "$(remembered '[$s["next"], $s["left"], $s["why"], $s["at"]]')" "no conclusion either"
over_stop
real

echo "--- TRIM: somebody writes during a pass"
# Into space the file takes up already: less can be freed then, though nothing was.
writes='[ "$(wc -l < /run/t/fstrim.log)" != 1 ] || { dd if=/dev/urandom of=/mnt/addons/2026/meanwhile bs=1M count=2 status=none; sync -f /mnt/addons/2026; }'
full_volume
fake "$writes
exit 0"
same '[true,0,"It is not clear how much was freed of \"2026\": somebody wrote to it meanwhile."]' \
    "$(trim | field '[$a["done"], $a["freed_bytes"], $a["message"]]')" "a disk that frees nothing: not clear yet"
same '[0,0,null,false]' "$(remembered '[$s["next"], $s["left"], $s["why"], $s["worked"]]')" "nothing is concluded"
trim > /dev/null
same '"disk"' "$(state why)" "the next pass, without the writing, shows it"
real; rm /mnt/addons/2026/meanwhile; forget
fake "$writes
( sleep 1; exec /run/t/fstrim-real \"\$@\" ) > /dev/null 2>&1 &"
same '[true,true]' "$(trim | field '[$a["done"], $a["freed_bytes"] > 400000000]')" "a disk that counts late: freed in full"
same '[true,true]' "$(remembered '[$s["left"] < 64000000, $s["worked"]]')" "and little is left"
real
full_volume
fake "$hanging"
same '[false,true]' "$(worked 'microtime(true) + 3, true' | field '[$a["done"], $a["freed"] > 1000000]')" "the first part of a pass is counted at once"
real
fake '( sleep 1; exec /run/t/fstrim-real "$@" ) > /dev/null 2>&1 &'
same '[true,true]' "$(worked 'null, true' | field '[$a["done"], $a["freed"] > 80000000]')" "the second one late, but in full"
same true "$(remembered '$s["left"] < 64000000 && $s["freed"] > 400000000')" "both together are remembered"
real

echo "--- TRIM: the file system is smaller than the volume"
umount /mnt/addons/2026
mkfs.ext4 -q -F /dev/mapper/vcm-2026 300M
# A VeraCrypt file is written in full when it is made, also behind the file system.
dd if=/dev/urandom of=/dev/mapper/vcm-2026 bs=1M seek=300 count=299 oflag=direct status=none
mounted 2026; forget
waste 150
fake '/run/t/fstrim-real "$@" 2>&1 | tee -a /run/t/fstrim.said >&2; exit "${PIPESTATUS[0]}"'
same '[true,true,true]' "$(trim | field '[$a["ok"], $a["done"], $a["freed_bytes"] > 140000000]')" "a slice past its end is the end, not an error"
same '0:1 1:2 3:4 7:2.379' "$(slices)" "there was such a slice"
same 1 "$(grep -c 'Invalid argument' /run/t/fstrim.said)" "and fstrim refused it"
same 0 "$(state next)" "the next trim begins at the start"
real
umount /mnt/addons/2026
mkfs.ext4 -q -F /dev/mapper/vcm-2026
mounted 2026; forget

echo "--- TRIM: a disk that gives nothing back"
waste
fake 'exit 0'
same '[true,0]' "$(trim | field '[$a["ok"], $a["freed_bytes"]]')" "nothing freed is no error"
same '"disk"' "$(listed "$v"'["trim_state"]')" "it is not tried again before the next mount"
same '[false,3,"disk"]' "$(trim | field '[$a["ok"], $a["code"], $a["details"]["reason"]]')" "and refused from now on"
real; forget
fake 'echo "fstrim: $5: the discard operation is not supported" >&2; exit 1'
same '[true,0,false]' "$(trim | field '[$a["ok"], $a["freed_bytes"], $a["done"]]')" "the same if fstrim says so"
same 1 "$(wc -l < /run/t/fstrim.log)" "after one slice"
same '"disk"' "$(listed "$v"'["trim_state"]')" "remembered as well"
real; forget
fake 'echo "fstrim: $5: FITRIM ioctl failed: Input/output error" >&2; exit 1'
same '[false,1]' "$(trim | field '[$a["ok"], $a["code"]]')" "any other fault is an error"
same '[0,null]' "$(remembered '[$s["next"], $s["why"]]')" "nothing is remembered of it"
[ ! -e /run/vcmount/trimming ] && ok "no mark is left behind" || bad "no mark is left behind"
log_on
same true "$("$E" trim 2026 --start --json | field '$a["ok"]')" "the same in the background"
for _ in $(seq 50); do grep -q failed /run/t/syslog && break; sleep 0.1; done
log_off
same 1 "$(grep -c 'freeing the space of (name hidden) failed' /run/t/syslog)" "the log says so"
same 0 "$(grep -c '2026:\|addons' /run/t/syslog)" "without the name or the path"
real
fake '[ "$(wc -l < /run/t/fstrim.log)" -le 3 ] || { echo "fstrim: $5: FITRIM ioctl failed: Input/output error" >&2; exit 1; }
exec /run/t/fstrim-real "$@"'
same '[false,1]' "$(trim | field '[$a["ok"], $a["code"]]')" "a fault in a later slice"
same '[469762048,true]' "$(remembered '[$s["next"], $s["so_far"] > 100000000]')" "what was freed before it is remembered"
real; forget; waste
fake 'exec > /dev/null 2>&1; sleep 0.3; kill -TERM "$PPID"; sleep 0.1; kill -TERM $$'
same '[true,false,true]' "$(trim | field '[$a["ok"], $a["done"], $a["gave_way"]]')" "ended by a signal that also went to fstrim: no fault"
real
fake 'exec /run/t/fstrim-real "$@"'
mkdir /run/vcmount/trimming
same '[false,1]' "$(trim | field '[$a["ok"], $a["code"]]')" "if it cannot be marked, it does not begin"
[ ! -e /run/t/fstrim.log ] && ok "fstrim was not called" || bad "fstrim was not called"
rmdir /run/vcmount/trimming
real

echo "--- TRIM: while it runs"
fake 'sleep 0.4; exec /run/t/fstrim-real "$@"'
forget
trim > /run/t/first &
trimming
same '["working",true]' "$(listed '['"$v"'["trim_state"], is_int('"$v"'["trim_percent"])]')" "the list says so, with the progress"
same '[true,0,"Space on \"2026\" is already being freed."]' "$(trim | field '[$a["ok"], $a["code"], $a["message"]]')" "asked for again: already at it"
wait $!
same '[true,true,true]' "$(field '[$a["ok"], $a["done"], $a["freed_bytes"] > 280000000]' < /run/t/first)" "the first one ran on to its end"
waste
trim > /run/t/first &
trimming; sleep 0.6; "$E" cancel-unlock --array-stop > /dev/null
wait $!
same '[true,false,true]' "$(field '[$a["ok"], $a["done"], $a["gave_way"]]' < /run/t/first)" "an array stop ends it"
over_stop
echo '{"name":"2026","pid":'$$',"start":"1","alone":true,"percent":5}' > /run/vcmount/trimming
same null "$(inside 'echo json_encode(trim_running());')" "a mark whose process number went to another program does not count"
rm /run/vcmount/trimming
real

echo "--- TRIM: a quiet one stops when the volume is used"
forget; waste
( for i in $(seq 100); do dd if=/dev/zero of=/mnt/addons/2026/used bs=4k count=1 oflag=direct status=none; sleep 0.02; done ) &
user=$!
same '[false,true]' "$(worked 'null, true, true' | field '[$a["done"], $a["gave_way"]]')" "somebody writes: it gives way"
kill "$user"; wait "$user" 2> /dev/null
# ext4 itself writes for some seconds after a change and after mkfs, and once
# within 5 seconds after mounting it reads its maps of the free space. All that is
# use, too. Unmounting ends the first, the options prevent the others.
umount /mnt/addons/2026; mount -o noinit_itable,no_prefetch_block_bitmaps /dev/mapper/vcm-2026 /mnt/addons/2026
same '[true,false]' "$(worked 'null, true, true' | field '[$a["done"], $a["gave_way"]]')" "nobody does: it runs to its end"

echo "--- TRIM: files written meanwhile are intact"
constant TRIM_SLICE_MAX 67108864
# The writer takes up again what a trim frees, which can look like nothing freed.
# Without the wait for that, as many trims as possible run beside it.
constant TRIM_COUNTS_LATE 0
mkdir /mnt/addons/2026/new; rm -f /run/t/sums
( for i in $(seq 200); do
      dd if=/dev/urandom bs=1M count=1 status=none | tee "/mnt/addons/2026/new/$i" | sha256sum >> /run/t/sums
      # Something to free all the time, and holes where the next file may go.
      dd if=/dev/zero of=/mnt/addons/2026/gone bs=1M count=3 status=none
      sync -f /mnt/addons/2026; rm /mnt/addons/2026/gone
  done ) &
writer=$!
done=0
while kill -0 "$writer" 2> /dev/null; do trim | grep -q '"done":true' && done=$((done + 1)); done
wait "$writer"
[ "$done" -ge 3 ] && ok "it was trimmed meanwhile ($done times)" || bad "it was trimmed meanwhile ($done times)"
umount /mnt/addons/2026; mounted 2026
same "$(cat /run/t/sums)" "$(for i in $(seq 200); do sha256sum < "/mnt/addons/2026/new/$i"; done)" "all 200 files are right"
rm -r /mnt/addons/2026/new
constant TRIM_SLICE_MAX 68719476736; constant TRIM_SLICE 1073741824; constant TRIM_COUNTS_LATE 2

echo "--- TRIM: in the background"
forget; waste
began=$(date +%s%N)
same '[true,0]' "$(web trim 2026 | field '[$a["ok"], $a["code"]]')" "the page starts it"
same true "$(field '$a < 2000' <<< $(( ($(date +%s%N) - began) / 1000000 )))" "the answer comes within 2 seconds"
for _ in $(seq 50); do [ "$(listed "$v"'["on_disk_bytes"] < 150000000')" = true ] && break; sleep 0.1; done
same true "$(listed "$v"'["on_disk_bytes"] < 150000000')" "the space is freed soon after"
for _ in $(seq 50); do "$E" busy --json | grep -q '"busy":false' && break; sleep 0.1; done
same '[false,1]' "$(web trim '2026 --all' | field '[$a["ok"], $a["code"]]')" "the page cannot send anything but a name"
same '"There is nothing worth freeing on \"2026\"."' "$("$E" trim 2026 --start --json | field '$a["message"]')" "nothing to free: said at once"

echo "--- TRIM: while it writes out what waits in memory"
cp /usr/bin/sync /run/t/sync-real
printf '#!/bin/bash\n[ -e /run/vcmount/trimming ] && echo marked >> /run/t/sync.log || echo unmarked >> /run/t/sync.log\nsleep 1.5\nexec /run/t/sync-real "$@"\n' > /run/t/sync-fake
chmod +x /run/t/sync-fake
forget; waste
mount --bind /run/t/sync-fake /usr/bin/sync
began=$(date +%s%N)
same '[true,0]' "$("$E" trim 2026 --start --json | field '[$a["ok"], $a["code"]]')" "it is started"
same true "$(field '$a < 1400' <<< $(( ($(date +%s%N) - began) / 1000000 )))" "the answer does not wait for it"
for _ in $(seq 80); do [ "$(listed "$v"'["trim_last"] !== null')" = true ] && break; sleep 0.1; done
umount /usr/bin/sync
same true "$(listed "$v"'["trim_last"]["freed"] > 280000000')" "the space is freed"
same marked "$(cat /run/t/sync.log)" "once, and others can see by then that a trim runs"

echo "--- TRIM: ended after its time"
constant TRIM_CALL_TIMEOUT 8; constant TRIM_SLICE 67108864; constant TRIM_SLICE_MAX 67108864
forget; waste
fake 'sleep 0.8; exec /run/t/fstrim-real "$@"'
trim > /run/t/first
same '[true,false,false,true]' "$(field '[$a["ok"], $a["done"], $a["gave_way"], str_contains($a["message"], "The next time goes on from there.")]' < /run/t/first)" "by hand: all slices together have one limit"
same true "$(remembered '$s["next"] > 0')" "the place is remembered"
real
constant TRIM_CALL_TIMEOUT 600; constant TRIM_SLICE 1073741824; constant TRIM_SLICE_MAX 68719476736

echo "--- TRIM: the work itself refuses what must not be trimmed"
forget; waste
fake 'exit 0'
refuses() { inside '$live = live_volumes()["2026"]; $live["filesystem"] = "'"$1"'";
    try { trim_volume("2026", $live, null, true); echo "done"; } catch (Fail $e) { echo $e->getCode(); }'; }
same '3 3 3' "$(refuses ntfs) $(refuses vfat) $(refuses '')" "NTFS, FAT32, and an unknown one"
same 0 "$(calls)" "fstrim is not called"
[ ! -e /run/vcmount/trimming ] && ok "no mark is left behind" || bad "no mark is left behind"
real; forget

echo "--- TRIM: refused with the reason"
refusal() { "$E" trim 2026 ${1:-} --json | field '[$a["ok"], $a["code"], $a["details"]["reason"]]'; }
vol ''
same '[false,3,"off"]' "$(refusal)" "TRIM is off"
vol ',"trim":true'
mount -o remount,ro /mnt/addons/2026
same '[false,3,"read_only"]' "$(refusal)" "mounted read-only"
mount -o remount,rw /mnt/addons/2026
cp /run/t/mdstat.check /run/t/mdstat
same '[false,3,"parity"]' "$(refusal --start)" "a parity check, also with --start"
cp /run/t/mdstat.idle /run/t/mdstat
"$E" dismount 2026 > /dev/null
same '[false,3,"locked"]' "$(refusal)" "a locked volume"
same '[false,1]' "$("$E" trim other --json | field '[$a["ok"], $a["code"]]')" "a volume that is not saved"
same 1 "$("$E" trim > /dev/null 2>&1; echo $?)" "no name"

echo "--- TRIM: everybody else goes first"
same '["/run/vcmount/yield",10,1,3]' "$(inside 'echo json_encode([YIELD_FILE, YIELD_WAIT, YIELD_OVER, YIELD_LOOKS], JSON_UNESCAPED_SLASHES);')" "the limits are those of the plan"
# A slice of 30 seconds that notes when it is asked to end, and then takes as
# long as fstrim.slow says. $1: what it does first, if anything.
long_slice() {
    fake "${1:-}"'
trap "kill \$!; sleep \$(cat /run/t/fstrim.slow 2> /dev/null || echo 0); echo ended >> /run/t/fstrim.ended; exit 143" TERM
sleep 30 > /dev/null 2>&1 &
echo $$ > /run/t/fstrim.pid
wait'
}
# in_slice <command>: run it in the background until it is in such a slice.
# $job is its process, $engine that of the engine that trims.
in_slice() {
    rm -f /run/t/fstrim.pid /run/t/fstrim.ended
    "$@" > /run/t/first 2>&1 &
    job=$!
    for _ in $(seq 100); do [ -s /run/t/fstrim.pid ] && break; sleep 0.1; done
    engine=$(field '$a["pid"]' < /run/vcmount/trimming)
}
# timed <file> <command>: its answer goes to the file, its code and time in
# milliseconds to <file>.end.
timed() {
    local to="$1" began code; shift
    began=$(date +%s%N); "$@" > "$to" 2>&1; code=$?
    echo "[$code,$(( ($(date +%s%N) - began) / 1000000 ))]" > "$to.end"
}
ended() { [ -e /run/t/fstrim.ended ] && echo yes || echo no; }
unlock_again() { unlocked 2026 "$file" "" 600M; mounted 2026; waste 100; }

unlock_again
# The minute check only works while the array is started.
mount -t tmpfs tmpfs /var/local; mkdir /var/local/emhttp; echo 'mdState="STARTED"' > /var/local/emhttp/var.ini
rm -f /run/t/docker/*; echo true > /run/t/docker/app
echo '{"volumes":[{"name":"2026","file":"'"$file"'","trim":true,"idle_lock":5},
    {"name":"other","file":"/mnt/user/data/other.hc","trim":true,"dependents":[{"container":"app","grace":1}]}]}' | save > /dev/null

long_slice
in_slice trim
same '[true,false]' "$("$E" busy --json | field '[$a["ok"], $a["busy"]]')" "a trim alone does not count as busy"
timed /run/t/a "$E" check --json
same '[true,true,[]]' "$(field '[$a["ok"], $a["busy"] ?? false, $a["stopped"]]' < /run/t/a)" "the minute check leaves everything for later"
same '[true,true]' "$(field '[$a[0] === 0, $a[1] < 2000]' < /run/t/a.end)" "and is back at once"
same true "$(cat /run/t/docker/app)" "also the dependent of a locked volume"
timed /run/t/a "$E" trim other --json
same '[6,true]' "$(field '[$a[0], $a[1] < 1000]' < /run/t/a.end)" "a trim of another volume is refused"
same no "$(ended)" "neither has stopped the trim"
timed /run/t/a "$E" fix-top 2026 & one=$!
timed /run/t/b "$E" start-dependents --all & two=$!
wait "$one" "$two" "$job"
same '[0,true]' "$(field '[$a[0], $a[1] < 12000]' < /run/t/a.end)" "two actions at once: one is done"
same '[0,true]' "$(field '[$a[0], $a[1] < 12000]' < /run/t/b.end)" "and so is the other"
same '[yes,[true,false,true]]' "[$(ended),$(field '[$a["ok"], $a["done"], $a["gave_way"]]' < /run/t/first)]" "the trim gave way"
real
same '["app"]' "$("$E" check --json | field '$a["stopped"]')" "the next minute check stops the dependent"
[ -e /run/vcmount/yield ] && ok "a request is left behind" || bad "a request is left behind"
same '[true,true,false]' "$(trim | field '[$a["ok"], $a["done"], $a["gave_way"]]')" "it does not stop a later trim"
waste 100

long_slice
in_slice trim
timed /run/t/a "$E" cancel-unlock --array-stop &
began=$(date +%s%N)
wait "$job"
same true "$(field '$a < 8000' <<< $(( ($(date +%s%N) - began) / 1000000 )))" "an array stop ends it in under 8 seconds"
same '[yes,true]' "[$(ended),$(field '$a["gave_way"]' < /run/t/first)]" "by asking it"
over_stop

echo "--- TRIM: one inside a dismount"
# As a dismount does: under the lock, with more to do afterwards.
in_slice inside '$lock = take_lock(); echo json_encode(trim_volume("2026", live_volumes()["2026"], null, false)), "\n"; sleep(30);'
same true "$("$E" busy --json | field '$a["busy"]')" "it counts as busy"
timed /run/t/a "$E" dismount 2026
same yes "$(ended)" "it is cut short as well"
# Half a second until the trim notices, a second without one.
same '[6,true]' "$(field '[$a[0], $a[1] > 1000 && $a[1] < 3000]' < /run/t/a.end)" "but the lock stays taken: nobody waits for that"
kill "$engine"; wait "$job"
same '[false,true]' "$(field '[$a["done"], $a["gave_way"]]' < /run/t/first)" "the trim says that it gave way"

echo "--- TRIM: one that does not stop"
constant YIELD_WAIT 3
# Only the mark of a trim, and a lock that is never let go.
flock /run/vcmount/lock sleep 30 & holder=$!
sleep 0.2
# marked <pid>: "<pid> <when it began>", as a request says who waits.
marked() { inside 'echo "'"$1"' " . process_start("'"$1"'");'; }
inside 'write_marker(TRIM_FILE, json_encode(["name" => "2026", "pid" => '"$holder"', "start" => process_start("'"$holder"'"), "alone" => true]));'
is_busy() { "$E" busy --json | field '$a["busy"]'; }
true & gone=$!; wait "$gone"
echo "$gone 1" > /run/vcmount/yield
same false "$(is_busy)" "a request whose process is gone does not count as busy"
timed /run/t/a "$E" dismount 2026 & one=$!
began=$(date +%s%N)
"$E" dismount --all > /dev/null 2>&1 & two=$!
for _ in $(seq 20); do busy=$(is_busy); [ "$busy" = true ] && break; done
same true "$busy" "one that waits does"
rm /run/vcmount/yield
for _ in $(seq 10); do [ -e /run/vcmount/yield ] && break; sleep 0.1; done
[ -e /run/vcmount/yield ] && ok "a request that got lost is made again" || bad "a request that got lost is made again"
kill -TERM "$two"; wait "$two"
same '[6,true]' "[$?,$(field '$a < 2700' <<< $(( ($(date +%s%N) - began) / 1000000 )))]" "a stop signal ends the wait for the lock"
wait "$one"
same '[6,true]' "$(field '[$a[0], $a[1] >= 3000 && $a[1] < 5000]' < /run/t/a.end)" "the wait has an upper limit"
pkill -P "$holder"; wait "$holder"
same false "$(is_busy)" "nobody waits any more, and the lock is free"
marked $$ > /run/vcmount/yield
same true "$(is_busy)" "the lock is free, but somebody is about to take it: busy"
rm /run/vcmount/yield /run/vcmount/trimming
constant YIELD_WAIT 10
# An action that has asked may trim itself, once it has the lock.
same '[true,false]' "$(inside 'write_marker(YIELD_FILE, getmypid() . " " . process_start((string) getmypid())); echo json_encode(trim_volume("2026", live_volumes()["2026"], microtime(true) + 0.5, false));' | field '[$a["done"] === false, $a["gave_way"]]')" \
    "its own old request does not stop that"

echo "--- TRIM: its engine is killed"
constant TRIM_AT_DISMOUNT 0   # until further down: only the trim before a dismount counts here
in_slice trim
kill -9 "$engine"; wait "$job" 2> /dev/null
[ -e /run/vcmount/trimming ] && ok "the mark is left behind" || bad "the mark is left behind"
same null "$(inside 'echo json_encode(trim_running());')" "it does not count"
same '"on"' "$(listed "$v"'["trim_state"]')" "the list does not say that it works"
flock /run/vcmount/lock sleep 30 & holder=$!
sleep 0.2
timed /run/t/a "$E" dismount 2026
same '[6,true]' "$(field '[$a[0], $a[1] < 1000]' < /run/t/a.end)" "another action holds the lock: said at once, as without a trim"
pkill -P "$holder"; wait "$holder"
timed /run/t/a "$E" dismount 2026
same '[0,true]' "$(field '[$a[0], $a[1] < 3000]' < /run/t/a.end)" "the next action does not wait"
kill "$(cat /run/t/fstrim.pid)"   # nobody was left to end it

echo "--- TRIM: a dismount in the middle of it"
unlock_again
echo 1.5 > /run/t/fstrim.slow
in_slice trim
timed /run/t/a "$E" dismount 2026 --json & one=$!
for _ in $(seq 50); do [ -e /run/vcmount/yield ] && break; sleep 0.1; done
busy=$("$E" busy --json | field '$a["busy"]')
same '[no,true]' "[$(ended),$busy]" "an action that waits for the trim to end counts as busy"
wait "$one" "$job"
same '[0,true]' "$(field '[$a[0], $a[1] < 12000]' < /run/t/a.end)" "it is dismounted in under 12 seconds"
same '[true,false,true]' "$(field '[$a["ok"], $a["done"], $a["gave_way"]]' < /run/t/first)" "the trim gave way"
same '"locked"' "$("$E" status 2026 --json | field '$a["volume"]["state"]')" "the volume is locked"
real
echo "--- TRIM: when dismounting"
constant TRIM_AT_DISMOUNT 20
on_disk() { echo $(($(stat -c %b "$1") / 2048)); }   # what a file takes up, in MB
between() { field '$a[0] <= $a[1] && $a[1] < $a[2] ? true : $a' <<< "[$1,$2,$3]"; }
# again <name>: the volume dismounted last, unlocked and mounted once more.
again() { linear "vcm-$1" "${LOOPS##* }"; mounted "$1"; }
state_of() { "$E" status "$1" --json | field '$a["volume"]["state"]'; }
vol ',"trim":true,"dependents":[{"container":"app","grace":1}]'
echo true > /run/t/docker/app
unlocked 2026 "$file" "" 600M; mounted 2026
dd if=/dev/urandom of=/mnt/addons/2026/keep bs=1M count=50 status=none
kept=$(sha256sum < /mnt/addons/2026/keep)
waste
fake 'cat /run/t/docker/app > /run/t/app.then; exec /run/t/fstrim-real "$@"'
log_on
same '[true,["Stopped dependent \"app\"."]]' "$("$E" dismount 2026 --json | field '[$a["ok"], $a["notes"]]')" "dismounted, and nothing said about the space"
log_off
same true "$(between 50 "$(on_disk "$file")" 150)" "the space is freed"
same false "$(cat /run/t/app.then)" "after the dependents have stopped"
same '"locked"' "$(state_of 2026)" "the volume is locked"
same 1 "$(grep -c 'freed 3[0-9][0-9] MB of' /run/t/syslog)" "one log line"
same '[]' "$(inside 'echo json_encode(array_keys(trim_states()));')" "nothing is remembered of it"
real
vol ',"trim":true'
again 2026
same "$kept" "$(sha256sum < /mnt/addons/2026/keep)" "the kept file is intact"
# The request with which it ends another trim does not count for its own.
waste
fake '[ "$(wc -l < /run/t/fstrim.log)" = 1 ] || exec /run/t/fstrim-real "$@"
echo $$ > /run/t/fstrim.pid; exec sleep 30'
in_slice trim
same true "$("$E" dismount 2026 --json | field '$a["ok"]')" "dismounted in the middle of another trim"
wait "$job"
same '[true,true]' "[$(field '$a["gave_way"]' < /run/t/first),$(between 50 "$(on_disk "$file")" 150)]" "that one gives way, and the space is freed all the same"
real
again 2026

echo "--- TRIM: never in a forced dismount or a stop"
untouched() {   # untouched <what> <arguments of dismount>
    local what="$1"; shift
    waste
    same true "$(between 300 "$(on_disk "$file")" 600)" "$what: there is something to free"
    "$E" dismount "$@" > /dev/null 2>&1
    same '["locked",true]' "[$(state_of 2026),$(between 300 "$(on_disk "$file")" 600)]" "$what: locked, nothing freed"
    again 2026
}
untouched "forced" 2026 --force
untouched "all, forced" --all --force
untouched "an array stop" --all --array-stop
echo '{"settings":{"force_at_array_stop":false},"volumes":[{"name":"2026","file":"'"$file"'","trim":true}]}' | save > /dev/null
untouched "an array stop that does not force" --all --array-stop
untouched "with a time limit" --all --within 60
vol ',"trim":true'
echo 'mdState="STOPPED"' > /var/local/emhttp/var.ini
untouched "the array is not started" 2026
echo 'mdState="STARTED"' > /var/local/emhttp/var.ini

echo "--- TRIM: a dismount does not wait long for it"
constant TRIM_AT_DISMOUNT 8
constant TRIM_SLICE 67108864
waste
fake "$hanging"
log_on
timed /run/t/a "$E" dismount 2026
log_off
same '[0,true]' "$(field '[$a[0], $a[1] > 2000 && $a[1] < 9000]' < /run/t/a.end)" "cut short, and dismounted"
same '"locked"' "$(state_of 2026)" "the volume is locked"
same 1 "$(grep -c 'freed .* of' /run/t/syslog)" "what was freed until then is logged, once"
constant TRIM_SLICE 1073741824
real
again 2026
waste
fake 'echo "fstrim: $5: FITRIM ioctl failed: Input/output error" >&2; exit 1'
log_on
same '[true,[]]' "$("$E" dismount 2026 --json | field '[$a["ok"], $a["notes"]]')" "a fault in it does not stop the dismount"
log_off
same 1 "$(grep -c 'space of (name hidden) could not be freed' /run/t/syslog)" "the log says so"
same '"locked"' "$(state_of 2026)" "the volume is locked"
[ ! -e /run/vcmount/trimming ] && ok "no mark is left behind" || bad "no mark is left behind"
real
again 2026
waste
long_slice
in_slice "$E" dismount 2026 --json
kill -TERM "$engine"; wait "$job"
same '[0,true,"locked"]' "[$?,$(field '$a["ok"]' < /run/t/first),$(state_of 2026)]" "a stop signal ends the trim, not the dismount"
real

echo "--- TRIM: \"dismount all\" shares the time"
list=""
for n in one two three; do
    unlocked "$n" "/mnt/user/data/$n.hc" "" 150M; mounted "$n"
    dd if=/dev/zero of="/mnt/addons/$n/big" bs=1M count=100 status=none
    sync -f "/mnt/addons/$n"; rm "/mnt/addons/$n/big"; sync -f "/mnt/addons/$n"
    list="$list,"'{"name":"'"$n"'","file":"/mnt/user/data/'"$n"'.hc","trim":true}'
done
all_loops="$LOOPS"
echo '{"volumes":['"${list#,}"']}' | save > /dev/null
all_locked() { [ "$(echo /dev/mapper/vcm-*)" = '/dev/mapper/vcm-*' ] && echo true || echo false; }
long_slice
in_slice "$E" dismount --all --json
timed /run/t/a "$E" fix-top one
wait "$job"
same '[true,true]' "[$(field '$a["ok"]' < /run/t/first),$(all_locked)]" "another action asks: all are dismounted"
same 1 "$(wc -l < /run/t/fstrim.log)" "and none of the others is trimmed"
real
set -- ${all_loops}
shift $(($# - 3))
for n in one two three; do linear "vcm-$n" "$1"; mounted "$n"; shift; done
# One that does not end when asked.
fake 'trap "" TERM; exec sleep 30'
timed /run/t/a "$E" dismount --all
same '[0,true]' "$(field '[$a[0], $a[1] > 6000 && $a[1] < 12000]' < /run/t/a.end)" "three slow ones: not three times as long"
same true "$(all_locked)" "all are locked"
real
constant TRIM_AT_DISMOUNT 20

echo "--- TRIM: in a quiet moment"
same '[180,45,600,90000,5,3]' "$(inside 'echo json_encode([TRIM_QUIET, TRIM_PER_CHECK, TRIM_PER_CHECK_BTRFS, TRIM_LATER, TRIM_UNSEEN, TRIM_BUSY]);')" "the limits are those of the plan"
same true "$(inside 'echo json_encode(TRIM_LATER > IDLE_MAX * 60 + TRIM_BUSY * TRIM_QUIET);')" "after a fault it waits longer than the longest idle lock"
# quiet_volume <name>: 200 MB, most of it to be freed. Each volume keeps its loop
# device, for reopened. The mount options: see "a quiet one stops" above.
declare -A loop_of
opened() { mkdir -p "/mnt/addons/$1"; mount -o noinit_itable,no_prefetch_block_bitmaps "/dev/mapper/vcm-$1" "/mnt/addons/$1"; }
quiet_volume() { unlocked "$1" "/mnt/user/data/$1.hc" "" 200M; loop_of[$1]="${LOOPS##* }"; opened "$1"; refill "$1"; }
reopened() { linear "vcm-$1" "${loop_of[$1]}"; opened "$1"; refill "$1"; }
# Afterwards nothing waits in memory to be written, as after some quiet minutes.
refill() {
    dd if=/dev/zero of="/mnt/addons/$1/big" bs=1M count=150 status=none; sync -f "/mnt/addons/$1"; rm "/mnt/addons/$1/big"
    umount "/mnt/addons/$1"; opened "$1"
}
# unused <seconds> <name>...: as if the last check had seen that nobody used them for so long.
unused() {
    local for="$1"; shift
    inside '$s = idle_state(); foreach (explode(" ", "'"$*"'") as $n) { $dm = dm_name("/dev/mapper/vcm-$n");
        $s[$n] = ["dm" => $dm, "io" => io_count($dm), "since" => time() - '"$for"', "warned" => false]; } write_marker(IDLE_FILE, json_encode($s));'
}
# unused_for <name>: the seconds that the last check has noted.
unused_for() { inside 'echo time() - idle_state()["'"$1"'"]["since"];'; }
check() { "$E" check --json | field '[$a["trimmed"], $a["locked"]]'; }
size_of() { on_disk "/mnt/user/data/$1.hc"; }
later() { inside '$l = trim_state("'"$1"'", live_volumes()["'"$1"'"]["dm"])["later"]; echo json_encode($l === null ? null : $l - time() > 89900);'; }
# quiet_settings <more settings for 2026> [more volumes]
quiet_settings() { echo '{"volumes":[{"name":"2026","file":"'"$file"'"'"$1"'}'"${2:-}"']}' | save > /dev/null; }
second=',{"name":"second","file":"/mnt/user/data/second.hc","trim":true}'
quiet_settings ',"trim":true'
quiet_volume 2026
unused 170 2026
same '[[],[]]' "$(check)" "not used for 170 seconds: nothing"
same true "$(between 100 "$(size_of 2026)" 200)" "nothing is freed"
unused 180 2026
same '[["2026"],[]]' "$(check)" "for 180 seconds: trimmed"
same '[true,"mounted"]' "[$(between 0 "$(size_of 2026)" 60),$(state_of 2026)]" "its space is freed, and it stays mounted"
same true "$(between 180 "$(unused_for 2026)" 190)" "its time does not start anew"
same '[[],[]]' "$(check)" "the next check has nothing to do"
same true "$(between 180 "$(unused_for 2026)" 190)" "and does not take the trim for use"
quiet_settings ',"trim":true,"idle_lock":5'
refill 2026; unused 300 2026
same '[["2026"],[]]' "$(check)" "it should be locked: trimmed first"
same '[[],["2026"]]' "$(check)" "the next check locks it"
reopened 2026; unused 300 2026
cp /run/t/mdstat.check /run/t/mdstat
same '[[],["2026"]]' "$(check)" "a parity check: locked at once"
same true "$(between 100 "$(size_of 2026)" 200)" "nothing is freed"
cp /run/t/mdstat.idle /run/t/mdstat
reopened 2026; unused 300 2026
inside '$dm = live_volumes()["2026"]["dm"]; save_trim_state("2026", ["why" => "disk"] + trim_state("2026", $dm));'
same '[[],["2026"]]' "$(check)" "a disk that cannot do it: locked at once"
# With nothing else to do, a check has 45 seconds; here 60 are over already.
reopened 2026; unused 300 2026
same '[["2026"],true]' "$(inside '$GLOBALS["vcm_t0"] = microtime(true) - 60; $s = idle_state(); $l = live_volumes()["2026"];
    echo json_encode([trim_when_quiet(["2026" => ["live" => $l, "lock" => true]], $s), microtime(true) - $GLOBALS["vcm_t0"] < 75]);')" "a slow check: trimmed all the same, so the lock is not put off for ever"
"$E" dismount 2026 --force > /dev/null

echo "--- TRIM: mounted, and then the hidden volume is added"
inner=',{"name":"inner","file":"/mnt/cache/data/2026.hc","hidden":true}'
quiet_settings ',"trim":true'
reopened 2026
same false "$(echo '{"volumes":[{"name":"2026","file":"'"$file"'","trim":true}'"$inner"']}' | saved_ok)" "refused while TRIM is on"
no_trim() {   # no_trim <reason>
    unused 300 2026
    same '[[],[]]' "$(check)" "$1: not in a quiet moment"
    same "[false,3,\"$1\"]" "$(refusal)" "$1: nor by hand"
    "$E" dismount 2026 > /dev/null
    same '["locked",true]' "[\"$(state_of 2026 | tr -d '"')\",$(between 100 "$(size_of 2026)" 200)]" "$1: nor when dismounting"
}
# Unraid's own TRIM schedule still reaches the open device, so no hidden volume
# can be saved for its file until it is dismounted.
with_inner() { echo '{"volumes":[{"name":"2026","file":"'"${2:-$file}"'"'"$1"'}'"$inner"']}'; }
answer() { save 2>&1 | field '[$a["code"] ?? null, $a["error"] ?? null]'; }
open='[3,"Refused: \"2026\" is open and its device still accepts TRIM, which would destroy the hidden volume in the same file. Dismount \"2026\" first, then save."]'
same "$open" "$(with_inner '' | answer)" "TRIM switched off in the same save: refused while it is open"
same "$open" "$(with_inner ',"trim":true' /mnt/user/data/new.hc | answer)" "another volume file chosen in the same save: refused, too"
same "$open" "$(echo '{"volumes":[{"name":"2026","file":"'"$file"'","hidden":true}]}' | answer)" "TRIM off and hidden in the same volume: refused"
quiet_settings ''
same "$open" "$(with_inner '' | answer)" "TRIM switched off before: refused as well, as the device counts"
same '[3,true]' "$("$E" mount --file "$file" --name once --hidden --json < /dev/null | field '[$a["code"], str_contains($a["error"], "in use")]')" "mounted once as hidden: refused, as the file is in use"
no_trim off
same '[null,null]' "$(with_inner '' | answer)" "dismounted: it can be saved"
reopened 2026
same true "$(with_inner ',"idle_lock":5' | saved_ok)" "a volume that is hidden already does not stop other changes"
quiet_settings '' ',{"name":"inner","file":"/mnt/user/data/new.hc","hidden":true}'
same "$open" "$(with_inner '' | answer)" "a hidden one that gets this file: refused"
echo 0 > "/sys/block/$(inside 'echo dm_name("/dev/mapper/vcm-2026");')/queue/discard_max_bytes"
same true "$(with_inner '' | saved_ok)" "a device that accepts no TRIM: allowed"
"$E" dismount 2026 > /dev/null
# The open file is the one with the hidden volume, whatever the settings say.
quiet_settings ',"trim":true'
reopened 2026
with_inner ',"trim":true' /mnt/user/data/new.hc > "$VCMOUNT_CONFIG"
no_trim next_mount
# Known only by looking at the files: not seen in the settings, but before every trim.
ln "$file" /mnt/user/data/hard.hc
quiet_settings ',"trim":true'
reopened 2026
inner=',{"name":"inner","file":"/mnt/user/data/hard.hc","hidden":true}'
same '[3,true]' "$("$E" mount --file /mnt/user/data/hard.hc --name once --hidden --json < /dev/null | field '[$a["code"], str_contains($a["error"], "Refused")]')" "mounted once as hidden by a hard link of an open file: refused"
quiet_settings ''
same '[3,true]' "$("$E" mount --file /mnt/user/data/hard.hc --name once --hidden --json < /dev/null | field '[$a["code"], str_contains($a["error"], "in use")]')" "also without TRIM in the settings, as the file is in use"
same "$open" "$(with_inner '' | answer)" "saved as hidden by a hard link: refused"
with_inner ',"trim":true' > "$VCMOUNT_CONFIG"
same '"on"' "$(listed "$v"'["trim_state"]')" "both in the settings by hand: the list does not look"
no_trim hidden
rm /mnt/user/data/hard.hc

echo "--- TRIM: a hidden volume on a disk that does not answer"
truncate -s 32M /run/t/dead; mkfs.ext4 -q -F /run/t/dead; headers /run/t/dead
dead_loop=$(losetup -f --show /run/t/dead); LOOPS="$LOOPS $dead_loop"
linear t-dead "$dead_loop"; mkdir -p /mnt/disk3
mount /dev/mapper/t-dead /mnt/disk3; mkdir /mnt/disk3/far; truncate -s 1M /mnt/disk3/far/far.hc
quiet_settings ',"trim":true' ',{"name":"inner","file":"/mnt/disk3/far/far.hc","hidden":true}'
reopened 2026
umount /mnt/disk3; mount /dev/mapper/t-dead /mnt/disk3   # nothing of it is in memory now
dmsetup suspend --nolockfs t-dead
stat /mnt/disk3/far/far.hc > /dev/null 2>&1 & looker=$!
sleep 1
kill -0 "$looker" 2> /dev/null && ok "(who looks at the file has to wait)" || bad "(who looks at the file has to wait)"
quick() { same '[0,true]' "$(field '[$a[0], $a[1] < 3000]' < /run/t/a.end)" "$1"; }
timed /run/t/a timeout 30 "$E" list --json; quick "the list does not look"
unused 170 2026
timed /run/t/a timeout 30 "$E" check --json; quick "nor does a minute check without a trim"
timed /run/t/a timeout 30 bash -c "'$E' config --json | '$E' save-config --json"; quick "nor a save that changes nothing about it"
unused 300 2026
timed /run/t/a timeout 60 "$E" check --json
same '[true,[],[]]' "[$(field '$a[0] === 0 && $a[1] < 9000' < /run/t/a.end),$(field '$a["trimmed"]' < /run/t/a),$(field '$a["locked"]' < /run/t/a)]" "before a trim it does, but not for long, and does not trim"
same '[1,null,true]' "[$(state busy),$(later 2026),$(between 300 "$(unused_for 2026)" 320)]" "it is no fault, and the time without use goes on"
inside 'save_trim_state("2026", ["busy" => 2] + trim_state("2026", live_volumes()["2026"]["dm"]));'
log_on; check > /dev/null; log_off
same '[0,true]' "[$(state busy),$(later 2026)]" "the third try in vain: not for 25 hours"
same '[1,0]' "[$(grep -c 'of (name hidden) was not freed: at the last of 3 tries a disk did not answer' /run/t/syslog),$(grep -ci 'hidden volume' /run/t/syslog)]" "the log says why, and nothing of a hidden volume"
timed /run/t/a timeout 40 "$E" trim 2026 --start --json
same '[3,"no_answer",true,true]' "$(field '[$a["code"], $a["details"]["reason"], str_contains($a["error"], "did not answer in time"), !str_contains($a["error"], "opens the hidden")]' < /run/t/a)" "Free space now: refused, and not called a conflict"
same true "$(field '$a[1] > 4000 && $a[1] < 9000' < /run/t/a.end)" "after 5 seconds, as it holds the lock without saying that it trims"
timed /run/t/a timeout 30 "$E" dismount --all --array-stop --within 25; quick "an array stop does not look"
same '["locked",true]' "[$(state_of 2026),$(between 100 "$(size_of 2026)" 200)]" "it is locked, and nothing was freed"
over_stop 2> /dev/null

echo "--- TRIM: a disk that answers late"
answers_in() { ( sleep "$1"; dmsetup resume t-dead ) & riser=$!; }
asleep() {   # as it was before anybody looked
    wait "$riser" "$looker" 2> /dev/null
    for _ in $(seq 50); do umount /mnt/disk3 2> /dev/null && break; sleep 0.1; done
    mount /dev/mapper/t-dead /mnt/disk3; dmsetup suspend --nolockfs t-dead
}
riser=$looker; dmsetup resume t-dead
asleep; touch /run/t/opens
late='{"volumes":[{"name":"late","file":"/mnt/user/data/late.hc","trim":true},{"name":"inner","file":"/mnt/disk3/far/far.hc","hidden":true}]}'
truncate -s 64M /mnt/user/data/late.hc; mkfs.ext4 -q -F /mnt/user/data/late.hc; headers /mnt/user/data/late.hc
echo "$late" > "$VCMOUNT_CONFIG"
unlock_late() { rm -f /run/t/cryptsetup.log; timed /run/t/a timeout 60 "$E" mount late --json "$@" < /dev/null; }
lock_late() { "$E" dismount late > /dev/null; losetup -d "$(tail -1 /run/t/loops)"; }
answers_in 12; unlock_late
same '[0,true,true]' "$(field '[$a[0], $a[1] > 9000, $a[1] < 18000]' < /run/t/a.end)" "after 12 seconds: the mount waits for it"
same '[true,null,"on"]' "[$(grep -q -- --allow-discards /run/t/cryptsetup.log && echo true),$(field '$a["trim_note"]' < /run/t/a),$(listed '$a["volumes"][0]["trim_state"]')]" "and allows TRIM"
lock_late; asleep
log_on; unlock_late; log_off
same '[0,true,true]' "$(field '[$a[0], $a[1] > 18000, $a[1] < 26000]' < /run/t/a.end)" "no answer in 20 seconds: mounted"
same '[0,true,"no_answer"]' "[$(grep -c -- --allow-discards /run/t/cryptsetup.log),$(field 'str_contains($a["trim_note"], "did not answer in time")' < /run/t/a),$(listed '$a["volumes"][0]["trim_state"]')]" "without TRIM; the answer and the list say why"
stays_off='TRIM stays off for (name hidden) until the next mount; its information window shows why'
same '[1,0]' "[$(grep -c "$stays_off" /run/t/syslog),$(grep -ci 'hidden volume' /run/t/syslog)]" "the log, too, without the reason"
same true "$("$E" status late --json | field 'str_contains(json_encode($a), "was mounted without TRIM")')" "the page also learns it if the answer to the mount was lost"
same '[3,"no_answer",true]' "$("$E" trim late --json | field '[$a["code"], $a["details"]["reason"], str_contains($a["error"], "mount it again")]')" "Free space now says what helps"
lock_late
id=0123456789abcdef0123456789abcdef
unlock_late --unlock-id $id & one=$!
sleep 2; "$E" cancel-unlock --unlock-id $id > /dev/null; wait "$one"
same '[true,"Unlocking was cancelled."]' "[$(field '$a[1] < 4000' < /run/t/a.end),$(field '$a["error"]' < /run/t/a)]" "Cancel ends the wait"
stopped_soon='[true,"Unlocking was cancelled."]'
soon() { echo "[$(field '$a[1] < 4000' < /run/t/a.end),$(field '$a["error"] ?? null' < /run/t/a)]"; }
not_open() { [ ! -e /dev/mapper/vcm-late ] || lock_late; }   # or the next checks would find it mounted
unlock_late & one=$!
sleep 2; "$E" cancel-unlock > /dev/null; wait "$one"
same "$stopped_soon" "$(soon)" "also from SSH, without an id"
not_open
unlock_late & one=$!
sleep 2; other=$("$E" busy --json | field '$a["unlock_id"]' | tr -d '"'); "$E" cancel-unlock --unlock-id "$other" > /dev/null; wait "$one"
same "$stopped_soon" "$(soon)" "and from another page, which is told the id"
not_open
[ -e /run/vcmount/unlocking ] && bad "no unlock is noted any more" || ok "no unlock is noted any more"
unlock_late & one=$!
sleep 2; "$E" cancel-unlock --array-stop > /dev/null; wait "$one"; over_stop
same '[true,"Unlocking was cancelled.",false]' "[$(field '$a[1] < 4000' < /run/t/a.end),$(field '$a["error"]' < /run/t/a),$([ -e /run/t/cryptsetup.log ] && grep -q tcryptOpen /run/t/cryptsetup.log && echo true || echo false)]" "so does an array stop, and nothing is unlocked"
not_open
same '[3,true]' "$( ( sleep 3; "$E" cancel-unlock --array-stop ) > /dev/null & echo '{"volumes":[{"name":"late","file":"/mnt/user/data/late.hc","trim":true},{"name":"other","file":"/mnt/disk3/far/other.hc","hidden":true}]}' | save 2>&1 | field '[$a["code"], str_contains($a["error"], "Could not check whether")]')" "a save: refused, not called a conflict, and it gives way as well"
wait "$!" 2> /dev/null; over_stop
# Now the volume's own disk is the silent one.
echo '{"volumes":[{"name":"late","file":"/mnt/disk3/far/far.hc","trim":true},{"name":"inner","file":"/mnt/user/data/late.hc","hidden":true}]}' > "$VCMOUNT_CONFIG"
answers_in 10; unlock_late & one=$!
sleep 2; "$E" cancel-unlock --array-stop > /dev/null; wait "$one"; over_stop
same "$stopped_soon" "$(soon)" "the volume's own disk does not answer: an array stop does not wait for it either"
wait "$riser"
rm /run/t/opens /run/t/loops /mnt/user/data/late.hc
# Three open volumes and one hidden entry whose files do not answer: one limit.
riser=$looker
cat > /run/t/stat-slow <<'STUB'
#!/bin/bash
[[ "${!#}" != $(cat /run/t/silent) ]] || { echo "${!#}" >> /run/t/slow.log; exec sleep 60; }
exec /run/t/stat-real "$@"
STUB
cp /usr/bin/stat /run/t/stat-real; chmod +x /run/t/stat-slow
echo '*/slow*' > /run/t/silent
slow=""
for n in 1 2 3; do truncate -s 1M "/mnt/user/data/slow$n.hc"; slow="$slow $(losetup -f --show "/mnt/user/data/slow$n.hc")"; done
truncate -s 1M /mnt/user/data/late.hc; ln /mnt/user/data/late.hc /mnt/user/data/hard.hc
hard=$(losetup -f --show /mnt/user/data/hard.hc)
echo '{"volumes":[{"name":"late","file":"/mnt/user/data/late.hc","trim":true},{"name":"inner","file":"/mnt/user/data/slow4.hc","hidden":true}]}' > "$VCMOUNT_CONFIG"
mount --bind /run/t/stat-slow /usr/bin/stat
unlock_late
same '[true,true]' "$(field '[$a[1] > 18000, $a[1] < 24000]' < /run/t/a.end)" "four files that do not answer: one limit for all"
in_use='[3,true]'
said_in_use() { field '[$a["code"], str_contains($a["error"], "already in use")]' < /run/t/a; }
same "$in_use" "$(said_in_use)" "the hard link that is open is found all the same"
echo '{"volumes":[{"name":"late","file":"/mnt/user/data/late.hc"}]}' > "$VCMOUNT_CONFIG"
unlock_late
same "[$in_use,true]" "[$(said_in_use),$(field '$a[1] < 8000' < /run/t/a.end)]" "without TRIM: found as well, and no more than 5 seconds are spent on the others"
echo '{"volumes":[{"name":"late","file":"/mnt/cache/data/slow1.hc"}]}' > "$VCMOUNT_CONFIG"
cp /mnt/user/data/slow1.hc /mnt/cache/data/slow1.hc; rm /run/t/slow.log
unlock_late
same "[$in_use,true]" "[$(said_in_use),$(field '$a[1] < 2000' < /run/t/a.end)]" "the paths alone show that it is open: said at once"
[ -e /run/t/slow.log ] && bad "without a look at any file" || ok "without a look at any file"
# The files answer, but not their place in the share.
losetup -d "$hard"
mkdir -p /mnt/disk4/data; truncate -s 1M /mnt/disk4/data/late.hc; ln /mnt/disk4/data/late.hc /mnt/disk4/data/hard.hc
hard=$(losetup -f --show /mnt/disk4/data/hard.hc)
echo '/mnt/user/*' > /run/t/silent
echo '{"volumes":[{"name":"late","file":"/mnt/disk4/data/late.hc"}]}' > "$VCMOUNT_CONFIG"
unlock_late
same "$in_use" "$(said_in_use)" "the share does not answer: the same inode is enough"
echo '/mnt/disk4/data/late.hc' > /run/t/silent
same '["unknown","same"]' "$(inside '$look = file_looker(1); $ask = fn() => find_same_file("/mnt/disk4/data/late.hc", ["/mnt/disk4/data/hard.hc"], $look)["how"];
    $first = $ask(); file_put_contents("/run/t/silent", "nothing"); echo json_encode([$first, $ask()]);')" "one that did not answer is asked again by the next check"
umount /usr/bin/stat
for l in $slow $hard; do losetup -d "$l"; done
rm /mnt/user/data/{slow1,slow2,slow3,late,hard}.hc /mnt/cache/data/slow1.hc; rm -r /mnt/disk4

echo "--- TRIM: a disk that wakes up between two checks"
quiet_settings ',"trim":true,"idle_lock":5' ',{"name":"inner","file":"/mnt/disk3/far/far.hc","hidden":true}'
reopened 2026; asleep; unused 300 2026
answers_in 9
same '[[],[]]' "$(check)" "it needs 9 seconds: not trimmed, and not locked yet"
wait "$riser"
same '[["2026"],[]]' "$(check)" "the next check trims it"
same '[0,null]' "[$(state busy),$(later 2026)]" "nothing is left of the refusal"
same '[[],["2026"]]' "$(check)" "and the one after locks it"
reopened 2026; asleep; answers_in 6
"$E" dismount 2026 > /dev/null
same '["locked",true]' "[$(state_of 2026),$(between 0 "$(size_of 2026)" 60)]" "at a dismount it is waited for within the 20 seconds"
wait "$riser"
reopened 2026; asleep; unused 300 2026
( sleep 2; echo used > /mnt/addons/2026/used; sync -f /mnt/addons/2026 ) & user=$!
same '[[],[]]' "$(check)" "no answer, and meanwhile somebody uses the volume"
wait "$user"
same '[[],[]]' "$(check)" "it is not locked"
same true "$(between 0 "$(unused_for 2026)" 60)" "as its time starts anew"
echo '{"volumes":[{"name":"2026","file":"/mnt/disk3/far/far.hc","trim":true}]}' > "$VCMOUNT_CONFIG"
answers_in 10
timed /run/t/a timeout 30 "$E" list --json; quick "the saved path was changed to one on that disk: the list does not wait for it"
same '["/mnt/user/data/2026.hc","next_mount"]' "$(field '[$a["volumes"][0]["file"], $a["volumes"][0]["trim_state"]]' < /run/t/a)" "it shows the open file, which is not trimmed"
wait "$riser"
quiet_settings ',"trim":true'; "$E" dismount 2026 > /dev/null
umount /mnt/disk3; dmsetup remove --retry t-dead; losetup -d "$dead_loop"; LOOPS="${LOOPS% *}"
quiet_settings ',"trim":true'

echo "--- TRIM: in a quiet moment, and it does not work"
constant TRIM_AT_DISMOUNT 0   # or the idle lock would try again while dismounting
quiet_settings ',"trim":true'
reopened 2026; unused 300 2026
fake 'echo "fstrim: $5: FITRIM ioctl failed: Input/output error" >&2; exit 1'
log_on
same '[[],[]]' "$(check)" "a fault"
same '[[],[]]' "$(check)" "the next check"
log_off
same '[1,true]' "[$(calls),$(later 2026)]" "it is tried once, and not for 25 hours"
same 1 "$(grep -c 'space of (name hidden) did not work' /run/t/syslog)" "the log says so"
quiet_settings ',"trim":true,"idle_lock":5'
same '[[],["2026"]]' "$(check)" "it is locked when its time has come"
real
reopened 2026
inside '$dm = live_volumes()["2026"]["dm"]; save_trim_state("2026", ["later" => time() + 21000] + trim_state("2026", $dm));'
asked_later() { inside '$dm = live_volumes()["2026"]["dm"]; $v = load_config()["2026"]; $l = live_volumes()["2026"];
    foreach ([89000, -1, 95000] as $in) { save_trim_state("2026", ["later" => time() + $in] + trim_state("2026", $dm)); $due[] = trim_due($v, $l); }
    save_trim_state("2026", ["later" => time() + 89000] + trim_state("2026", $dm)); $due[] = trim_due($v, $l, true); echo json_encode($due);'; }
same '[false,true,true,true]' "$(asked_later)" "it waits those 25 hours, unless the clock was set back; a dismount does not"
same '[true,null]' "[$(trim | field '$a["freed_bytes"] > 90000000'),$(later 2026)]" "Free space now works, and ends the wait"
# "Not supported" is for good, so nothing is said about trying again.
quiet_settings ',"trim":true,"idle_lock":5'
refill 2026; unused 300 2026
fake 'echo "fstrim: $5: the discard operation is not supported" >&2; exit 1'
log_on
same '[[],[]]' "$(check)" "the disk does not support it"
log_off
same '["disk",0]' "[$(state why),$(grep -c 'did not work' /run/t/syslog)]" "remembered, but no word of 25 hours"
same '[[],["2026"]]' "$(check)" "the next check locks it"
real
reopened 2026
# From here on a check has 5 seconds, of which a program may use 3.
constant TRIM_PER_CHECK 5
sed -i 's/^const KILL_GRACE = 5;/const KILL_GRACE = 1;/' "$E"
refill 2026; unused 300 2026
fake 'exec sleep 30'
timed /run/t/a "$E" check --json
same '[true,[],[]]' "$(field '[$a["ok"], $a["trimmed"], $a["locked"]]' < /run/t/a)" "it never gets on"
same '[true,true]' "[$(field '$a[1] < 6500' < /run/t/a.end),$(later 2026)]" "the check ends in time, and it is not tried for 25 hours"
same '[[],["2026"]]' "$(check)" "the next check locks it"
same 1 "$(calls)" "without another try"
real

echo "--- TRIM: a quiet moment is too short"
constant TRIM_SLICE 67108864
quiet_settings ',"trim":true,"idle_lock":5' "$second"
reopened 2026; quiet_volume second; unused 300 2026 second
# The first slice frees nothing: getting on is enough.
fake 'case "$(wc -l < /run/t/fstrim.log)" in 1) exit 0 ;; 2) exec sleep 30 ;; esac
exec /run/t/fstrim-real "$@"'
timed /run/t/a "$E" check --json
same true "$(field '$a[1] < 6500' < /run/t/a.end)" "the check ends in time"
same '["mounted",67108864,null]' "[$(state_of 2026),$(state next),$(later 2026)]" "the place is remembered, and it is not locked"
same '[2,true,null]' "[$(calls),$(between 300 "$(unused_for second)" 310),$(later second)]" "no time was left for a second volume, which waits"
same '[["2026","second"],[]]' "$(check)" "the next check goes on, and gets to both"
same '--offset 67108864' "$(sed -n 3p /run/t/fstrim.log | cut -d' ' -f1,2)" "from the same place"
same true "$(between 0 "$(size_of second)" 60)" "the space of the second is freed"
constant TRIM_SLICE 1073741824
real

echo "--- TRIM: somebody uses the volume at the end"
constant TRIM_AT_DISMOUNT 20
use='dd if=/dev/zero of=/mnt/addons/2026/used bs=4k count=1 oflag=direct conv=notrunc status=none'
in_use() {   # in_use <what>
    unused 300 2026
    same '[]' "$(check | field '$a[1]')" "$1: not locked"
    same true "$(field '$a >= 300' <<< "$(unused_for 2026)")" "$1: (nothing noted yet)"
    same '[[],[]]' "$(check)" "$1: nor by the next check"
    same true "$(between 0 "$(unused_for 2026)" 5)" "$1: its time starts anew"
    user_gone; real
}
user_gone() { while kill -0 "$(cat /run/t/user.pid)" 2> /dev/null; do sleep 0.1; done; }
# seen <what>: the trim itself says so, although it got to its end.
seen() { same '[true,true]' "$(worked 'null, true, true' | field '[$a["done"], $a["gave_way"]]')" "$1: the trim notices it"; user_gone; }
refill 2026
fake '( for i in $(seq 40); do '"$use"'; sleep 0.02; done ) > /dev/null 2>&1 &
echo $! > /run/t/user.pid
exec /run/t/fstrim-real "$@"'
seen "during the last slice"
refill 2026
in_use "during the last slice"
refill 2026
fake '( sleep 1; '"$use"' ) > /dev/null 2>&1 &
echo $! > /run/t/user.pid'
seen "during the wait after it"
in_use "during the wait after it"
same null "$(later 2026)" "that is no reason to give up"

echo "--- TRIM: somebody uses the volume right before"
# This must never be taken for the trim's own reads and writes.
forget; refill 2026; dd if=/dev/zero of=/mnt/addons/2026/old bs=1M count=20 status=none; sync -f /mnt/addons/2026
unused 300 2026
fake 'exec /run/t/fstrim-real "$@"'
rm /mnt/addons/2026/old   # not written out yet
same '[[],[]]' "$(check)" "a file deleted a moment ago: neither trimmed nor locked"
same '[0,1]' "[$(calls),$(state busy)]" "fstrim is not called"
same '[[],[]]' "$(check)" "nor by the next check"
same true "$(between 0 "$(unused_for 2026)" 5)" "its time starts anew"
umount /mnt/addons/2026; opened 2026; unused 300 2026
same '[["2026"],[]]' "$(check)" "quiet again: trimmed"
same '[true,0]' "[$(between 300 "$(unused_for 2026)" 310),$(state busy)]" "its time goes on"
real
quiet_settings ',"trim":true,"idle_lock":5' "${second%\}},\"idle_lock\":5}"
# Only read, and without a new access time: nothing is left to be written then.
refill 2026; dd if=/dev/zero of=/mnt/addons/second/used bs=4k count=1 status=none; refill second
cat /mnt/addons/second/used > /dev/null; sync -f /mnt/addons/second   # ext4 notes the first opening of a file
unused 300 2026 second
fake '[ "$(wc -l < /run/t/fstrim.log)" != 1 ] || for i in $(seq 20); do dd if=/mnt/addons/second/used of=/dev/null bs=4k iflag=direct,noatime status=none; done
exec /run/t/fstrim-real "$@"'
same '[["2026"],[]]' "$(check)" "used while another volume is trimmed: not trimmed itself"
same '[1,true]' "[$(calls),$(between 300 "$(unused_for second)" 310)]" "(nothing noted yet)"
same '[[],["2026"]]' "$(check)" "nor locked by the next check"
same true "$(between 0 "$(unused_for second)" 5)" "its time starts anew"
real
reopened 2026

echo "--- TRIM: a file system that is busy with itself"
quiet_settings ',"trim":true,"idle_lock":5' "$second"
long_slice
inside 'save_trim_state("2026", ["busy" => 2] + trim_state("2026", live_volumes()["2026"]["dm"]));'
unused 300 2026
in_slice "$E" check --json
kill -TERM "$engine"; wait "$job"
same '[0,null]' "[$(state busy),$(later 2026)]" "ended by a stop signal: does not count"
real
fake '( for i in $(seq 20); do '"$use"'; sleep 0.02; done ) > /dev/null 2>&1 &
echo $! > /run/t/user.pid'
log_on
for before in 0 1 2; do
    same "[$before,null]" "[$(state busy),$(later 2026)]" "tries in vain so far: $before"
    unused 300 2026; check > /dev/null; user_gone
done
log_off
same '[0,true]' "[$(state busy),$(later 2026)]" "after three in vain, not for 25 hours"
same 1 "$(grep -c 'space of (name hidden) was not freed: in use' /run/t/syslog)" "the log says so"
real
umount /mnt/addons/2026; opened 2026; unused 300 2026
same '[[],["2026"]]' "$(check)" "so it can be locked"
reopened 2026

echo "--- TRIM: the order, and Btrfs"
# This computer cannot make Btrfs: the engine is told that "second" is one.
sed -i "s/'filesystem' => \$mount\['filesystem'\] ?? null,/'filesystem' => \$name === 'second' ? 'btrfs' : (\$mount['filesystem'] ?? null),/" "$E"
grep -q "'second' ? 'btrfs'" "$E" || bad "(the engine is told)"
third=',{"name":"third","file":"/mnt/user/data/third.hc","trim":true,"idle_lock":5},{"name":"plain","file":"/mnt/user/data/plain.hc","idle_lock":5}'
quiet_settings ',"trim":true' "$second$third"
refill 2026; refill second; quiet_volume third
unlocked plain /mnt/user/data/plain.hc; opened plain
unused 300 2026 second third plain
fake '[ -e /dev/mapper/vcm-plain ] && echo open >> /run/t/plain.then
exec /run/t/fstrim-real "$@"'
same '[["third","2026"],["plain"]]' "$(check)" "first the one to be locked, then the others, but not yet Btrfs"
[ ! -e /run/t/plain.then ] && ok "no lock had to wait for a trim" || bad "no lock had to wait for a trim"
same '[["second"],["third"]]' "$(check)" "Btrfs in the next check, on its own"
same /mnt/addons/second "$(tail -1 /run/t/fstrim.log)" "in one go"
same true "$(between 300 "$(unused_for second)" 310)" "quickly: its time goes on"
real
constant TRIM_UNSEEN 1
fake 'sleep 1.2; exec /run/t/fstrim-real "$@"'
refill second; unused 300 second
same '[["second"],[]]' "$(check)" "a long one, in which use is not seen"
same true "$(between 0 "$(unused_for second)" 5)" "its time starts anew"
constant TRIM_UNSEEN 5
real

echo "--- TRIM: a stop signal in the minute check"
refill 2026; reopened third; refill second
unused 300 2026 second third
long_slice
in_slice "$E" check --json
kill -TERM "$engine"; wait "$job"
same '[0,[],[]]' "$(field '['$?', $a["trimmed"], $a["locked"]]' < /run/t/first)" "it ends the check"
same '[1,"mounted",null]' "[$(calls),$(state_of third),$(later third)]" "no other volume is trimmed, and none given up"
# The trim in the dismount of the idle lock does not ask for "later".
quiet_settings ',"trim":true,"idle_lock":5' "$second$third"
unused 300 2026 third
inside 'foreach (["2026", "third"] as $n) { save_trim_state($n, ["later" => time() + 21000] + trim_state($n, live_volumes()[$n]["dm"])); }'
rm /run/t/fstrim.log
in_slice "$E" check --json
kill -TERM "$engine"; wait "$job"
same '[[],["2026"]]' "$(field '[$a["trimmed"], $a["locked"]]' < /run/t/first)" "in the dismount of the idle lock: that one is finished"
same '"mounted"' "$(state_of third)" "but no further one begun"
real
"$E" dismount --all --force > /dev/null

echo "--- TRIM: the disk is running full"
mkdir -p /mnt/small; mount -t tmpfs -o size=100M tmpfs /mnt/small
printf '#!/bin/bash\necho "$*" >> /run/t/notify.log\n' > /run/t/notify; chmod +x /run/t/notify
sed -i "s|^const NOTIFY_SCRIPT = .*|const NOTIFY_SCRIPT = '/run/t/notify';|" "$E"
told() { [ -e /run/t/notify.log ] && wc -l < /run/t/notify.log || echo 0; }
small() { mount -o "remount,size=$1" /mnt/small; "$E" check > /dev/null; }
echo '{"volumes":[{"name":"low","file":"/mnt/small/low.hc","trim":true}]}' | save > /dev/null
unlocked low /mnt/small/low.hc "" 200M; opened low
"$E" check > /dev/null
same true "$(listed "$v"'["low_disk"]')" "the file can outgrow it: the list warns"
same 1 "$(told)" "and Unraid sends a notification"
same 1 "$(grep -c 'The disk of (name hidden) is nearly full (.* free on small).*can still grow by .*can be lost.*-i warning' /run/t/notify.log)" "which says what is at stake and names the disk, but not the volume"
"$E" check > /dev/null
same 1 "$(told)" "not every minute"
small 20G
same false "$(listed "$v"'["low_disk"]')" "there is room again"
small 100M
same '[true,1]' "[$(listed "$v"'["low_disk"]'),$(told)]" "full again on the same day: the list warns, no second notification"
small 20G
inside '$l = live_volumes()["low"]; save_trim_state("low", ["told" => time() - 90000] + trim_state("low", $l["dm"]));'
small 100M
same 2 "$(told)" "a day later it is sent again"
mount -o remount,ro /mnt/addons/low; "$E" check > /dev/null
same false "$(listed "$v"'["low_disk"]')" "what is mounted read-only does not grow"
"$E" dismount low > /dev/null
rm /run/t/notify.log
echo '{"volumes":[{"name":"low","file":"/mnt/small/low.hc"}]}' | save > /dev/null
linear vcm-low "${LOOPS##* }"; opened low; rm -f /run/vcmount/idle
"$E" check > /dev/null
same '[true,1]' "[$(listed "$v"'["low_disk"]'),$(told)]" "without TRIM and \"Lock when idle\" it is the same"
same '"off"' "$(listed "$v"'["trim_state"]')" "(TRIM is off)"
[ ! -e /run/vcmount/idle ] && ok "its use is not watched" || bad "its use is not watched"
"$E" dismount low > /dev/null
rm /run/t/notify.log; rm /mnt/small/low.hc
echo '{"volumes":[{"name":"fixed","file":"/mnt/small/fixed.hc"}]}' | save > /dev/null
truncate -s 80M /mnt/small/fixed.hc; mkfs.ext4 -q -F /mnt/small/fixed.hc; headers /mnt/small/fixed.hc; fallocate -l "$(stat -c %s /mnt/small/fixed.hc)" /mnt/small/fixed.hc
fixed_loop=$(losetup -f --show /mnt/small/fixed.hc); LOOPS="$LOOPS $fixed_loop"; linear vcm-fixed "$fixed_loop"; opened fixed
"$E" check > /dev/null
same '[false,0]' "[$(listed "$v"'["low_disk"]'),$(told)]" "a file that has its full size already: no warning"
"$E" dismount fixed > /dev/null

echo "--- TRIM: a volume file on a network drive that does not answer"
# A FUSE file system whose program never answers: whoever asks it for a file waits for ever.
mkdir -p /mnt/remotes/nas
echo '{"volumes":[{"name":"far","file":"/mnt/remotes/nas/far.hc"},{"name":"low","file":"/mnt/small/low.hc"}]}' | save > /dev/null
unlocked far /mnt/remotes/nas/far.hc "" 200M; opened far
unlocked low /mnt/small/low.hc "" 200M; opened low
rm -f /run/t/notify.log
exec 9<> /dev/fuse
mount -i -t fuse.sshfs -o fd=9,rootmode=40000,user_id=0,group_id=0 nas /mnt/remotes/nas && ok "(it is there)" || bad "(it is there)"
timeout -s KILL 2 stat /mnt/remotes/nas/far.hc > /dev/null 2>&1; same 137 $? "(and does not answer)"
timed /run/t/a timeout -s KILL 20 "$E" check
same '[0,true]' "$(field '[$a[0], $a[1] < 9000]' < /run/t/a.end)" "the minute check does not wait for it for long"
same 1 "$(told)" "and still looks at the volumes after it"
timed /run/t/a timeout -s KILL 20 "$E" list --json
same '[0,true]' "$(field '[$a[0], $a[1] < 5000]' < /run/t/a.end)" "nor does the list"
same '["mounted",null]' "$(field '[$a["volumes"][0]["state"], $a["volumes"][0]["on_disk_bytes"]]' < /run/t/a)" "which leaves out the size"
umount -l /mnt/remotes/nas; exec 9>&-
same true "$("$E" list --json | field '$a["volumes"][0]["on_disk_bytes"] > 0')" "it is there again: the list has the size"
"$E" dismount far > /dev/null; "$E" dismount low > /dev/null; rm /mnt/small/low.hc; rm -r /mnt/remotes

echo "--- TRIM: a program that ended while it was looked at"
sed 's/^function holders(/function real_holders(/' /run/t/code/scripts/engine-functions.php > /run/t/code/scripts/engine-held.php
held() { php -r 'require "/run/t/code/scripts/engine-held.php"; function holders(string $point): array { return [["pid" => '"$1"', "label" => "x"]]; }
    echo json_encode(trim_held(["mounted_at" => "/mnt/addons/none"], true));' | sed '/^#!/d'; }
sleep 0 & gone=$!; wait "$gone"
same '[false,true]' "[$(held "$gone"),$(held $$)]" "it does not hold the volume, one that is still there does"
constant TRIM_PER_CHECK 45
sed -i 's/^const KILL_GRACE = 1;/const KILL_GRACE = 5;/' "$E"

echo "--- TRIM: a volume unlocked again starts afresh"
# From here on the stand-in for cryptsetup unlocks, too.
touch /run/t/opens
echo '{"volumes":[{"name":"again","file":"/mnt/user/data/again.hc","trim":true}]}' | save > /dev/null
truncate -s 200M /mnt/user/data/again.hc; mkfs.ext4 -q -F /mnt/user/data/again.hc; headers /mnt/user/data/again.hc
"$E" mount again < /dev/null > /dev/null
first=$(inside 'echo dm_name("/dev/mapper/vcm-again");')
inside 'save_trim_state("again", ["dm" => "'"$first"'", "next" => 0, "left" => 5, "at" => 1000, "freed" => 5]);'
same 5 "$(listed "$v"'["trim_last"]["freed"]')" "a result is remembered"
"$E" dismount again --force > /dev/null
losetup -d "$(tail -1 /run/t/loops)"
"$E" mount again < /dev/null > /dev/null
same "$first" "$(inside 'echo dm_name("/dev/mapper/vcm-again");')" "the next volume gets the same device number"
same null "$(listed "$v"'["trim_last"]')" "but not the result"
inside 'save_trim_state("again", ["dm" => "'"$first"'", "next" => 0, "left" => 5, "at" => 1000, "freed" => 5]);'
# Locked by hand, so the engine did not see it end.
umount /mnt/addons/again; dmsetup remove vcm-again; losetup -d "$(tail -1 /run/t/loops)"
"$E" mount again < /dev/null > /dev/null
same "[\"$first\",null]" "[\"$(inside 'echo dm_name("/dev/mapper/vcm-again");')\",$(listed "$v"'["trim_last"]')]" "nor if it was locked by hand"
"$E" dismount again > /dev/null
losetup -d "$(tail -1 /run/t/loops)"
echo "--- TRIM: a volume saved by a link to its file"
ln -s again.hc /mnt/user/data/via.hc
echo '{"volumes":[{"name":"again","file":"/mnt/user/data/via.hc","trim":true}]}' > "$VCMOUNT_CONFIG"
"$E" mount again < /dev/null > /dev/null
same '["/mnt/user/data/via.hc","on"]' "$(listed "[$v"'["file"], '"$v"'["trim_state"]]')" "the list shows the saved path, and TRIM works"
"$E" dismount again > /dev/null
losetup -d "$(tail -1 /run/t/loops)"; rm /mnt/user/data/via.hc
echo "--- TRIM: refused for a volume when it is mounted"
ln /mnt/user/data/again.hc /mnt/user/data/hard.hc
echo '{"volumes":[{"name":"again","file":"/mnt/user/data/again.hc","trim":true},{"name":"inner","file":"/mnt/user/data/hard.hc","hidden":true}]}' > "$VCMOUNT_CONFIG"
log_on
same true "$("$E" mount again --json < /dev/null | field '$a["ok"]')" "it is mounted all the same"
log_off
# The log is copied to the flash drive and into diagnostics: it must not give the hidden volume away.
same '[1,0]' "[$(grep -c "$stays_off" /run/t/syslog),$(grep -ci 'hidden volume' /run/t/syslog)]" "the log says so, in the same words as for a disk that did not answer"
same '"hidden"' "$(listed "$v"'["trim_state"]')" "and the list why"
same '[3,"hidden"]' "$("$E" trim again --json | field '[$a["code"], $a["details"]["reason"]]')" "Free space now is refused"
"$E" dismount again > /dev/null
losetup -d "$(tail -1 /run/t/loops)"; rm /mnt/user/data/hard.hc

echo "--- TRIM: never with FAT32, whoever asks for it"
fat=/mnt/user/data/fat.hc
# There is no mkfs.vfat here: 200 MB with 512 bytes per cluster, made by hand.
fat32() {
    truncate -s 200M "$1"
    php -r '$s=409600;$f=3151;$b=str_repeat("\0",512);$p=function(&$b,$o,$v){$b=substr_replace($b,$v,$o,strlen($v));};
        $p($b,0,"\xEB\x58\x90MSDOS5.0".pack("vCvCvvCvvvVV",512,1,32,2,0,0,0xF8,0,63,255,0,$s).pack("VvvVvv",$f,0,0,2,1,6));
        $p($b,64,"\x80\0\x29".pack("V",1)."NO NAME    FAT32   ");$p($b,510,"\x55\xAA");
        $h=fopen($argv[1],"r+");fwrite($h,$b);fseek($h,3072);fwrite($h,$b);
        $i="RRaA".str_repeat("\0",480)."rrAa".pack("VV",0xFFFFFFFF,3).str_repeat("\0",12)."\0\0\x55\xAA";fseek($h,512);fwrite($h,$i);
        foreach([32,32+$f] as $x){fseek($h,$x*512);fwrite($h,pack("VVV",0x0FFFFFF8,0x0FFFFFFF,0x0FFFFFFF));}' "$1"
}
fat32 "$fat"; headers "$fat"
echo '{"volumes":[{"name":"fat","file":"'"$fat"'","trim":true}]}' > "$VCMOUNT_CONFIG"
log_on
same true "$("$E" mount fat --json < /dev/null | field '$a["ok"]')" "it is mounted all the same"
log_off
same vfat "$(findmnt -n -o FSTYPE /mnt/addons/fat)" "(as FAT32)"
same 0 "$(grep -c 'still accepts' /run/t/syslog)" "nothing to report"
same '"filesystem"' "$(listed "$v"'["trim_state"]')" "the list says that it is not possible"
same 0 "$(cat "/sys/block/$(inside 'echo dm_name("/dev/mapper/vcm-fat");')/queue/discard_max_bytes")" "its device takes no trims at all"
dd if=/dev/urandom of=/mnt/addons/fat/keep bs=1M count=20 status=none
kept=$(sha256sum < /mnt/addons/fat/keep)
dd if=/dev/urandom of=/mnt/addons/fat/big bs=1M count=100 status=none; sync -f /mnt/addons/fat; rm /mnt/addons/fat/big; sync -f /mnt/addons/fat
fstrim /mnt/addons/fat 2> /dev/null && bad "somebody's own fstrim is refused" || ok "somebody's own fstrim is refused"
same '[false,3,"filesystem"]' "$("$E" trim fat --json | field '[$a["ok"], $a["code"], $a["details"]["reason"]]')" "Free space now, too"
same "$kept" "$(sha256sum < /mnt/addons/fat/keep)" "the kept file is intact"
same '[true,null]' "$("$E" dismount fat --json | field '[$a["ok"], $a["code"] ?? null]')" "dismounted"
same true "$(between 120 "$(on_disk "$fat")" 200)" "without freeing anything"
losetup -d "$(tail -1 /run/t/loops)"; rm /run/t/opens /run/t/loops "$fat"

echo "--- TRIM: while dismounting, with a share, a dependent and somebody in the volume"
busy=/mnt/user/data/busy.hc
truncate -s 200M "$busy"; mkfs.ext4 -q -F "$busy"; headers "$busy"
busy_loop=$(losetup -f --show "$busy"); LOOPS="$LOOPS $busy_loop"
busy_open() {
    linear vcm-busy "$busy_loop"; mkdir -p /mnt/addons/busy
    mount -o nosuid,nodev /dev/mapper/vcm-busy /mnt/addons/busy
}
busy_waste() { dd if=/dev/urandom of=/mnt/addons/busy/big bs=1M count=100 status=none; sync -f /mnt/addons/busy; rm /mnt/addons/busy/big; sync -f /mnt/addons/busy; }
busy_dismount() { "$E" dismount busy --json | field '[$a["ok"], $a["code"] ?? null]'; }
echo '{"volumes":[{"name":"busy","file":"'"$busy"'","trim":true,"dependents":[{"container":"app","grace":1}]}]}' | save > /dev/null
busy_open
dd if=/dev/urandom of=/mnt/addons/busy/keep bs=1M count=20 status=none
kept=$(sha256sum < /mnt/addons/busy/keep)
busy_waste
echo true > /run/t/docker/app
fake 'exec /run/t/fstrim-real "$@"'
exec 9> /mnt/addons/busy/open
same '[false,5]' "$(busy_dismount 9>&-)" "a file open for writing: busy"
[ ! -e /run/t/fstrim.log ] && ok "it was not trimmed" || bad "it was not trimmed"
exec 9>&-
same true "$(between 120 "$(on_disk "$busy")" 200)" "nothing freed"
real

# Shares need Samba's programs and its folder in /etc: throwaway ones, too.
mkdir /run/t/etc /run/t/etcwork
mount -t overlay overlay -o lowerdir=/etc,upperdir=/run/t/etc,workdir=/run/t/etcwork /etc || exit 1
mkdir -p /etc/samba
echo 'vcmtest:x:1999:100::/:/bin/false' >> /etc/passwd
printf '#!/bin/bash\n' > /usr/bin/testparm
# When a share is closed, its worker takes a second to leave the volume.
cat > /usr/bin/smbcontrol <<'STUB'
#!/bin/bash
[ "$2" = close-share ] && [ -s /run/t/worker.pid ] || exit 0
( sleep 1; kill "$(cat /run/t/worker.pid)"; rm /run/t/worker.pid ) > /dev/null 2>&1 < /dev/null &
STUB
chmod +x /usr/bin/testparm /usr/bin/smbcontrol
busy_shared() {
    echo '{"volumes":[{"name":"busy","file":"'"$busy"'","trim":true,"dependents":[{"container":"app","grace":1}],
        "share":{"users":{"vcmtest":"read-write"}}}]}' | save > /dev/null
    echo true > /run/t/docker/app
    inside 'add_share("busy", load_config()["busy"]["share"], "/mnt/addons/busy", false);'
}
back() { echo "[$(cat /run/t/docker/app),$(inside 'echo json_encode(share_active("busy"));')]"; }
busy_shared
same '[true,true]' "$(back)" "its dependent runs, and it is shared"

# Somebody stands in the folder all the time: that keeps it from being
# dismounted.
( cd /mnt/addons/busy && exec sleep 300 ) & holder=$!
sleep 0.2
fake 'exec /run/t/fstrim-real "$@"'
same '[false,5]' "$(busy_dismount)" "somebody stands in it: busy"
[ ! -e /run/t/fstrim.log ] && ok "without a trim first" || bad "without a trim first"
same '[true,true]' "$(back)" "its dependent and its share are back"
kill "$holder"; wait "$holder" 2> /dev/null
real

# Somebody who enters it during the trim.
enters='( cd /mnt/addons/busy && exec sleep 300 ) > /dev/null 2>&1 < /dev/null & echo $! > /run/t/holder.pid; sleep 0.2'
leaves() { kill "$(cat /run/t/holder.pid)"; sleep 0.2; }
all_back='"Its share was added again; its dependents were started again."'
long_slice "$enters"
in_slice "$E" dismount busy --json
kill -TERM "$engine"; wait "$job"
same "[false,5,$all_back]" "$(field '[$a["ok"], $a["code"], $a["details"]["restored"]]' < /run/t/first)" "a stop signal during the trim, then busy"
same '[true,true]' "$(back)" "its dependent and its share are back"
leaves
in_slice "$E" dismount --all --json
kill -TERM "$engine"; wait "$job"
same '[false,5,""]' "$(field '[$a["ok"], $a["results"][0]["code"], $a["results"][0]["details"]["restored"]]' < /run/t/first)" "the same with \"dismount all\": nothing is started again"
same '[false,false]' "$(back)" "as the signal ends all of it"
leaves
real
busy_shared
fake "$enters"'
echo "fstrim: $5: FITRIM ioctl failed: Input/output error" >&2; exit 1'
same '[false,5]' "$(busy_dismount)" "a fault, then busy"
same 1 "$(wc -l < /run/t/fstrim.log)" "(it was tried)"
leaves
real

busy_shared
fake 'cat /run/t/docker/app > /run/t/app.then
'"$enters"'
exec /run/t/fstrim-real "$@"'
busy_waste
"$E" dismount busy --json > /run/t/a
same "[false,5,$all_back]" "$(field '[$a["ok"], $a["code"], $a["details"]["restored"]]' < /run/t/a)" "somebody enters it during the trim: busy"
same true "$(between 20 "$(on_disk "$busy")" 60)" "its space is freed all the same"
same '[false,[true,true]]' "[$(cat /run/t/app.then),$(back)]" "its dependent was stopped then; it and the share are back"
leaves
real

fake 'exec /run/t/fstrim-real "$@"'
busy_waste
# Samba only gets a moment later out of a share that was closed.
cp /usr/bin/sleep /run/t/smbd
( cd /mnt/addons/busy && exec /run/t/smbd 300 ) & echo $! > /run/t/worker.pid
sleep 0.2
same '[true,null]' "$(busy_dismount)" "a computer is connected to its share: dismounted"
wait 2> /dev/null
same true "$(between 20 "$(on_disk "$busy")" 60)" "its space is freed"

# As a container that sees all of /mnt: it has the volume mounted, too, but no
# file open in it, and a dismount here reaches it ("slave").
mount --make-shared /mnt
busy_open; busy_waste
unshare -m --propagation slave sleep 300 & holder=$!
sleep 0.3
same 1 "$(grep -c ' /mnt/addons/busy ' "/proc/$holder/mountinfo")" "somebody else has it mounted as well"
rm -f /run/t/fstrim.log
same '[true,null]' "$(busy_dismount)" "that does not keep it from being dismounted"
same '[1,true]' "[$(wc -l < /run/t/fstrim.log),$(between 20 "$(on_disk "$busy")" 60)]" "nor its space from being freed"
same '"locked"' "$(state_of busy)" "it is locked"
kill "$holder"; wait "$holder" 2> /dev/null
mount --make-private /mnt
busy_open

busy_waste
same '[true,null]' "$(busy_dismount)" "nobody uses it: dismounted"
same true "$(between 20 "$(on_disk "$busy")" 60)" "its space is freed"
same '"locked"' "$(state_of busy)" "it is locked"
busy_open
same "$kept" "$(sha256sum < /mnt/addons/busy/keep)" "the kept file is intact"
"$E" dismount busy > /dev/null
real
echo "--- TRIM: which ZFS pool holds a file"
cat > /run/t/mounts <<'TABLE'
rootfs / rootfs rw 0 0
/dev/md1p1 /mnt/disk1 xfs rw 0 0
shfs /mnt/user fuse.shfs rw 0 0
cache /mnt/cache zfs rw 0 0
cache/data /mnt/cache/data zfs rw 0 0
/dev/sdx1 /mnt/cache/data/usb ext4 rw 0 0
disk4 /mnt/disk4 zfs rw 0 0
my\040pool/a/b /mnt/my\040pool/b zfs rw 0 0
TABLE
printf '#!/bin/bash\ncase "${!#}" in */unknown.hc) exit 1 ;; */array.hc) echo disk1 ;; *) echo cache ;; esac\n' > /usr/bin/getfattr
chmod +x /usr/bin/getfattr
pool_of() { unit 'zpool_of("'"$1"'", "/run/t/mounts")' "" ; }
unit() { php -r 'require "/run/t/code/scripts/engine-functions.php"; echo json_encode('"$1"');' | sed '/^#!/d'; }
same '"cache"' "$(pool_of /mnt/cache/a.hc)" "in the pool itself"
same '"cache"' "$(pool_of /mnt/cache/data/x/a.hc)" "in a dataset of it, as Unraid makes one per share"
same '"disk4"' "$(pool_of /mnt/disk4/data/a.hc)" "an array disk with ZFS"
same '"my pool"' "$(pool_of '/mnt/my pool/b/a.hc')" "a name with a space"
same null "$(pool_of /mnt/disk1/data/a.hc)" "an array disk without"
same null "$(pool_of /mnt/cache/data/usb/a.hc)" "something else mounted inside a pool"
same null "$(pool_of /mnt/cache2/a.hc)" "a name that only begins like a pool"
same '"cache"' "$(pool_of /mnt/user/data/a.hc)" "by its share, on the pool"
same null "$(pool_of /mnt/user/data/array.hc)" "by its share, on the array"
same null "$(pool_of /mnt/user/data/unknown.hc)" "Unraid does not say where"

echo "--- TRIM: a ZFS pool counts only when it writes out"
# The engine sees what the file took up at the last write-out. Here only "zpool sync"
# makes one, or written_out: the setting of the pool (zfs_txg_timeout) may be any.
sed -i "s|'/proc/mounts'|'/run/t/mounts'|; s|^    \$stat = @stat(\$file);|&\n    if (\$stat \&\& is_file('/run/t/counted')) { \$stat['blocks'] = (int) file_get_contents('/run/t/counted'); }|" /run/t/code/scripts/trim.php
same 1 "$(grep -c /run/t/counted /run/t/code/scripts/trim.php)" "(the engine counts late)"
zfile=/mnt/user/data/zfs.hc
cat > /usr/bin/zpool <<'STUB'
#!/bin/bash
echo "$*" >> /run/t/zpool.log
[ ! -e /run/t/zpool.fake ] || . /run/t/zpool.fake
[ "$*" = "sync cache" ] || exit 2
stat -c %b /mnt/user/data/zfs.hc > /run/t/counted
STUB
chmod +x /usr/bin/zpool
written_out() { stat -c %b "$zfile" > /run/t/counted; }
constant TRIM_COUNTS_LATE 6; constant TRIM_AT_DISMOUNT 20; constant TRIM_PER_CHECK 45
zfs_settings() { echo '{"volumes":[{"name":"zfs","file":"'"$zfile"'","trim":true'"$1"'}]}' | save > /dev/null; }
zfs_settings ''
quiet_volume zfs; written_out
zfs_waste() { dd if=/dev/zero of=/mnt/addons/zfs/big bs=1M count=100 status=none; sync -f /mnt/addons/zfs; rm /mnt/addons/zfs/big; sync -f /mnt/addons/zfs; }
zfs_state() { inside '$s = trim_state("zfs", live_volumes()["zfs"]["dm"]); echo json_encode('"$1"');'; }
# Deleted a moment ago, or long ago: the engine is told too little before, or the truth.
for when in "a moment ago" "long ago"; do
    zfs_waste; [ "$when" = "a moment ago" ] || written_out
    timed /run/t/a "$E" trim zfs --json
    same '[true,true]' "$(field '[$a["done"], $a["freed_bytes"] > 90000000]' < /run/t/a)" "deleted $when: freed, and it says how much"
    same true "$(field '$a[1] < 4000' < /run/t/a.end)" "deleted $when: without waiting"
    same '[null,true]' "$(zfs_state '[$s["why"], $s["left"] < 64000000]')" "deleted $when: the disk is not blamed, little is left"
done
refill zfs; written_out; unused 300 zfs
same '[["zfs"],[]]' "$(check)" "in a quiet moment"
same true "$(between 0 "$(on_disk "$zfile")" 60)" "its space is freed"
refill zfs; written_out; unused 300 zfs
same '[["zfs"],[]]' "$(check)" "and the next time"
zfs_waste
"$E" dismount zfs > /dev/null
same '["locked",true]' "[$(state_of zfs),$(between 0 "$(on_disk "$zfile")" 60)]" "deleted just before the dismount: freed all the same"
reopened zfs; written_out
fake 'exit 0'
same '[true,0]' "$("$E" trim zfs --json | field '[$a["ok"], $a["freed_bytes"]]')" "a pool that gives nothing back"
same '"disk"' "$(zfs_state '$s["why"]')" "is known as such"
real
"$E" dismount zfs > /dev/null

echo "--- TRIM: a ZFS pool that does not write out in time"
zfs_settings ',"idle_lock":5'
constant TRIM_AT_DISMOUNT 0
reopened zfs; written_out
echo 'exit 1' > /run/t/zpool.fake
rm /run/t/zpool.log
same '[true,0,"It is not clear how much was freed of \"zfs\": its ZFS pool did not answer in time."]' \
    "$("$E" trim zfs --json | field '[$a["done"], $a["freed_bytes"], $a["message"]]')" "by hand: it says so"
same 1 "$(wc -l < /run/t/zpool.log)" "and does not ask the pool again"
same '[0,0,null]' "$(zfs_state '[$s["next"], $s["left"], $s["why"]]')" "nothing is concluded"
refill zfs; written_out; unused 300 zfs
same '[[],[]]' "$(check)" "in a quiet moment"
same true "$(later zfs)" "not again for 25 hours"
same '[[],["zfs"]]' "$(check)" "so the idle lock is not put off"
constant TRIM_AT_DISMOUNT 8
reopened zfs
echo 'exec sleep 30' > /run/t/zpool.fake
timed /run/t/a "$E" dismount zfs
same '[0,true]' "$(field '[$a[0], $a[1] < 12000]' < /run/t/a.end)" "one that hangs does not hold up a dismount for long"
same '"locked"' "$(state_of zfs)" "the volume is locked"
constant TRIM_AT_DISMOUNT 2
reopened zfs
timed /run/t/a "$E" dismount zfs
same '[0,true]' "$(field '[$a[0], $a[1] < 5000]' < /run/t/a.end)" "nor for longer than there is time"
# One that cannot even be ended, as a program that waits for a dead disk.
reopened zfs
echo 'trap "" TERM; exec sleep 20' > /run/t/zpool.fake; rm /run/t/zpool.log
"$E" trim zfs --json > /run/t/first 2>&1 & job=$!
for _ in $(seq 50); do [ -s /run/t/zpool.log ] && break; sleep 0.1; done
timed /run/t/a "$E" fix-top zfs
wait "$job"
same '[0,true]' "$(field '[$a[0], $a[1] < 9000]' < /run/t/a.end)" "an action that waits for the trim gets its turn"
same true "$(field '$a["gave_way"]' < /run/t/first)" "as the trim gave way"
echo 'exit 0' > /run/t/zpool.fake
printf '#!/bin/bash\nexec sleep 20\n' > /usr/bin/getfattr
timed /run/t/a inside 'echo json_encode(trim_count_now(["file" => "/mnt/user/data/zfs.hc"], 1));'
same '[null,true]' "[$(cat /run/t/a),$(field '$a[1] < 4000' < /run/t/a.end)]" "nor is it waited for long where the file lies"
umount /var/local

echo
[ "$fails" = 0 ] && echo "PASS" || echo "FAIL: $fails check(s) failed"
[ "$fails" = 0 ]
