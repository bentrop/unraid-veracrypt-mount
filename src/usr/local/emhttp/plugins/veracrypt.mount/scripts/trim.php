<?php
/*
 * trim.php: giving free space back to the disk (TRIM, docs/DESIGN-trim.md).
 *
 * Functions and constants only; vcmount loads it. Success is judged by what
 * the volume file takes up on the disk, never by what a tool reports.
 */

// Worth it: 1 GB, or a tenth of the volume if that is less, never below 64 MB.
// MB and GB as the pages show them.
const TRIM_MIN = 64000000;
const TRIM_ENOUGH = 1000000000;
// What is remembered per volume, in RAM only. JSON: name => state.
const TRIM_STATE_FILE = RUN_DIR . '/trimmed';
// The filesystems that can be trimmed. Not FAT32 ("vfat") and NTFS: Linux's
// drivers can destroy data when they do it. See trim_shut_off().
const TRIM_FILESYSTEMS = ['ext2', 'ext3', 'ext4', 'xfs', 'btrfs', 'exfat'];
// Exists only while a trim runs. JSON: name, pid, start (when that process
// began), alone (no other work under the same lock), percent (null if unknown).
const TRIM_FILE = RUN_DIR . '/trimming';
// Written by an action that wants the lock while a trim holds it; the trim then
// stops (take_lock()). "<pid> <when that process began>" of the action. One left
// behind is removed by the next trim.
const YIELD_FILE = RUN_DIR . '/yield';
const YIELD_WAIT = 10;           // seconds such an action waits for the lock at most
const YIELD_OVER = 1;            // seconds without a running trim until it stops waiting
const YIELD_LOOKS = 3;           // looks for a running trim, a tenth of a second apart
// One slice of a volume, in bytes: the first, the smallest and the largest.
// Always whole 64 MiB; only the last one takes what is left.
const TRIM_SLICE = 1073741824;
const TRIM_SLICE_MIN = 67108864;
const TRIM_SLICE_MAX = 68719476736;
const TRIM_FAST = 0.5;           // seconds; after a quicker slice the next one is twice as large
const TRIM_SLOW = 2;             // seconds; after a slower one, half as large
const TRIM_CALL_TIMEOUT = 600;   // seconds for "vcmount trim"; for one slice, if the caller sets no end
const STAT_TIMEOUT = 3;           // seconds for the size of a file on a drive that may not answer
const TRIM_NOTICEABLE = 1000000; // bytes; less than this counts as nothing
const TRIM_COUNTS_LATE = 6;      // seconds a disk may need until it shows what was freed; for ZFS see trim_count_now()
const TRIM_AT_DISMOUNT = 20;     // seconds a dismount may take longer for it, "dismount all" in total
// The minute check (trim_when_quiet()):
const TRIM_QUIET = 180;          // seconds without reads or writes before it trims a volume
// Seconds for all volumes together, as the next check comes after a minute. The
// first one always gets half of it: a slow check takes up to about 75 seconds.
const TRIM_PER_CHECK = 45;
const TRIM_PER_CHECK_BTRFS = 600; // seconds for a Btrfs volume, which cannot be done in parts
// Seconds until it tries again after a fault or no progress. Longer than the
// longest idle lock (IDLE_MAX, 24 hours), or that would never get its turn.
const TRIM_LATER = 90000;
const TRIM_UNSEEN = 5;           // seconds; in a longer Btrfs trim somebody may have used the volume
const TRIM_BUSY = 3;             // tries in a row that freed nothing: volume in use, or a disk did not answer

/** How many bytes a trim has to free to be worth it, for a volume of this size. */
function trim_worth(int $size): int
{
    return max(TRIM_MIN, min(TRIM_ENOUGH, intdiv($size, 10)));
}

/**
 * Filesystems of this server's own disks, which PHP may ask directly. Whatever else
 * a file lies on may be another computer that is switched off, and PHP would wait
 * for that without an end.
 */
const LOCAL_FILESYSTEMS = ['xfs', 'btrfs', 'zfs', 'ext2', 'ext3', 'ext4', 'reiserfs', 'vfat', 'exfat', 'ntfs', 'ntfs3',
                           'fuseblk', 'hfsplus', 'fuse.shfs', 'tmpfs', 'ramfs', 'rootfs', 'overlay'];

/** Does this path lie on something that may not answer, such as a network drive? The path itself is not looked at. */
function may_not_answer(string $path): bool
{
    $mount = closest_mount($path, '/proc/mounts');
    return $mount !== null && !in_array($mount['type'], LOCAL_FILESYSTEMS, true);
}

/**
 * Run "stat" for a path on something that may not answer. Returns what it wrote, or
 * null. After one that did not answer in time it is not asked again for a minute, so
 * that one action waits only once.
 */
function stat_in_time(array $options, string $path): ?string
{
    static $silent = null;
    if ($silent !== null && microtime(true) - $silent < 60) {
        return null;
    }
    try {
        $result = run(array_merge([program('stat'), '-L'], $options, ['--', $path]), STAT_TIMEOUT);
    } catch (Fail $e) {
        $silent = microtime(true);
        return null;
    }
    return $result['code'] === 0 ? trim($result['out']) : null;
}

/**
 * The size of a volume file and what it really takes up on its disk (less if
 * it has holes), or null. Only a stat(), so the list can ask for it; a program
 * with a time limit where the file may be on another computer.
 */
function trim_file_size(?string $file): ?array
{
    if ($file === null) {
        return null;
    }
    if (may_not_answer($file)) {
        return preg_match('/\A([0-9]+) ([0-9]+)\z/', stat_in_time(['-c', '%s %b'], $file) ?? '', $m)
            ? ['size' => (int) $m[1], 'on_disk' => (int) $m[2] * 512] : null;
    }
    clearstatcache(true, $file);
    $stat = @stat($file);
    // st_blocks counts 512 bytes each, whatever the filesystem's block size is.
    return $stat === false ? null : ['size' => $stat['size'], 'on_disk' => $stat['blocks'] * 512];
}

/**
 * For a mounted volume: size of the file, what it takes on the disk and what a
 * trim could give back, in bytes. Everything the filesystem inside does not
 * call free counts as "stays". Null if it cannot be read.
 */
function trim_measure(array $live): ?array
{
    $point = $live['mounted_at'] ?? null;
    $sizes = trim_file_size($live['file'] ?? null);
    if ($point === null || $sizes === null) {
        return null;
    }
    // All free blocks: PHP's disk_free_space() leaves out what ext4 keeps back
    // for root, which a trim frees too.
    $result = run([program('stat'), '-f', '-c', '%S %f', $point], TOOL_TIMEOUT);
    if ($result['code'] !== 0 || !preg_match('/\A([0-9]+) ([0-9]+)\s*\z/', $result['out'], $m)) {
        return null;
    }
    $used = $sizes['size'] - (int) $m[1] * (int) $m[2];
    return $sizes + ['freeable' => max(0, $sizes['on_disk'] - $used)];
}

/**
 * What a path lies on, from the mount table alone: 'source' and 'type' of the closest
 * mount point, or null.
 */
function closest_mount(string $path, string $table): ?array
{
    $closest = '';
    $found = null;
    foreach (@file($table, FILE_IGNORE_NEW_LINES) ?: [] as $line) {
        $fields = explode(' ', $line);
        if (count($fields) < 3) {
            continue;
        }
        $point = rtrim(unescape_mount_field($fields[1]), '/') . '/';
        // Of several in the same place the last one is seen.
        if (strncmp($path, $point, strlen($point)) === 0 && strlen($point) >= strlen($closest)) {
            $closest = $point;
            $found = ['source' => unescape_mount_field($fields[0]), 'type' => $fields[2]];
        }
    }
    return $found;
}

/**
 * The ZFS pool that holds a file, or null if it lies on something else or that
 * cannot be told. Unraid makes a dataset of its own for many shares, mounted
 * inside the pool, so the closest mount point counts.
 */
function zpool_of(string $file, string $table = '/proc/mounts', ?int $seconds = null,
                  string|false $give_way = false): ?string
{
    if (preg_match('#\A/mnt/user0?(/.*)\z#s', $file, $m)) {
        $disk = disk_of($file, $seconds, $give_way);
        if ($disk === null) {
            return null;
        }
        $file = "/mnt/$disk" . $m[1];
    }
    $mount = closest_mount($file, $table);
    return ($mount['type'] ?? null) === 'zfs' ? explode('/', $mount['source'])[0] : null;
}

/**
 * ZFS counts what a file takes up only when the pool writes out. That is every 5
 * seconds, or as the owner has set it (zfs_txg_timeout), so no fixed wait is right.
 * "zpool sync" has it write out now. Returns true if the pool did, false if not
 * within $seconds or because $give_way() said so: then the numbers may be old.
 * Null: the file is not on ZFS, as far as can be told.
 */
function trim_count_now(array $live, int $seconds, string|false $give_way = false): ?bool
{
    $pool = zpool_of((string) $live['file'], '/proc/mounts', $seconds, $give_way);
    if ($pool === null) {
        return null;
    }
    try {
        return run([program('zpool'), 'sync', $pool], $seconds, give_way: $give_way)['code'] === 0;
    } catch (Fail $e) {
        return false;
    }
}

/** Everything remembered, as save_trim_state() wrote it: name => state. */
function trim_states(): array
{
    $data = json_decode((string) read_marker(TRIM_STATE_FILE), true);
    $states = [];
    foreach (is_array($data) ? $data : [] as $name => $entry) {
        // Cast to string: PHP turns all-digit JSON keys like "2026" into int (audit B1).
        $name = (string) $name;
        if (preg_match(NAME_PATTERN, $name) && is_array($entry) && is_string($entry['dm'] ?? null)
            && is_int($entry['next'] ?? null) && is_int($entry['left'] ?? null)
            && is_int($entry['freed'] ?? null)) {
            $states[$name] = [
                'dm' => $entry['dm'],
                'next' => $entry['next'],       // where the next slice starts
                'left' => $entry['left'],       // what the last complete pass could not free
                'at' => is_int($entry['at'] ?? null) ? $entry['at'] : null,   // when it ended
                'freed' => $entry['freed'],     // what it freed
                // what the pass now under way has freed, if it was interrupted
                'so_far' => is_int($entry['so_far'] ?? null) ? $entry['so_far'] : 0,
                'worked' => !empty($entry['worked']),   // a trim has freed something on this device
                'why' => is_string($entry['why'] ?? null) ? $entry['why'] : null,
                'low' => !empty($entry['low']), // the disk is running full
                'told' => is_int($entry['told'] ?? null) ? $entry['told'] : null,   // when that was last notified
                // until when the minute check leaves it alone, after a trim that did not work
                'later' => is_int($entry['later'] ?? null) ? $entry['later'] : null,
                // its tries in a row that freed nothing (see TRIM_BUSY)
                'busy' => is_int($entry['busy'] ?? null) ? $entry['busy'] : 0,
            ];
        }
    }
    return $states;
}

/**
 * What is remembered about one volume. It belongs to the unlocked device it
 * was seen on: with a different one, start afresh.
 */
function trim_state(string $name, string $dm): array
{
    $state = trim_states()[$name] ?? null;
    if ($state !== null && $state['dm'] === $dm) {
        return $state;
    }
    return ['dm' => $dm, 'next' => 0, 'left' => 0, 'at' => null, 'freed' => 0, 'so_far' => 0,
            'worked' => false, 'why' => null, 'low' => false, 'told' => null, 'later' => null,
            'busy' => 0];
}

function save_trim_state(string $name, array $state): void
{
    $states = trim_states();
    $states[$name] = $state;
    write_marker(TRIM_STATE_FILE, json_encode($states));
}

function clear_trim_state(string $name): void
{
    $states = trim_states();
    if (!isset($states[$name])) {
        return;
    }
    unset($states[$name]);
    if ($states === []) {
        @unlink(TRIM_STATE_FILE);
    } else {
        write_marker(TRIM_STATE_FILE, json_encode($states));
    }
}

/** How much one trim request to this device may cover; "0": it takes none. */
function trim_discard_limit(string $device): string
{
    return trim((string) @file_get_contents("/sys/block/$device/queue/discard_max_bytes"));
}

/**
 * Make an unlocked device take no trims at all, from nobody: somebody's own
 * "fstrim -a" must not reach a filesystem that this plugin does not trim either.
 * The kernel does not let this be undone, so it holds until the volume is locked.
 * Returns whether the device takes none now.
 */
function trim_shut_off(string $device): bool
{
    @file_put_contents("/sys/block/$device/queue/discard_max_bytes", '0');
    return trim_discard_limit($device) === '0';
}

/**
 * Why a mounted volume cannot be trimmed now, or null. $volume is its saved
 * entry, $live its entry from live_volumes(). The list asks this, too, so no
 * other volume file is looked at here: trim_pass() does that, before every trim.
 */
function trim_obstacle(array $volume, array $live): ?string
{
    if (empty($volume['trim'])) {
        return 'off';
    }
    if ($live['read_only'] ?? $volume['read_only']) {
        return 'read_only';
    }
    if (!in_array($live['filesystem'], TRIM_FILESYSTEMS, true)) {
        return 'filesystem';
    }
    // Its file may hold a hidden volume, or that could not be found out when it
    // was mounted.
    $why = trim_state($volume['name'], $live['dm'])['why'];
    if ($why === 'hidden' || $why === 'no_answer') {
        return $why;
    }
    // Another volume file was chosen since it was mounted. The setting is about
    // that one; the open one may hold a hidden volume that is saved by now.
    if (shown_file($volume, $live) !== $volume['file']) {
        return 'next_mount';
    }
    // The unlocked device takes no discards: either it was unlocked without
    // them (TRIM switched on since) or what is under it takes none itself.
    if (trim_discard_limit($live['dm']) === '0') {
        $loop = loop_below($live['dm']);
        return $loop !== null && trim_discard_limit($loop) === '0' ? 'disk' : 'next_mount';
    }
    if ($why === 'disk') {
        return 'disk';
    }
    // A trim would slow a parity check down, but only for a file on the array.
    // Where the file lies is asked for only then.
    if (parity_running()) {
        $disk = disk_of((string) $live['file']);
        if ($disk === null || preg_match('/\Adisk[0-9]+\z/', $disk)) {
            return 'parity';
        }
    }
    return null;
}

/**
 * Nothing is in the way and there is enough to free. $locking: it is being locked;
 * without it, this is about a quiet moment. $until: when the time for it is over
 * (as microtime(true)).
 */
function trim_due(array $volume, array $live, bool $locking = false, ?float $until = null): bool
{
    if (trim_obstacle($volume, $live) !== null) {
        return false;
    }
    $state = trim_state($volume['name'], $live['dm']);
    if (!$locking && $state['later'] !== null) {
        $wait = $state['later'] - time();
        // More than the whole time: the clock was set back since.
        if ($wait > 0 && $wait <= TRIM_LATER) {
            return false;
        }
    }
    if ($locking) {
        // What was written and deleted a moment ago. In a quiet moment that is
        // long past, and the next check comes in a minute.
        trim_count_now($live, min(TRIM_COUNTS_LATE, trim_time($until)), 'stop_requested');
    }
    $measured = trim_measure($live);
    // What the last complete pass could not free would not be freed now either.
    return $measured !== null && $measured['freeable'] - $state['left'] >= trim_worth($measured['size']);
}

/** trim_due() for the minute check, where a fault with TRIM must not end the idle lock. */
function trim_due_now(array $volume, array $live): bool
{
    try {
        return trim_due($volume, $live);
    } catch (Throwable $e) {
        return false;
    }
}

/** Is a parity check, rebuild or clear running? Unraid's md driver says so. */
function parity_running(string $mdstat = '/proc/mdstat'): bool
{
    // mdResync is 0 when nothing runs, else the size being gone through.
    return preg_match('/^mdResync=[1-9]/m', (string) @file_get_contents($mdstat)) === 1;
}

/** The disk or pool a file lies on ('disk8', 'cache'), or null if unknown, also after $seconds or $give_way(). */
function disk_of(string $file, ?int $seconds = null, string|false $give_way = false): ?string
{
    if (preg_match('#\A/mnt/user0?/#', $file)) {
        // A share spans several disks; Unraid's filesystem says which one.
        try {
            $result = run([program('getfattr'), '--absolute-names', '--only-values', '-n', 'system.LOCATION', $file],
                          $seconds ?? TOOL_TIMEOUT, give_way: $give_way);
        } catch (Fail $e) {
            return null;
        }
        $disk = trim($result['out']);
        return $result['code'] === 0 && preg_match('/\A[A-Za-z0-9_.-]+\z/', $disk) ? $disk : null;
    }
    return preg_match('#\A/mnt/([^/]+)/#', $file, $m) ? $m[1] : null;
}

/**
 * Should somebody be warned that the disk of a volume file is running full? Yes,
 * while less than 5 % or 5 GB is free there (whichever is more) and the file
 * could still grow by more than that.
 */
function trim_low_disk(int $free, int $total, int $may_grow): bool
{
    return $free < max(5000000000, intdiv($total, 20)) && $may_grow > $free;
}

/**
 * Is the disk of a mounted volume running full? 'low' as trim_low_disk() says,
 * 'free' and 'grow' in bytes, and 'disk', its name if known. Null: cannot tell.
 */
function low_disk_now(array $live): ?array
{
    $sizes = trim_file_size($live['file'] ?? null);
    if ($sizes === null) {
        return null;
    }
    $found = ['low' => false, 'free' => 0, 'grow' => $sizes['size'] - $sizes['on_disk'], 'disk' => null];
    // A file that has nearly its full size, or is mounted read-only, does not grow.
    if ($found['grow'] < TRIM_MIN || !empty($live['read_only'])) {
        return $found;
    }
    $dir = dirname($live['file']);
    // The free space of a share is that of all its disks together.
    if (strncmp($dir . '/', '/mnt/user', 9) === 0) {
        $found['disk'] = disk_of($live['file'], LOOK_QUIET);
        if ($found['disk'] === null || !is_dir('/mnt/' . $found['disk'])) {
            return null;
        }
        $dir = '/mnt/' . $found['disk'];
    } elseif (!preg_match('#\A/mnt/(disks|remotes|addons|rootshare)/#', $live['file'])) {
        $found['disk'] = disk_of($live['file']);   // by its path: a disk or a pool
    }
    if (may_not_answer($live['file'])) {
        [$free, $total] = preg_match('/\A([0-9]+) ([0-9]+) ([0-9]+)\z/', stat_in_time(['-f', '-c', '%a %b %S'], $dir) ?? '', $m)
            ? [(int) $m[1] * (int) $m[3], (int) $m[2] * (int) $m[3]] : [false, false];
    } else {
        $free = @disk_free_space($dir);
        $total = @disk_total_space($dir);
    }
    if ($free === false || $total === false) {
        return null;
    }
    $found['free'] = (int) $free;
    $found['low'] = trim_low_disk((int) $free, (int) $total, $found['grow']);
    return $found;
}

/**
 * For the minute check: remember for the page which mounted volumes are on a disk
 * that is running full, and tell Unraid when that begins, as what is written to
 * them then can be lost. With or without TRIM. The lock is only held for the
 * moment of writing it down: asking for the disk and notifying can take seconds.
 */
function note_low_disks(array $volumes, array $live): void
{
    $changed = [];
    foreach ($volumes as $name => $volume) {
        $name = (string) $name;
        if (($live[$name]['mounted_at'] ?? null) === null || $live[$name]['dm'] === null) {
            continue;
        }
        $found = low_disk_now($live[$name]);
        if ($found !== null && $found['low'] !== trim_state($name, $live[$name]['dm'])['low']) {
            $changed[$name] = $found;
        }
    }
    if ($changed === []) {
        return;
    }
    $lock = take_lock(false);
    $now = live_volumes();
    $tell = [];
    foreach ($changed as $name => $found) {
        $name = (string) $name;
        if (($now[$name]['dm'] ?? null) !== $live[$name]['dm']) {
            continue;   // locked meanwhile
        }
        $state = trim_state($name, $live[$name]['dm']);
        // At most once a day, or it would come again and again at the limit.
        if ($found['low'] && ($state['told'] === null || abs(time() - $state['told']) >= 86400)) {
            $state['told'] = time();
            $tell[$name] = $found;
        }
        save_trim_state($name, ['low' => $found['low']] + $state);
    }
    fclose($lock);
    foreach ($tell as $name => $found) {
        log_event("The disk of \"$name\" is nearly full (" . format_size($found['free']) . ' free'
            . ($found['disk'] === null ? '' : ' on ' . $found['disk']) . '), and the volume can still grow by '
            . format_size($found['grow']) . '. If the disk fills up, what is written to the volume can be lost. '
            . 'Make room on that disk.', true);
    }
}

/**
 * The fields of the list about the size of the volume file and TRIM. It is asked
 * for every few seconds: a program is started only for a mounted volume with TRIM on. $volume is the saved entry
 * (null if not saved), $live the entry from live_volumes() (null if locked).
 */
function trim_view(?array $volume, ?array $live): array
{
    $view = [
        'on_disk_bytes' => null,
        'freeable_bytes' => null,
        'can_grow_bytes' => null,
        'trim_last' => null,
        'low_disk' => false,
        'trim_state' => 'off',
        'trim_percent' => null,
    ];
    $mounted = ($live['mounted_at'] ?? null) !== null;
    $sizes = $mounted ? trim_file_size($live['file']) : null;
    if ($sizes !== null) {
        $view['on_disk_bytes'] = $sizes['on_disk'];
        $view['can_grow_bytes'] = max(0, $sizes['size'] - $sizes['on_disk']);
    }
    if ($volume !== null && $mounted) {
        $state = trim_state($volume['name'], $live['dm']);
        $view['low_disk'] = $state['low'];
    }
    if (empty($volume['trim'])) {
        return $view;
    }
    if (!$mounted) {
        $view['trim_state'] = $volume['read_only'] ? 'read_only' : 'on';
        return $view;
    }
    $measured = trim_measure($live);
    if ($measured !== null) {
        // Never promise what the last complete pass could not free.
        $view['freeable_bytes'] = max(0, $measured['freeable'] - $state['left']);
    }
    if ($state['at'] !== null) {
        $view['trim_last'] = ['at' => $state['at'], 'freed' => $state['freed']];
    }
    $running = trim_running();
    if ($running !== null && $running['name'] === $volume['name']) {
        $view['trim_state'] = 'working';
        $view['trim_percent'] = $running['percent'];
    } else {
        $view['trim_state'] = trim_obstacle($volume, $live) ?? 'on';
    }
    return $view;
}

/** The trim running now, as TRIM_FILE says, or null if there is none. */
function trim_running(): ?array
{
    $data = json_decode((string) read_marker(TRIM_FILE), true);
    // An engine that was killed leaves the file behind. Its process number may
    // belong to another program by now, so when that one began counts too.
    if (!is_array($data) || !is_string($data['name'] ?? null) || !is_int($data['pid'] ?? null)
        || !is_string($data['start'] ?? null) || process_start((string) $data['pid']) !== $data['start']) {
        return null;
    }
    return [
        'name' => $data['name'],
        'pid' => $data['pid'],
        'alone' => !empty($data['alone']),
        'percent' => is_int($data['percent'] ?? null) ? $data['percent'] : null,
    ];
}

/** Has an action asked a trim for the lock, and is that action still there? */
function trim_waited_for(): bool
{
    $asked = explode(' ', trim((string) read_marker(YIELD_FILE)));
    return count($asked) === 2 && ctype_digit($asked[0]) && process_start($asked[0]) === $asked[1];
}

/** Should a running trim let others go first: a stop, or an action that waits for the lock? */
function trim_asked_to_stop(): bool
{
    return stop_requested() || read_marker(YIELD_FILE) !== null;
}

/**
 * Free the unused space of a mounted volume. The caller holds the lock and has
 * asked trim_obstacle(). Goes on where an interrupted trim stopped. The file
 * system is checked here once more, as a mistake there would cost data.
 *
 * $until: when to be done (as microtime(true)), or null for no limit. If the
 * disk may count late, up to TRIM_COUNTS_LATE seconds come on top.
 * $alone: no other work goes on under the same lock (false in a dismount).
 * $quiet: stop as soon as somebody uses the volume, and do not begin if somebody
 * just did. Then gave_way is also true if that is only seen when the work is
 * done. Short use inside one slice stays unseen: fstrim reads, too.
 * Returns freed (bytes), done (got to the end, or nothing to free), gave_way
 * (stopped for somebody else), clear (false: freed may be too low), counted
 * (false: that is because its ZFS pool did not write out in time) and io (what
 * io_count() said when the volume was last looked at). Running out of time is
 * not an error. A stop signal ends the trim, not the engine: the
 * caller asks stop_requested().
 */
function trim_volume(string $name, array $live, ?float $until, bool $alone, bool $quiet = false): array
{
    if (!in_array($live['filesystem'], TRIM_FILESYSTEMS, true)) {
        throw new Fail(trim_refusal($name, 'filesystem', $live['filesystem']), CODE_REFUSED);
    }
    $mark = ['name' => $name, 'pid' => getmypid(), 'start' => process_start((string) getmypid()),
             'alone' => $alone, 'percent' => null];
    $signals = defer_signals();   // or a signal would leave TRIM_FILE and fstrim behind
    try {
        // An old request, whose action is long over. Before the mark: only who
        // sees that asks, so no request to this trim is lost.
        @unlink(YIELD_FILE);
        if (!write_marker(TRIM_FILE, json_encode($mark))) {
            // Nobody could see that a trim runs, or ask it to stop.
            throw new Fail('Could not create ' . TRIM_FILE . '.', CODE_USAGE);
        }
        return trim_pass($name, $live, $until, $quiet, $mark);
    } finally {
        @unlink(TRIM_FILE);
        restore_signals($signals);
    }
}

/** The body of trim_volume(); $mark is what stands in TRIM_FILE. */
function trim_pass(string $name, array $live, ?float $until, bool $quiet, array $mark): array
{
    // Now, not only when it was mounted or saved. Without an answer in time
    // there is no trim either.
    $seconds = min($quiet ? LOOK_QUIET : LOOK_TIMEOUT, $until === null ? LOOK_TIMEOUT : max(0, $until - microtime(true)));
    $twin = hidden_twin($name, (string) $live['file'], load_config(), live_volumes(),
                        file_looker($seconds, 'trim_asked_to_stop'));
    if (trim_asked_to_stop()) {
        return ['freed' => 0, 'done' => false, 'gave_way' => true, 'clear' => true, 'counted' => true, 'io' => io_count($live['dm'])];
    }
    if ($twin !== null) {
        throw trim_hidden_fail($name, $twin);
    }
    // Write out what waits in memory, so that space deleted a moment ago counts
    // as free. With much of it this can take long and cannot be cut short.
    $moved = trim_moved($live['dm']);
    run([program('sync'), '-f', $live['mounted_at']], trim_time($until), give_way: 'trim_asked_to_stop');
    if ($quiet && trim_moved($live['dm']) !== $moved) {
        // Something did wait, so the volume was used a moment ago.
        return ['freed' => 0, 'done' => false, 'gave_way' => true, 'clear' => true, 'counted' => true, 'io' => io_count($live['dm'])];
    }
    if (trim_asked_to_stop()) {
        return ['freed' => 0, 'done' => false, 'gave_way' => true, 'clear' => true, 'counted' => true, 'io' => io_count($live['dm'])];
    }
    // Or "before" would lack what was written a moment ago.
    $counted = trim_count_now($live, trim_time($until), 'trim_asked_to_stop');
    $before = trim_measure_or_fail($name, $live);
    $size = $before['size'];
    $state = trim_state($name, $live['dm']);
    if ($counted !== false && $before['freeable'] - $state['left'] < TRIM_NOTICEABLE) {
        if ($state['next'] > 0 || $state['so_far'] > 0) {
            trim_pass_ended($name, $state, $before['freeable'], $size);   // nothing left to go on for
        }
        return ['freed' => 0, 'done' => true, 'gave_way' => trim_asked_to_stop(), 'clear' => true,
                'counted' => true, 'io' => io_count($live['dm'])];
    }
    // Btrfs counts in addresses of its own, not in places on the volume.
    $sliced = $live['filesystem'] !== 'btrfs';
    $next = $sliced && $state['next'] < $size ? $state['next'] : 0;
    $whole = $next === 0;
    $slice = TRIM_SLICE;
    $done = false;
    $gave_way = false;
    $fault = null;

    while (!$done) {
        if (trim_asked_to_stop()) {
            $gave_way = true;
            break;
        }
        if ($until !== null && $until - microtime(true) < 1) {
            break;
        }
        if ($sliced) {
            $mark['percent'] = intdiv($next * 100, $size);
            write_marker(TRIM_FILE, json_encode($mark));
        }
        $length = min($slice, $size - $next);
        $began = microtime(true);
        $result = fstrim($live['mounted_at'], $until, $sliced ? ['--offset', (string) $next, '--length', (string) $length] : []);
        $took = microtime(true) - $began;
        if ($result['gave_way'] || $result['timed_out'] || ($result['code'] !== 0 && trim_asked_to_stop())) {
            // Cut short, so $next stays where it is. The last case: the signal
            // that asks this program to stop has ended fstrim directly.
            $gave_way = !$result['timed_out'];
            break;
        }
        if ($result['code'] !== 0) {
            if (strpos($result['err'], 'not supported') !== false) {
                $state['why'] = 'disk';
                break;
            }
            // The filesystem may be smaller than the volume: a slice that
            // begins past its end is refused with this.
            if ($next === 0 || strpos($result['err'], 'Invalid argument') === false) {
                $fault = new Fail("Freeing the space of \"$name\" failed.\n" . trim($result['err']), CODE_USAGE);
                break;
            }
            $done = true;
        } else {
            $next += $length;
            $done = !$sliced || $next >= $size;
        }
        if ($done) {
            break;
        }
        $state['next'] = $next;
        save_trim_state($name, $state);
        if ($took < TRIM_FAST) {
            $slice = min(TRIM_SLICE_MAX, $slice * 2);
        } elseif ($took > TRIM_SLOW) {
            $slice = max(TRIM_SLICE_MIN, intdiv($slice, 2));
        }
        if ($quiet && trim_in_use($live['dm'])) {
            $gave_way = true;
            break;
        }
    }

    // Also after the last slice, and after one that was cut short.
    if ($quiet && !$gave_way) {
        $gave_way = trim_in_use($live['dm']);
    }
    $io = io_count($live['dm']);

    if ($counted) {
        // Also after giving way, as what was freed is remembered. Then only
        // briefly, because somebody waits. Not if the pool did not write out
        // before: it would only be waited for once more, and nothing be known.
        $seconds = $gave_way ? 2 : ($mark['alone'] ? max(TRIM_COUNTS_LATE, trim_time($until)) : trim_time($until));
        $counted = trim_count_now($live, $seconds, $gave_way ? false : 'trim_asked_to_stop') === true;
        $gave_way = $gave_way || (!$counted && trim_asked_to_stop());
    }

    // Only the fall of what the file takes up on the disk says what was freed.
    // What could be freed also falls when somebody writes to the volume.
    $freed = fn(array $now) => max(0, $before['on_disk'] - $now['on_disk']);
    $after = $fault === null ? trim_measure_or_fail($name, $live) : (trim_measure($live) ?? $before);
    $clear = $counted !== false;
    if ($done && $freed($after) < TRIM_NOTICEABLE) {
        // The disk may count late: look again before anything is concluded from
        // it. Not in a dismount, which forgets it all anyway.
        if ($mark['alone'] && $counted === null) {
            for ($end = microtime(true) + TRIM_COUNTS_LATE; microtime(true) < $end && !$gave_way; usleep(200000)) {
                $gave_way = trim_asked_to_stop() || ($quiet && io_count($live['dm']) !== $io);
            }
            $after = trim_measure_or_fail($name, $live);
        }
        // Nothing freed, but less to free: somebody wrote. Then the file may
        // have shrunk and grown again, so nothing is known.
        $clear = $clear && $mark['alone'] && !$gave_way
            && ($freed($after) >= TRIM_NOTICEABLE || $before['freeable'] - $after['freeable'] < TRIM_NOTICEABLE);
    }

    $state['so_far'] += $freed($after);
    $state['worked'] = $state['worked'] || $freed($after) >= TRIM_NOTICEABLE;
    if ($done && $clear) {
        // The disk gives nothing back? Only a pass from start to end can say so,
        // as the first slices may simply be full. And a disk that has given
        // something back can do it: then this is a rest that cannot be freed.
        if ($whole && !$state['worked'] && $before['freeable'] - $state['left'] >= trim_worth($size)) {
            $state['why'] = 'disk';
        }
        // Still much to free although the pass freed something: files were
        // probably deleted behind it. Then have another pass. It ends, as a
        // pass that frees nothing remembers what is left.
        $again = $after['freeable'] >= trim_worth($size) && $state['so_far'] >= TRIM_NOTICEABLE;
        trim_pass_ended($name, $state, $again ? 0 : $after['freeable'], $size);
    } else {
        if ($done) {
            $state['next'] = 0;   // the pass is over, but what it freed is not known
        }
        save_trim_state($name, $state);
    }
    if ($fault !== null) {
        $fault->details = ['io' => $io, 'gave_way' => $gave_way];   // for trim_when_quiet()
        throw $fault;
    }
    return ['freed' => $freed($after), 'done' => $done, 'gave_way' => $gave_way, 'clear' => $clear,
            'counted' => $counted !== false, 'io' => $io];
}

/**
 * A pass is over: remember its result, all its parts together, and log it if
 * it was worth it. $left: what the next one need not try to free. One that
 * freed nothing does not replace the result of an earlier one that did. And
 * whatever kept the minute check from trying again is over.
 */
function trim_pass_ended(string $name, array $state, int $left, int $size): void
{
    $freed = $state['so_far'];
    $result = $freed < TRIM_NOTICEABLE && $state['freed'] > $freed ? [] : ['at' => time(), 'freed' => $freed];
    save_trim_state($name, $result + ['next' => 0, 'left' => $left, 'so_far' => 0, 'later' => null, 'busy' => 0]
        + $state);
    if ($freed >= trim_worth($size)) {
        trim_log($name, $freed);
    }
}

/** One call of fstrim, for a part of the volume or all of it. Returns what run() does. */
function fstrim(string $point, ?float $until, array $range): array
{
    // In English, as its messages are looked at.
    $command = array_merge([program('env'), 'LC_ALL=C', program('fstrim')], $range, [$point]);
    return run($command, trim_time($until), give_way: 'trim_asked_to_stop');
}

/**
 * Free the space of volumes that nobody is using, for the minute check. The
 * caller holds the lock and has called defer_signals().
 *
 * $due: name => live (its entry from live_volumes()) and lock (its idle lock
 * only waits for this), each with trim_due().
 * $idle: the idle state. After a trim that nobody interrupted, its own reads are
 * taken off there, so they do not count as use. After any other the next check
 * finds the volume used, and its time starts anew. So it does after a long trim
 * of Btrfs: that is one call, during which no use is seen.
 * Returns the names of those with space freed. Whatever goes wrong with one
 * volume, nothing is thrown: the idle lock must go on.
 */
function trim_when_quiet(array $due, array &$idle): array
{
    // First those that are to be locked. Btrfs last: it takes long.
    $turn = fn(array $entry) => $entry['live']['filesystem'] === 'btrfs' ? 2 : ($entry['lock'] ? 0 : 1);
    uasort($due, fn($one, $two) => $turn($one) <=> $turn($two));
    $until = 0;
    $tried = false;
    $trimmed = [];
    foreach ($due as $name => $entry) {
        $name = (string) $name;
        $live = $entry['live'];
        if (stop_requested() || trim_waited_for() || !array_started()) {
            break;
        }
        if (io_count($live['dm']) !== $idle[$name]['io']) {
            continue;   // used since this check looked; the next one will see it
        }
        if ($live['filesystem'] === 'btrfs') {
            if ($tried) {
                break;   // on its own, in a later check
            }
            $until = microtime(true) + TRIM_PER_CHECK_BTRFS;
        } elseif (!$tried) {
            // At least half of the time, however slow this check is: a volume to
            // be locked waits for its trim, and must not do so for ever.
            $until = max($GLOBALS['vcm_t0'] + TRIM_PER_CHECK, microtime(true) + TRIM_PER_CHECK / 2);
        } elseif ($until - microtime(true) < TRIM_PER_CHECK / 2) {
            break;   // too little time to conclude anything if it does not get on
        }
        $tried = true;
        $next = trim_state($name, $live['dm'])['next'];
        $began = microtime(true);
        $silent = false;   // a disk did not answer; by the next check it may be awake
        try {
            $result = trim_volume($name, $live, $until, true, true);
        } catch (Throwable $e) {
            $result = null;
            $details = $e instanceof Fail ? $e->details : [];
            $silent = ($details['reason'] ?? null) === 'no_answer';
        }
        $took = microtime(true) - $began;
        $state = trim_state($name, $live['dm']);
        if ($result === null) {
            // What the trim itself has read is no use. If it does not say, as it
            // did not even begin, all reads and writes meanwhile are somebody's.
            $io = $details['io'] ?? $idle[$name]['io'];
            $undisturbed = empty($details['gave_way']) && io_count($live['dm']) === $io && !trim_in_use($live['dm']);
            $failed = !$silent;
            $busy = $silent ? $state['busy'] + 1 : 0;
        } else {
            $undisturbed = !$result['gave_way'] && ($result['clear'] || !$result['counted']);
            $io = $result['io'];
            $nothing = $result['freed'] < TRIM_NOTICEABLE;
            // Not if the disk cannot do it at all: that is remembered for good. If
            // its pool does not write out, nothing tells whether anything was freed.
            $failed = $undisturbed && $nothing && $state['why'] !== 'disk'
                && ($result['done'] ? !$result['counted'] : $state['next'] === $next);
            // A filesystem that reads or writes by itself after every trim would
            // otherwise put off the idle lock for ever.
            $busy = $result['gave_way'] && $nothing && !trim_asked_to_stop() ? $state['busy'] + 1 : 0;
            if (!$nothing) {
                $trimmed[] = $name;
            }
        }
        if ($failed || $busy >= TRIM_BUSY) {
            save_trim_state($name, ['later' => time() + TRIM_LATER, 'busy' => 0] + $state);
            $hours = intdiv(TRIM_LATER, 3600);
            log_event($failed
                ? "freeing the space of \"$name\" did not work and is not tried again for $hours hours; "
                    . 'vcmount trim shows the reason'
                : ($silent ? "the space of \"$name\" was not freed: at the last of " . TRIM_BUSY . ' tries a disk did not answer '
                    . "in time; the next one is in $hours hours"
                : "the space of \"$name\" was not freed: in use at each of " . TRIM_BUSY
                    . " tries; the next one is in $hours hours"));
        } elseif ($busy !== $state['busy']) {
            save_trim_state($name, ['busy' => $busy] + $state);
        }
        if (!$undisturbed) {
            break;
        }
        $idle[$name]['io'] = $io ?? $idle[$name]['io'];
        if ($live['filesystem'] === 'btrfs' && $took > TRIM_UNSEEN) {
            $idle[$name]['since'] = time();
        }
    }
    return $trimmed;
}

/**
 * Free the space of a volume that is being dismounted: its share is closed and
 * its dependents have stopped. Whatever goes wrong here, the dismount goes on,
 * so nothing is thrown.
 *
 * A stop signal that comes meanwhile ends only the trim, and the dismount goes
 * on as if there had been none. But a caller that has called defer_signals()
 * itself ("dismount all") still finds it in $GLOBALS['vcm_stop'].
 *
 * $share_closed: Samba was just told to let go of it.
 * $seconds: how long it may take; what it took is taken off.
 */
function trim_at_dismount(array $volume, array $live, bool $share_closed, float &$seconds): void
{
    $name = $volume['name'];
    $began = microtime(true);
    $stopped_before = $GLOBALS['vcm_stop'];
    $signals = defer_signals();
    try {
        // Not trim_asked_to_stop(): the request there may be the one with which
        // this dismount has just ended another trim.
        if ($seconds >= 1 && !stop_requested() && array_started() && trim_due($volume, $live, true, $began + $seconds)
            && !trim_held($live, $share_closed)) {
            // Somebody else waits for the lock: no trim of the next volume either.
            if (trim_volume($name, $live, $began + $seconds, false)['gave_way']) {
                $seconds = 0;
            }
        }
    } catch (Throwable $e) {
        // Not its message, which may contain the mount point.
        log_event("the space of \"$name\" could not be freed while dismounting"
            . ($e instanceof Fail && ($e->details['reason'] ?? null) === 'no_answer' ? ': a disk did not answer in time' : ''));
    } finally {
        $seconds = max(0, $seconds - (microtime(true) - $began));
        restore_signals($signals);
        if (!is_callable($signals[SIGTERM])) {
            // Nobody else looks for it, but stop_requested() would go on saying
            // yes: a volume in use would not get its share and dependents back.
            $GLOBALS['vcm_stop'] = $stopped_before;
        }
    }
}

/**
 * Does a program have a file open in a volume that is being dismounted, or stand
 * in it? Then it will most likely stay mounted: say so at once instead of after
 * a trim. One inside a container is only seen if it has the volume under the same
 * path. Merely having it mounted does not count: containers that see all of /mnt
 * (file managers, backup tools) do so all the time, and it would rule out the
 * trim for good. Takes a second or two on a busy server, so
 * ask only when a trim is due.
 */
function trim_held(array $live, bool $share_closed): bool
{
    foreach (holders($live['mounted_at']) as $holder) {
        // Samba needs a moment to leave a share that was just closed, and the
        // dismount gives it that.
        $comm = trim((string) @file_get_contents('/proc/' . $holder['pid'] . '/comm'));
        if ($share_closed && strncmp($comm, 'smbd', 4) === 0 && !open_file_below($holder['pid'], $live['mounted_at'])) {
            continue;
        }
        // One that has ended since holders() saw it has no name any more.
        if (is_dir('/proc/' . $holder['pid'])) {
            return true;
        }
    }
    return false;
}

/**
 * A volume has been locked: forget what is remembered about it. $live is its
 * last entry from live_volumes(). What an interrupted pass has freed is logged
 * now, as no later one will do it; not without $log (a volume that is not saved).
 */
function trim_volume_ended(string $name, ?array $live, bool $log): void
{
    $freed = ($live['dm'] ?? null) === null ? 0 : trim_state($name, $live['dm'])['so_far'];
    if ($log && $freed > 0) {
        $sizes = trim_file_size($live['file']);
        if ($sizes !== null && $freed >= trim_worth($sizes['size'])) {
            trim_log($name, $freed);
        }
    }
    clear_trim_state($name);
}

function trim_log(string $name, int $freed): void
{
    log_event('freed ' . format_size($freed) . " of \"$name\"");
}

/** Seconds one program may take, so that it is also ended before $until. */
function trim_time(?float $until): int
{
    return $until === null ? TRIM_CALL_TIMEOUT : max(1, (int) floor($until - microtime(true) - KILL_GRACE));
}

/**
 * How much was read from and written to a device (sectors, fields 3 and 7 of its
 * stat). For a look around a sync, which io_count() counts as a write even if
 * there was nothing to write.
 */
function trim_moved(string $dm): string
{
    $fields = preg_split('/\s+/', trim((string) @file_get_contents("/sys/block/$dm/stat")));
    return ($fields[2] ?? '') . ' ' . ($fields[6] ?? '');
}

/** Does somebody read or write right now? Our own slice is over by then. */
function trim_in_use(string $dm): bool
{
    $before = io_count($dm);
    usleep(200000);
    return io_count($dm) !== $before;
}

function trim_measure_or_fail(string $name, array $live): array
{
    $measured = trim_measure($live);
    if ($measured === null) {
        throw new Fail("Could not find out how much space \"$name\" takes up on the disk.", CODE_USAGE);
    }
    return $measured;
}

/** Why "vcmount trim" is refused, in plain words. */
function trim_refusal(string $name, string $obstacle, ?string $filesystem): string
{
    switch ($obstacle) {
        case 'off':
            return "Giving free space back to the disk (TRIM) is not switched on for \"$name\".";
        case 'read_only':
            return "\"$name\" is mounted read-only, so its space cannot be freed.";
        case 'filesystem':
            return "Not possible with the file system of \"$name\" ($filesystem).";
        case 'next_mount':
            return "TRIM was switched on, or another volume file chosen, after \"$name\" was mounted. "
                . 'It works from the next mount on.';
        case 'hidden':
            return "The file of \"$name\" may hold a hidden volume that another volume opens. TRIM would destroy it, "
                . 'so it was not allowed when the volume was mounted.';
        case 'no_answer':
            return "\"$name\" was mounted without TRIM: a disk or network folder did not answer in time, so it could "
                . 'not be checked whether another volume opens a hidden volume in its file. Dismount it and mount it '
                . 'again: a disk that was asleep is awake then.';
        case 'disk':
            return "The disk that holds the file of \"$name\" cannot give space back.";
        case 'parity':
            return 'A parity check is running. Try again when it has finished.';
    }
    return "The space of \"$name\" cannot be freed now ($obstacle).";
}

/** The refusal of a trim because of hidden_twin(). */
function trim_hidden_fail(string $name, array $twin): Fail
{
    $why = trim_and_hidden($name, $twin['name'], $twin['how']);
    $fail = new Fail($why->getMessage(), CODE_REFUSED);
    $fail->details = $why->details ?: ['reason' => 'hidden'];
    return $fail;
}

/** Print an answer of "vcmount trim"; $more goes into the JSON only. */
function trim_answer(bool $json, string $message, array $more = []): int
{
    echo $json ? json_encode(['ok' => true, 'code' => CODE_OK, 'message' => $message] + $more, JSON_UNESCAPED_SLASHES)
               : $message, "\n";
    return CODE_OK;
}

/**
 * Free the unused space of one volume now, also a little of it and also while
 * the volume is in use. With --start: check everything, then do it in the
 * background, so that the page need not wait.
 */
function command_trim(array $args, array $options, bool $json): int
{
    if (count($args) !== 1) {
        throw new Fail('Usage: vcmount trim <name> [--start]', CODE_USAGE);
    }
    $name = $args[0];
    if (!preg_match(NAME_PATTERN, $name)) {
        throw new Fail('That is not a valid volume name.', CODE_USAGE);
    }
    // Before the lock, which the running trim holds. No trim interrupts another,
    // so for a different volume the answer is "still running" (6).
    if ((trim_running()['name'] ?? null) === $name) {
        return trim_answer($json, "Space on \"$name\" is already being freed.");
    }
    $lock = take_lock(false);
    $volume = load_config()[$name] ?? null;
    if ($volume === null) {
        throw new Fail("There is no saved volume named \"$name\".", CODE_USAGE);
    }
    $live = live_volumes()[$name] ?? null;
    if (($live['mounted_at'] ?? null) === null) {
        $fail = new Fail("\"$name\" is not mounted. Its space can only be freed while it is.", CODE_REFUSED);
        $fail->details = ['reason' => 'locked'];
        throw $fail;
    }
    $obstacle = trim_obstacle($volume, $live);
    if ($obstacle !== null) {
        $fail = new Fail(trim_refusal($name, $obstacle, $live['filesystem']), CODE_REFUSED);
        $fail->details = ['reason' => $obstacle];
        throw $fail;
    }
    $nothing = "There is nothing worth freeing on \"$name\".";

    if ($options['start']) {
        // Measured without writing out first, which can take long.
        $freeable = trim_measure_or_fail($name, $live)['freeable'] - trim_state($name, $live['dm'])['left'];
        if ($freeable < TRIM_NOTICEABLE) {
            return trim_answer($json, $nothing, ['freed_bytes' => 0, 'done' => true, 'gave_way' => false]);
        }
        // The copy in the background looks again, but nobody would see its refusal.
        // Not for long: no mark says yet that a trim holds the lock.
        $twin = hidden_twin($name, (string) $live['file'], load_config(), live_volumes(),
                            file_looker(LOOK_QUIET, 'stop_requested'));
        if ($twin !== null) {
            throw trim_hidden_fail($name, $twin);
        }
        fclose($lock);   // the copy in the background takes it
        // Cut loose from this program's output, the name passed as an argument.
        // If another action got the lock first (6), try again for a moment:
        // nobody would see that refusal.
        run([program('sh'), '-c', '(for i in 1 2 3 4 5; do "$0" trim "$1"; [ $? = ' . CODE_IN_PROGRESS . ' ] || break; '
             . 'sleep 1; done) >/dev/null 2>&1 </dev/null &', __DIR__ . '/vcmount', $name], TOOL_TIMEOUT);
        return trim_answer($json, "Freeing space on \"$name\" has started.");
    }

    try {
        $result = trim_volume($name, $live, microtime(true) + TRIM_CALL_TIMEOUT, true);
    } catch (Fail $e) {
        // In the background nobody sees the message. It may contain the mount
        // point, so it does not go into the log itself.
        log_event("freeing the space of \"$name\" failed; vcmount trim shows the reason");
        throw $e;
    }
    $freed = format_size($result['freed']);
    if ($result['done'] && $result['freed'] >= TRIM_NOTICEABLE) {
        $message = "Freed $freed of \"$name\".";
    } elseif (trim_state($name, $live['dm'])['why'] === 'disk') {
        $message = 'Nothing was freed. ' . trim_refusal($name, 'disk', null);
    } elseif ($result['done'] && $result['clear']) {
        $message = $nothing;
    } elseif ($result['done']) {
        $message = $result['gave_way'] ? "Stopped before it was clear how much was freed of \"$name\"."
            : "It is not clear how much was freed of \"$name\": "
                . ($result['counted'] ? 'somebody wrote to it meanwhile.' : 'its ZFS pool did not answer in time.');
    } else {
        $message = "Freed $freed of \"$name\", then stopped before the end."
            . ($live['filesystem'] === 'btrfs' ? ' The next time starts again.' : ' The next time goes on from there.');
    }
    return trim_answer($json, $message, ['freed_bytes' => $result['freed'], 'done' => $result['done'],
                                         'gave_way' => $result['gave_way']]);
}
