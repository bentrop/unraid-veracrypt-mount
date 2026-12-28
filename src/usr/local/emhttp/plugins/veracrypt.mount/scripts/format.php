<?php
/*
 * format.php: making a file system in a volume that has none (FS-7,
 * docs/DESIGN-format.md).
 *
 * Functions and constants only; vcmount loads it. Formatting erases, so a
 * volume counts as empty only if everything read from it says so.
 */

// What can be made, in the order in which the page offers it. Not FAT32, exFAT
// and NTFS: VeraCrypt on Windows makes those itself. "min": the smallest volume
// in bytes. No "force" option, so the tools look for themselves as well; and
// nothing is discarded, as that is for TRIM to decide.
const FORMATS = [
    'xfs' => ['label' => 'XFS', 'min' => 300 * 1048576, 'command' => ['mkfs.xfs', '-q', '-K']],
    'btrfs' => ['label' => 'Btrfs', 'min' => 128 * 1048576, 'command' => ['mkfs.btrfs', '-q', '-K']],
    'ext4' => ['label' => 'ext4', 'min' => 8 * 1048576, 'command' => ['mkfs.ext4', '-q', '-E', 'nodiscard']],
];
const FORMAT_TIMEOUT = 600;      // seconds; less if the caller has less time (--within)
const FORMAT_NEEDS = 60;         // not begun with less time than this left
// What is read to see whether a volume is empty, in bytes.
const EMPTY_START = 8 * 1048576;
const EMPTY_END = 1048576;
const EMPTY_PLACES = 256;        // places spread evenly over the volume
const EMPTY_PIECE = 16384;       // read around each of them
// Where Btrfs, ext4 (with blocks of 4 KB) and NTFS keep copies or their tables.
const EMPTY_COPIES = [67108864, 134217728, 402653184, 3221225472, 274877906944];
// Chi-square of 512 bytes over the 256 values: random data reach 255, give or
// take 23. Text, tables and half-empty sectors reach thousands.
const EMPTY_RANDOM = 500;

/** The size of a block device in bytes, or null. */
function device_size(string $device): ?int
{
    $sectors = small_file('/sys/block/' . dm_name($device) . '/size');
    return $sectors !== null && preg_match('/\A[0-9]+\z/', trim($sectors)) === 1 ? (int) trim($sectors) * 512 : null;
}

/**
 * Could these bytes be from a volume nobody has written to? Such a volume shows
 * zeros where VeraCrypt filled it, and random data where it did not: whatever is
 * in the file there, it is "decrypted" into noise.
 */
function looks_unwritten(string $data): bool
{
    static $zeros = null;
    $zeros ??= str_repeat("\0", 512);
    foreach (str_split($data, 512) as $sector) {
        if ($sector === $zeros) {
            continue;
        }
        $length = strlen($sector);
        $sum = 0;
        foreach (count_chars($sector, 1) as $count) {
            $sum += $count * $count;
        }
        if ($sum * 256 / $length - $length > EMPTY_RANDOM) {
            return false;
        }
    }
    return true;
}

/** Does an unlocked volume hold nothing at all, as far as samples can tell? null: it could not be read. */
function device_empty(string $device): ?bool
{
    $size = device_size($device);
    $handle = @fopen($device, 'rb');
    if ($size === null || $size === 0 || $handle === false) {
        return null;
    }
    $places = [];
    for ($at = 0; $at < min(EMPTY_START, $size); $at += 1048576) {
        $places[$at] = 1048576;
    }
    $places[max(0, $size - EMPTY_END)] = EMPTY_END;
    $middles = EMPTY_COPIES;
    for ($i = 1; $i < EMPTY_PLACES; $i++) {
        $middles[] = intdiv($size, EMPTY_PLACES) * $i;
    }
    foreach ($middles as $middle) {
        if ($middle < $size) {
            // On both sides, as file systems round such places; whole sectors.
            $places[max(0, intdiv($middle, 512) * 512 - EMPTY_PIECE / 2)] ??= EMPTY_PIECE;
        }
    }
    ksort($places);   // a hard disk then moves in one direction
    try {
        foreach ($places as $at => $length) {
            $length = min($length, $size - $at);
            $data = @fseek($handle, $at) === 0 ? @stream_get_contents($handle, $length) : false;
            if ($data === false || strlen($data) !== $length) {
                return null;
            }
            if (!looks_unwritten($data)) {
                return false;
            }
        }
    } finally {
        fclose($handle);
    }
    return true;
}

/** A refusal with a reason the page understands. The caller locks the volume again. */
function format_fail(string $message, string $reason, int $code = CODE_FILESYSTEM, array $more = []): Fail
{
    $fail = new Fail($message, $code);
    $fail->details = ['reason' => $reason] + $more;
    return $fail;
}

/**
 * blkid found no file system on an unlocked volume ($code: its result code). May
 * $format be made there? Returns if so; throws otherwise, and with $format null
 * always: then the answer offers what can be made. $hidden_twin: asks whether the
 * same file is used for a hidden volume, see hidden_twin().
 */
function check_formattable(string $device, int $code, bool $read_only, ?string $format, callable $hidden_twin): void
{
    // 2: nothing found. 8: signs of several file systems. Others: it failed.
    $empty = $code === 2 ? device_empty($device) : null;
    if ($empty === null) {
        throw format_fail('The volume was unlocked, but it could not be found out which file system it has'
            . ($code === 8 ? ' (there are signs of more than one).' : '.'), 'unclear');
    }
    if (!$empty) {
        throw format_fail('The volume was unlocked, but no file system was found, although it is not empty. '
            . 'Its file system may be damaged, or be one that is not known here. Nothing was changed. If it should '
            . 'contain files, open it in VeraCrypt on the computer where it was last used, or restore a backup.', 'not_empty');
    }
    $none = 'This volume has no file system yet';
    if ($read_only) {
        throw format_fail("$none, and it is opened read-only, so none can be made. Switch read-only off, then mount it again.",
            'read_only');
    }
    $twin = $hidden_twin();
    if ($twin !== null) {
        throw format_fail($twin['how'] === 'unknown'
            ? "$none. It cannot be formatted now, because a disk or network folder did not answer in time: "
                . "\"{$twin['name']}\" may be a hidden volume in the same file, which formatting would destroy. Try again."
            : "$none. It cannot be formatted, because \"{$twin['name']}\" opens the hidden volume in the same file, "
                . 'which formatting would destroy.' . file_doubt($twin['how']), 'hidden', CODE_REFUSED);
    }
    $size = (int) device_size($device);
    $formats = [];
    foreach (FORMATS as $type => $f) {
        $formats[] = ['type' => $type, 'label' => $f['label'], 'min_bytes' => $f['min'], 'fits' => $size >= $f['min']];
    }
    $about = ['size_bytes' => $size, 'formats' => $formats];
    if ($format === null) {
        throw in_array(true, array_column($formats, 'fits'), true)
            ? format_fail("$none.", 'no_filesystem', CODE_FILESYSTEM, $about)
            : format_fail("$none, and it is too small for one.", 'too_small');
    }
    if ($size < FORMATS[$format]['min']) {
        throw format_fail('The volume is too small for ' . FORMATS[$format]['label'] . ': it needs at least '
            . FORMATS[$format]['min'] / 1048576 . ' MB. Nothing was changed.', 'no_filesystem', CODE_REFUSED, $about);
    }
}

/** Make a file system on an unlocked volume that check_formattable() has just passed. */
function make_filesystem(string $device, string $format): void
{
    $label = FORMATS[$format]['label'];
    $command = FORMATS[$format]['command'];
    $command[0] = program($command[0]);
    $command[] = $device;
    if (out_of_time(FORMAT_NEEDS)) {
        throw format_fail('Unlocking took so long that there was no time left for formatting. Nothing was changed.',
            'format_failed');
    }
    // A stop of the array ends it: the volume is empty, and must not hold up the disks.
    $r = run($command, fitting(FORMAT_TIMEOUT, 15), give_way: true);
    $made = $r['code'] === 0 ? run([program('blkid'), '-p', '-o', 'value', '-s', 'TYPE', $device], TOOL_TIMEOUT) : null;
    if ($made !== null && trim($made['out']) === $format) {
        return;
    }
    throw format_fail("Formatting with $label did not work"
        . ($r['timed_out'] ? ': it took too long and was stopped.'
            : ($r['gave_way'] ? ': it was ended, because the array, Docker or this action is being stopped.' : '.'))
        . (trim($r['err']) === '' ? '' : "\n" . trim($r['err']))
        . "\nIf the volume no longer counts as empty now, create it again in VeraCrypt: there was nothing in it.", 'format_failed');
}
