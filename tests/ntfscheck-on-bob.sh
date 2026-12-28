#!/bin/bash
# ntfscheck-on-bob.sh: would ntfsresize do as the second opinion, and does an NTFS volume reuse deleted space?
# Only in RAM: everything lies in /dev/shm/vcm-ntfscheck and is deleted at the end.
# Needs up to 2 GB of memory. Results of 2026-12-27: docs/STUDY-ntfs-trim.md, section 9.
set -u
D=/dev/shm/vcm-ntfscheck; POINT=$D/mnt; LOOP=""; BAD=0
OPTIONS=nosuid,nodev,uid=99,gid=100,windows_names   # as the plugin mounts NTFS
stop() { echo "STOPPED: $*"; exit 1; }
detach() {
    if grep -q " $POINT " /proc/mounts; then umount "$POINT" || return 1; fi
    if [ -n "$LOOP" ]; then losetup -d "$LOOP" || return 1; LOOP=""; fi
}
cleanup() {
    trap - EXIT
    detach || { echo "LEFT BEHIND: $POINT or $LOOP is still in use"; exit 1; }
    rm -f /dev/shm/vcm-ntfscheck/a.img /dev/shm/vcm-ntfscheck/b.img /dev/shm/vcm-ntfscheck/c.img
    rm -f /dev/shm/vcm-ntfscheck/use.php /dev/shm/vcm-ntfscheck/hurt.php /dev/shm/vcm-ntfscheck/out
    rmdir /dev/shm/vcm-ntfscheck/mnt /dev/shm/vcm-ntfscheck && echo "Cleaned up: nothing left in RAM."
}
attach() { LOOP=$(losetup -f --show "$1") || stop "no loop device"; }
mnt() { mount -t ntfs3 -o "$OPTIONS" "$LOOP" "$POINT" || stop "could not mount"; }
ram() { echo $(( $(stat -c %b "$1") * 512 / 1000000 )); }
# opinion <text> <accept|refuse>: ask ntfsresize, which only reads with --info
opinion() {
    local t0 code; t0=$(date +%s%N)
    ntfsresize --info --no-progress-bar "$LOOP" > "$D/out" 2>&1 < /dev/null; code=$?
    local ms=$(( ($(date +%s%N) - t0) / 1000000 )) said=refuse; [ $code = 0 ] && said=accept
    if [ $said = "$2" ]; then echo "ok:   $1: ${said}s ($ms ms)"; else echo "BAD:  $1: ${said}s, expected $2"; BAD=$((BAD + 1)); fi
    if [ $said = refuse ]; then grep -iE "error|mismatch|failed|dirty|inconsist|chkdsk|account" "$D/out" | head -4 | sed 's/^/        /'; fi
}

[ "$(id -u)" = 0 ] || stop "needs root"
[ "$(stat -f -c %T /dev/shm)" = tmpfs ] || stop "/dev/shm is not in RAM"
[ ! -e "$D" ] || stop "$D is left from an earlier run"
[ "$(awk '/^MemAvailable/ {print $2}' /proc/meminfo)" -gt 6291456 ] || stop "less than 6 GB of memory free"
for p in mkntfs ntfsresize ntfscat ntfsfix; do printf '%-11s %s\n' "$p" "$(command -v $p || echo MISSING)"; done
command -v mkntfs > /dev/null || stop "no mkntfs"
mkdir -p "$POINT"; trap cleanup EXIT; trap 'exit 1' HUP INT TERM

cat > "$D/use.php" <<'PHP'
<?php
// use.php <mount point> <round>: a rough day in the life of a volume
[$self, $p, $round] = $argv; $round = (int) $round; mt_srand(1000 + $round);
$junk = random_bytes(4 << 20);
$put = fn($f, $n, $mode = 'w') => ($h = @fopen($f, $mode)) && [@fwrite($h, substr($junk, mt_rand(0, 1 << 20), $n)), fclose($h)];
$top = "$p/round $round"; mkdir($top); $files = [];
for ($d = 0; $d < 30; $d++) { mkdir("$top/Ordner äöü $d"); }
for ($i = 0; $i < 1500; $i++) {
    $f = "$top/Ordner äöü " . mt_rand(0, 29) . "/" . str_repeat(chr(97 + $i % 26), mt_rand(3, 90)) . " $i.txt";
    $put($f, mt_rand(0, 3) ? mt_rand(0, 60000) : mt_rand(0, 600)); $files[] = $f;
}
for ($pass = 0; $pass < 25; $pass++) { for ($k = 0; $k < 20; $k++) { $put("$top/grows $k.bin", mt_rand(1000, 40000), 'a'); } }   // interleaved: fragments
shuffle($files);
foreach (array_slice($files, 0, 300) as $f) { rename($f, "$top/renamed " . basename($f)); }
foreach (array_slice($files, 300, 600) as $f) { unlink($f); }
foreach (array_slice($files, 900, 100) as $f) { $h = fopen($f, 'r+'); ftruncate($h, mt_rand(0, 3) ? 10 : 200000); fclose($h); }
$h = fopen("$top/holes.bin", 'w'); for ($i = 0; $i < 20; $i++) { fseek($h, $i * 3000000); fwrite($h, substr($junk, 0, 5000)); } fclose($h);
@link("$top/grows 1.bin", "$top/second name.bin");
if ($round === 3) {   // fill it to the brim, then make room again
    for ($i = 0; $i < 400; $i++) { $h = @fopen("$top/fill $i", 'w'); if (!$h) { break; } $n = @fwrite($h, $junk); fclose($h); if ($n !== strlen($junk)) { break; } }
    echo "      (filled to " . round(disk_free_space($p) / 1e6, 1) . " MB free, then emptied)\n";
    for (; $i >= 0; $i--) { @unlink("$top/fill $i"); }
}
if ($round > 1) {     // the round before last goes
    $gone = "$p/round " . ($round - 1);
    $it = new RecursiveIteratorIterator(new RecursiveDirectoryIterator($gone, FilesystemIterator::SKIP_DOTS), RecursiveIteratorIterator::CHILD_FIRST);
    foreach ($it as $f) { $f->isDir() ? rmdir($f) : unlink($f); }
    rmdir($gone);
}
PHP
cat > "$D/hurt.php" <<'PHP'
<?php
// hurt.php <image> <used|free>: turn round one bit of the volume's own map: a used cluster becomes free, or a free one used
[$self, $image, $what] = $argv; $f = fopen($image, 'r+');
$get = function (int $at, int $n) use ($f) { fseek($f, $at); return fread($f, $n); };
$u = function (string $s, int $at, int $n) { $v = 0; for ($i = $n - 1; $i >= 0; $i--) { $v = $v << 8 | ord($s[$at + $i]); } return $v; };
$b = $get(0, 512); $c = $u($b, 11, 2) * ord($b[13]);
$rec = $get($u($b, 48, 8) * $c + 6 * 1024, 1024); substr($rec, 0, 4) === 'FILE' || exit("STOPPED: record 6 not found\n");
for ($a = $u($rec, 20, 2); $u($rec, $a, 4) !== 0x80; $a += $u($rec, $a + 4, 4)) { $u($rec, $a, 4) === 0xffffffff && exit("STOPPED: no map\n"); }
$p = $a + $u($rec, $a + 32, 2); $h = ord($rec[$p]); $len = $u($rec, $p + 1, $h & 15); $lcn = $u($rec, $p + 1 + ($h & 15), $h >> 4);
$map = $get($lcn * $c, $len * $c);
$at = $what === 'used' ? $u($b, 48, 8) >> 3 : strpos($map, "\0", 2000);       // the file table's own first cluster, or a free place
$new = $what === 'used' ? $map[$at] & chr(~(1 << ($u($b, 48, 8) & 7)) & 255) : "\x01";
$new !== $map[$at] || exit("STOPPED: nothing to change\n");
fseek($f, $lcn * $c + $at); fwrite($f, $new); fclose($f);
PHP

echo; echo "== 1. Does ntfsresize accept what the ntfs3 driver leaves behind?"
if command -v ntfsresize > /dev/null; then
    for cluster in 4096 512; do
        echo "-- clusters of $cluster bytes"
        size=700448768; [ $cluster = 512 ] && size=300003840      # neither gives a multiple of 8 clusters
        truncate -s $size "$D/a.img"; attach "$D/a.img"
        mkntfs -Q -F -q -c $cluster "$LOOP" > /dev/null 2> "$D/out" || stop "mkntfs: $(head -1 "$D/out")"
        opinion "freshly made" accept
        for round in 1 2 3 4; do
            mnt; php "$D/use.php" "$POINT" $round 2>&1 | head -5; umount "$POINT" || stop "umount"
            opinion "after round $round" accept
        done
        ntfscat -i 10 "$LOOP" > /dev/null 2>&1 && ntfscat -i 6 "$LOOP" 2> /dev/null | wc -c | sed 's/^/      map read with ntfscat, bytes: /'
        detach || stop "detach"
        for how in used free; do
            cp --sparse=always "$D/a.img" "$D/b.img"; php "$D/hurt.php" "$D/b.img" $how; attach "$D/b.img"
            [ $how = used ] && text="damaged: a cluster in use marked free" || text="damaged: a free cluster marked used"
            opinion "$text" refuse; detach || stop "detach"
        done
        rm -f /dev/shm/vcm-ntfscheck/a.img /dev/shm/vcm-ntfscheck/b.img
    done
else echo "ntfsresize is not installed: this way is out."; BAD=1; fi

echo; echo "== 2. Does an NTFS volume without TRIM stay small in a file with holes (2 GB, sparse)?"
truncate -s 2000M "$D/c.img"; attach "$D/c.img"; mkntfs -Q -F -q "$LOOP" > /dev/null 2>&1 || stop "mkntfs"
echo "empty: $(ram "$D/c.img") MB on disk"
for i in 1 2 3 4 5 6; do
    mnt; head -c 150M /dev/urandom > "$POINT/film $i"; sync -f "$POINT"
    [ "$i" -gt 1 ] && rm "$POINT/film $((i - 1))"
    umount "$POINT" || stop "umount"
    echo "150 MB written, the one before deleted, mounted anew, no. $i: $(ram "$D/c.img") MB on disk"
done
mnt
for i in 7 8 9 10 11 12; do rm "$POINT/film $((i - 1))"; head -c 150M /dev/urandom > "$POINT/film $i"; sync -f "$POINT"; done
echo "six times more without dismounting, deleting first: $(ram "$D/c.img") MB on disk (150 MB in it)"
umount "$POINT" || stop "umount"
echo; [ $BAD = 0 ] && echo "RESULT: ntfsresize agrees in every case." || echo "RESULT: $BAD case(s) not as hoped."
