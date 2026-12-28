#!/bin/bash
# trimtest-ram-on-bob.sh: how the NTFS and Btrfs drivers trim, tested only in RAM.
# Started by scripts/trimtest.sh ram. No password, no volume, no disk, no share.
#
# Everything lies in /dev/shm/vcm-trimram (RAM): small image files, mounted there as
# loop devices, and deleted at the end. Deletions name each file in full.
#
# NTFS: shows that the kernel's ntfs3 driver destroys data when it trims (found with
# 6.18.64 on 2026-12-27; docs/DESIGN-trim.md, section 9). It looks at the "used" map in
# blocks ("windows"). The test builds a case where window A ends free, B is full and C
# starts free, then trims copies of that image:
#   whole:   the whole volume at once
#   window:  one window per call
#   remount: like window, but "discard" is switched on only for the trim
# All three destroyed space in use. Run it again when a newer kernel may have fixed it.
# Btrfs: does trimming work, and is a kept file intact?

set -u
D=/dev/shm/vcm-trimram
POINT=$D/mnt
LOOP=""
FAILED=0
OPTIONS=nosuid,nodev,uid=99,gid=100,windows_names   # as the plugin mounts NTFS

stop() { echo "STOPPED: $*"; exit 1; }
detach() {
    if grep -q " $POINT " /proc/mounts; then umount "$POINT" || return 1; fi
    if [ -n "$LOOP" ]; then losetup -d "$LOOP" || return 1; LOOP=""; fi
}
cleanup() {
    trap - EXIT
    detach || { echo "LEFT BEHIND: $POINT or $LOOP is still in use"; exit 1; }
    rm -f /dev/shm/vcm-trimram/base.img /dev/shm/vcm-trimram/work.img /dev/shm/vcm-trimram/btrfs.img
    rm -f /dev/shm/vcm-trimram/ntfs.map /dev/shm/vcm-trimram/craft.php /dev/shm/vcm-trimram/err
    rmdir /dev/shm/vcm-trimram/mnt /dev/shm/vcm-trimram
}
attach() { LOOP=$(losetup -f --show "$1") || stop "no loop device"; }
shown() { grep " $POINT " /proc/mounts | cut -d' ' -f4; }

[ "$(id -u)" = 0 ] || stop "needs root"
[ "$(stat -f -c %T /dev/shm)" = tmpfs ] || stop "/dev/shm is not in RAM"
[ ! -e "$D" ] || stop "$D is left from an earlier run"
[ "$(awk '/^MemAvailable/ {print $2}' /proc/meminfo)" -gt 4194304 ] || stop "less than 4 GB of memory free"
mkdir -p "$POINT"; trap cleanup EXIT; trap 'exit 1' HUP INT TERM

cat > "$D/craft.php" <<'PHP'
<?php
// craft <image> <map>:            marks windows A, B and C in the volume's own $Bitmap
// check <original> <image> <map>: what happened to the used and the free clusters there
[$self, $what, $image] = $argv;
function u(string $s, int $at, int $n): int { $v = 0; for ($i = $n - 1; $i >= 0; $i--) { $v = $v << 8 | ord($s[$at + $i]); } return $v; }
function quit(string $m): never { echo "STOPPED: $m\n"; exit(1); }
if ($what === 'craft') {
    $d = file_get_contents($image);
    substr($d, 3, 4) === 'NTFS' || quit('no NTFS image');
    $c = u($d, 11, 2) * ord($d[13]);               // bytes per cluster
    $n = intdiv(u($d, 40, 8), ord($d[13]));        // clusters
    $r = u($d, 48, 8) * $c + 6 * 1024;             // MFT record 6 is $Bitmap
    substr($d, $r, 4) === 'FILE' || quit('MFT record 6 not found');
    for ($a = $r + u($d, $r + 20, 2); u($d, $a, 4) !== 0x80; $a += u($d, $a + 4, 4)) { u($d, $a, 4) === 0xffffffff && quit('no data in $Bitmap'); }
    ord($d[$a + 8]) === 1 || quit('$Bitmap is resident');
    $p = $a + u($d, $a + 32, 2);
    $h = ord($d[$p]); $len = u($d, $p + 1, $h & 15); $lcn = u($d, $p + 1 + ($h & 15), $h >> 4);
    ord($d[$p + 1 + ($h & 15) + ($h >> 4)]) === 0 || quit('$Bitmap is in pieces');
    $len * $c * 8 >= $n || quit('$Bitmap is too short');
    $map = $lcn * $c; $w = 8 * $c;                 // clusters per window; $c bytes of map each
    ord($d[$map]) & 1 || quit('the start of the volume is not marked used, so the map was not found');
    for ($i = 1; ; $i++) {
        ($i + 3) * $w > $n && quit('no three free windows');
        if (trim(substr($d, $map + $i * $c, 3 * $c), "\0") === '') { break; }
    }
    $free = 96;                                    // clusters left free at the end of A and the start of C
    $new = str_repeat("\xff", $c - $free / 8) . str_repeat("\0", $free / 8) . str_repeat("\xff", $c)
         . str_repeat("\0", $free / 8) . str_repeat("\xff", $c - $free / 8);
    $f = fopen($image, 'r+'); fseek($f, $map + $i * $c); fwrite($f, $new); fclose($f);
    file_put_contents($argv[3], json_encode(['c' => $c, 'w' => $w, 'first' => $i * $w, 'free' => $free, 'n' => $n]));
    echo "NTFS image: $n clusters of $c bytes, window " . $w * $c / 1048576 . " MB; A, B, C are windows $i to " . ($i + 2) . "\n";
    exit(0);
}
$m = json_decode(file_get_contents($argv[4]), true); $c = $m['c']; $w = $m['w'];
$old = file_get_contents($image); $new = file_get_contents($argv[3]);
$lost = $kept = 0; $where = [];
for ($k = 0; $k < 3 * $w; $k++) {
    $at = ($m['first'] + $k) * $c; $isfree = $k >= $w - $m['free'] && $k < $w || $k >= 2 * $w && $k < 2 * $w + $m['free'];
    $same = substr_compare($new, substr($old, $at, $c), $at, $c) === 0;
    if (!$isfree && !$same) {
        $lost++;
        $zero = trim(substr($new, $at, $c), "\0") === '' ? 'emptied' : 'changed';
        $z = count($where) - 1;
        if ($z >= 0 && $where[$z][1] === $k - 1 && $where[$z][2] === $zero) { $where[$z][1] = $k; } else { $where[] = [$k, $k, $zero]; }
    }
    if ($isfree && $same) { $kept++; }
}
echo "  used clusters destroyed: $lost of " . (3 * $w - 2 * $m['free']) . "; free clusters not given back: $kept of " . 2 * $m['free'] . "\n";
foreach (array_slice($where, 0, 5) as [$from, $to, $zero]) { echo '    window ' . 'ABC'[intdiv($from, $w)] . ', clusters ' . $from % $w . ' to ' . $to % $w . ": $zero\n"; }
exit($lost ? 2 : ($kept ? 3 : 0));
PHP

if command -v mkntfs >/dev/null; then
    head -c 64M /dev/urandom > "$D/base.img"
    attach "$D/base.img"; mkntfs -Q -F -q -s 512 -c 512 "$LOOP" >/dev/null 2>"$D/err" || stop "mkntfs: $(head -1 "$D/err")"
    sync "$LOOP"; detach || stop "could not detach"
    php "$D/craft.php" craft "$D/base.img" "$D/ntfs.map" || exit 1
    size=$(stat -c %s "$D/base.img"); step=$(php -r '$m = json_decode(file_get_contents($argv[1]), true); echo $m["w"] * $m["c"];' "$D/ntfs.map")
    for way in whole window remount; do
        echo "== NTFS, $way"
        cp "$D/base.img" "$D/work.img"; attach "$D/work.img"
        first=$OPTIONS,discard; [ $way = remount ] && first=$OPTIONS
        mount -t ntfs3 -o "$first" "$LOOP" "$POINT" || stop "could not mount the NTFS image"
        if [ $way = remount ]; then
            fstrim "$POINT" 2>/dev/null && echo "  without discard: trimmed all the same" || echo "  without discard: refused, as expected"
            echo "  options before: $(shown)"
            mount --options-mode ignore -o "remount,$OPTIONS,discard" "$POINT" || { echo "  FAILED: remount with discard"; FAILED=1; }
            echo "  while trimming: $(shown)"
        fi
        errors=0
        if [ $way = whole ]; then fstrim "$POINT" || errors=1
        else for (( at = 0; at < size - step; at += step )); do fstrim -o $at -l "$step" "$POINT" 2>"$D/err" || { errors=$((errors + 1)); [ $errors = 1 ] && cat "$D/err"; }
            if [ $way = window ] && [ -z "${told:-}" ]; then
                sync -f "$POINT"; php "$D/craft.php" check "$D/base.img" "$D/work.img" "$D/ntfs.map" > "$D/err"
                [ $? = 2 ] && { told=yes; echo "  first damage after trimming window $((at / step)):"; cat "$D/err"; }
            fi; done; fi
        if [ $way = remount ]; then
            mount --options-mode ignore -o "remount,$OPTIONS" "$POINT" || { echo "  FAILED: remount without discard"; FAILED=1; }
            echo "  options after:  $(shown)"
        fi
        sync -f "$POINT"; detach || stop "could not detach"
        echo "  $errors errors from fstrim"
        php "$D/craft.php" check "$D/base.img" "$D/work.img" "$D/ntfs.map"; code=$?
        case $way:$code in
            *:0) echo "RESULT: no damage in this case (the driver may have been fixed)" ;;
            *:2) echo "RESULT: the driver DESTROYED space in use, as known" ;;
            *) echo "RESULT: unexpected (code $code)"; FAILED=1 ;;
        esac
    done
else echo "== NTFS: skipped, no mkntfs"; fi

if command -v mkfs.btrfs >/dev/null; then
    echo "== Btrfs"
    head -c 300M /dev/urandom > "$D/btrfs.img"; attach "$D/btrfs.img"
    mkfs.btrfs -q -K -f "$LOOP" 2>"$D/err" || stop "mkfs.btrfs: $(head -1 "$D/err")"
    mount -t btrfs -o nosuid,nodev,noexec,nodiscard "$LOOP" "$POINT" || stop "could not mount the Btrfs image"
    disk() { sync -f "$POINT"; echo $(( $(stat -c %b "$D/btrfs.img") * 512 / 1048576 )); }
    head -c 20M /dev/urandom > "$POINT/kept"; head -c 120M /dev/urandom > "$POINT/gone"; sync -f "$POINT"
    sum=$(md5sum < "$POINT/kept"); rm /dev/shm/vcm-trimram/mnt/gone; before=$(disk); size=$(blockdev --getsize64 "$LOOP"); errors=0
    for i in 0 1 2 3 4 5 6 7; do fstrim -o $(( size / 8 * i )) -l $(( size / 8 )) "$POINT" 2>"$D/err" || { errors=$((errors + 1)); [ $errors = 1 ] && cat "$D/err"; }; done
    slices=$(disk); fstrim "$POINT"; full=$(disk)
    echo "  in RAM before $before MB, after 8 slices $slices MB ($errors errors), after a full trim $full MB"
    umount "$POINT" && mount -t btrfs -o ro "$LOOP" "$POINT" && [ "$(md5sum < "$POINT/kept")" = "$sum" ] && echo "  kept file intact" || { echo "  FAILED: kept file damaged"; FAILED=1; }
    detach || stop "could not detach"
else echo "== Btrfs: skipped, no mkfs.btrfs"; fi
cleanup
[ ! -e "$D" ] && echo "Cleaned up: nothing left in RAM."
exit $FAILED
