# TRIM Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Volumes with "Give free space back to the disk (TRIM)" switched on hand deleted space back to the disk by themselves, without slowing locking or holding up an array stop.

**Architecture:** A new file `trim.php` beside the engine measures what a trim could free and runs `fstrim` in slices. The engine calls it at three moments: the minute check, a normal dismount, and `vcmount trim`. While it works it holds the engine's lock, but marks it so that any other action gets it within 10 seconds.

**Tech Stack:** PHP CLI (engine), `cryptsetup`, `fstrim`, jQuery page code, bash tests in WSL.

**Spec:** `docs/DESIGN-trim.md` (agreed 2026-12-27, T1 to T5)

Status: **Agreed (2026-12-27).** `P` = `src/usr/local/emhttp/plugins/veracrypt.mount`.

## Global Constraints

- Off by default, per volume. Never with "hidden", read-only, or "Mount a file once".
- Never mount with the `discard` option. NTFS is never trimmed.
- Never on a forced dismount, array stop or shutdown. No User Script, no schedule, no notifications.
- "Worth it": 1 GB, or 10 % of the volume if that is less, never below 64 MB (1 MB = 1,000,000 bytes, as the pages show it).
- Dismount: at most 20 seconds extra, for "Dismount all" 20 seconds in total.
- Another action gets the lock within 10 seconds. Quiet means 3 minutes without reads or writes.
- Success is judged only by the file's size on the disk, never by what `fstrim` reports.
- Volume names in log lines only through `log_event()` and only for saved volumes (PRIV-1, PRIV-2).
- All-digit names such as `2026` become numbers as PHP array keys: cast to string (audit B1).
- Server: every command on Bob is asked for first; only throwaway volumes. Commit only with the owner's go-ahead.

## Decisions this plan adds to the design

| No. | Point | Decision |
| --- | --- | --- |
| T5 (agreed) | FAT32 | Only when dismounting, after switching the volume to read-only. Linux's FAT driver lets go of its lock in mid-trim but keeps its old count of free space (`fat_trim_fs()`, also in today's master), so a file written at that instant could be wiped. The kernel refuses the switch while a file is open for writing, so nobody can write. Tried on the development PC: 35 MB to 5 MB, kept file intact |
| | Btrfs | One full `fstrim` instead of slices, because Btrfs counts in addresses of its own. It is ended with a normal stop signal, which its trim obeys |
| | Quiet trim | At most 45 seconds per minute check (Btrfs 10 minutes), then on from the same place a minute later. So the idle lock of other volumes is not held up |
| | Idle lock | Waits while a trim is still worth it and possible; needs no trim of its own |
| | "The disk cannot do it" | Decided after one complete pass that freed nothing, not after the first slices: the start of a large volume may simply be full |
| | Parity check | Also holds back "Free space now", with a message saying why |

## Review Focus

1. A file is written while a trim runs: it must be intact afterwards (Tasks 3, 5).
2. The engine is killed in mid-trim: no "freeing space…" that never ends, no 10-second wait for the next action (Task 4).
3. The file system is smaller than the volume, so a slice starts past its end: that is "finished", not an error (Task 3).
4. A second volume gets the same kernel device after a dismount: it must not inherit the first one's remembered result (Task 5).
5. A volume named `2026` (Task 2).

## Files

| File | Change |
| --- | --- |
| `P/scripts/trim.php` | New: measuring, slices, remembered results. Functions only |
| `P/scripts/vcmount` | `require __DIR__ . '/trim.php'`; field, mount option, lock, dismount, minute check, command, list |
| `P/include/actions.php` | Action `trim` |
| `P/VeraCryptMountVolumes.page`, `P/js/vcmount.js` | Setting, warning, Usage cell, information window |
| `scripts/deployweb.sh`, `scripts/deployhook.sh` | Also send and remove `scripts/trim.php` |
| `tests/enginetest-local.sh` | New sections; `unlocked` takes a size; cleanup covers every `vcm-*` device (none exist when it starts) |
| `tests/page/` | New home of the page checks, so far only in a temporary folder |

The new checks go into `tests/enginetest-local.sh`, in sections that can run alone: `bash scripts/localtest.sh trim` runs only the TRIM sections, without an argument everything runs. Checks with waiting shorten the engine's time constants in their throwaway copy with `sed` (as the existing ones do with `VCM_TIMEOUT`) and assert the shortened times, so that all TRIM sections together stay below about 90 seconds; one check compares the real constants with the values in this plan.

Every test step runs `bash scripts/localtest.sh`; "fails" means the new checks fail and the old ones pass, "passes" means it ends with `PASS`.

---

### Task 1: The setting

**Files:** Modify `P/scripts/vcmount` (`check_config`, `volume_for_file`, `describe`, `command_mount`, `do_mount`); test `tests/enginetest-local.sh`.

**Interfaces:** Produces `$volume['trim']: bool`; `do_mount(..., ?string $unlock_id = null, bool $trim = false)`; list field `trim`.

- [ ] **Step 1: Failing tests.** Let the `cryptsetup` stand-in append its arguments to `/run/t/cryptsetup.log`.

```bash
save() { "$E" save-config --json --revision "$("$E" config --json | field '$a["revision"]' | tr -d '"')"; }
same true  "$(echo '{"volumes":[{"name":"a","file":"/mnt/user/data/a.hc","trim":true}]}' | save | field '$a["ok"]')" "trim can be saved"
same true  "$("$E" list --json | field '$a["volumes"][0]["trim"]')" "the list shows it"
same false "$(echo '{"volumes":[{"name":"a","file":"/mnt/user/data/a.hc","trim":true,"hidden":true}]}' | save | field '$a["ok"]')" "refused together with a hidden volume"
# after "mount a" / after "mount a --read-only" / after "mount --file": the log line
#   contains --allow-discards / does not / does not
```

- [ ] **Step 2:** Run; the new checks fail.
- [ ] **Step 3: Implement.** Field as `read_only` is handled (missing means no). Refusal text: `The volume "a" cannot have both "hidden volume" and TRIM: trimming would destroy the hidden volume.` `do_mount` adds `--allow-discards` only if `$trim && !$hidden && !$read_only`.
- [ ] **Step 4:** Run; passes. **Step 5:** Commit "TRIM: the setting, and discards allowed at mount".

### Task 2: Measuring

**Files:** Create `P/scripts/trim.php`; modify `P/scripts/vcmount` (`describe`), both deploy scripts; test `tests/enginetest-local.sh`.

**Interfaces:** Produces

```php
const TRIM_MIN = 64000000;  const TRIM_ENOUGH = 1000000000;
const TRIM_STATE_FILE = RUN_DIR . '/trimmed';   // JSON: name => state
function trim_worth(int $size): int;                       // the "worth it" amount
function trim_measure(array $live): ?array;                // size, on_disk, freeable (bytes); null if not readable
function trim_state(string $name, string $dm): array;      // dm, next, left, at, freed, why, low; defaults if dm differs
function save_trim_state(string $name, array $state): void;
function clear_trim_state(string $name): void;
function trim_obstacle(array $volume, array $live, bool $locking = false): ?string;
    // null, or 'off' 'read_only' 'filesystem' 'at_dismount' 'next_mount' 'disk' 'parity'
function trim_due(array $volume, array $live, bool $locking = false): bool;   // no obstacle and worth it
function parity_running(string $mdstat = '/proc/mdstat'): bool;
function disk_of(string $file): ?string;                   // 'disk8', 'cache', or null if unknown
function trim_low_disk(int $free, int $total, int $may_grow): bool;
function trim_view(?array $volume, ?array $live): array;
    // on_disk_bytes, freeable_bytes, can_grow_bytes (or null); trim_last {at, freed} or null; low_disk;
    // trim_state: 'on', or the obstacle; from Task 3 also 'working' with trim_percent
```

- [ ] **Step 1: Failing tests.** `unit()` loads `trim.php` after `define("RUN_DIR", "/run/vcmount")`.

```bash
same 64000000   "$(unit 'trim_worth(105000000)')"     "small volume: never below 64 MB"
same 500000000  "$(unit 'trim_worth(5000000000)')"    "medium: a tenth"
same 1000000000 "$(unit 'trim_worth(900000000000)')"  "large: 1 GB"
same true  "$(unit 'trim_low_disk(4000000000, 1000000000000, 9000000000)')" "4 GB free and 9 GB still to grow: warn"
same false "$(unit 'trim_low_disk(4000000000, 1000000000000, 3000000000)')" "it cannot outgrow the disk: no warning"
# parity_running() with files holding mdResync=0, mdResync=976762552, and no file: false, true, false
# a 600 MB ext4 volume named 2026, 300 MB random file written, synced, deleted, synced:
#   on_disk_bytes above 300 MB, freeable_bytes between 280 and 330 MB, trim_state "on"
# dm's queue/discard_max_bytes set to 0: "next_mount"; the loop's too: "disk"; trim off: "off"
```

- [ ] **Step 2:** Run; fails. **Step 3: Implement.**
  - `on_disk` = `stat()['blocks'] * 512` of `$live['file']`. `freeable` = `on_disk - (size - free)`, not below 0, with `free` from `stat -f -c '%S %f'` (all free blocks; PHP's `disk_free_space()` leaves out ext4's reserve). Everything that is not free space counts as "stays".
  - `trim_due`: `freeable - state.left >= trim_worth(size)`.
  - File systems: `ext2 ext3 ext4 xfs btrfs exfat` yes; `vfat` gives `at_dismount` unless `$locking`; everything else `filesystem`.
  - `next_mount`/`disk`: `/sys/block/<dm>/queue/discard_max_bytes` is 0, while the loop device's is above 0 / is 0 too. `disk` also if `state.why` says so.
  - `disk_of`: `/mnt/<disk>/…` directly; `/mnt/user/…` through `getfattr --absolute-names --only-values -n system.LOCATION`. `parity` applies to `diskN` and to an unknown place.
- [ ] **Step 4:** Run; passes. **Step 5:** Commit "TRIM: measure what could be freed".

### Task 3: Trimming, and `vcmount trim`

**Files:** Modify `P/scripts/trim.php`, `P/scripts/vcmount` (`USAGE`, `parse_args`, `main`); test `tests/enginetest-local.sh`.

**Interfaces:** Consumes Task 2. Produces

```php
const TRIM_FILE = RUN_DIR . '/trimming';   // JSON: name, pid, alone, percent. Exists only while trimming
function trim_volume(string $name, array $live, ?float $until, bool $alone, bool $quiet = false): array;
    // $alone: no other work goes on under the same lock (false in a dismount). $quiet: stop when the volume is used.
    // Returns freed (bytes), done, gave_way, clear (bool; clear false: somebody wrote, `freed` may be too low)
function trim_running(): ?array;            // TRIM_FILE, or null if its process is gone
function trim_asked_to_stop(): bool;        // here: stop_requested(); Task 4 adds the yield file
function command_trim(array $args, array $options, bool $json): int;   // --start: in the background
```

- [ ] **Step 1: Failing tests.**

```bash
# the 600 MB volume of Task 2, kept file's checksum taken before:
#   "trim 2026 --json": ok true, freed_bytes above 280000000; on_disk_bytes below 150 MB;
#   checksum unchanged after unmounting and mounting again; TRIM_FILE gone
#   a second "trim 2026": ok true, message "There is nothing worth freeing on \"2026\"."
# file system of 300 MB on a 600 MB device (mkfs.ext4 with a size): ok true, no error
# stand-in fstrim that does nothing: ok true, freed 0, afterwards trim_state "disk"
# a loop writes and syncs 200 files of 1 MB while "trim" runs: all 200 checksums right
# "trim 2026" while it is being trimmed: ok true, the first one runs on to its end
# trim off / read-only / locked volume: code 3 and the matching reason
# "trim 2026 --start --json" returns within 2 seconds with ok true and the space is freed soon after
```

- [ ] **Step 2:** Run; fails. **Step 3: Implement.**
  - First `sync -f <mounted_at>`, so that space deleted a moment ago counts as free.
  - "Worth it" is for the automatic moments. `vcmount trim` runs whenever at least 1 MB can be freed beyond `left`; below that it answers "nothing worth freeing".
  - Loop: `fstrim --offset <next> --length <slice> <mounted_at>` through `run()`. Slice starts at 1 GiB, doubles after less than 0.5 s, halves after more than 2 s, between 64 MiB and 64 GiB, always whole 64 MiB; the last one takes the rest. Btrfs: one `fstrim <mounted_at>`.
  - Every call: `give_way` on, time limit = what is left until `$until` less `KILL_GRACE`, at least 1 s; without `$until` 10 minutes. `run_watched()` asks `trim_asked_to_stop()` instead of `stop_requested()` while a trim runs.
  - "Invalid argument" at an offset above 0 means the end is reached (`LC_ALL=C` for the message). "not supported" sets `why = 'disk'`.
  - After each slice, only with `$quiet` ("Free space now" also works while the volume is in use): compare `io_count()` before and after a pause of 200 ms. Moved means someone uses the volume: stop as `gave_way`.
  - Save `next` after each slice. Complete pass: `next = 0`, `at`, `freed` (fall of `on_disk`, not below 0), and `left` = what is still freeable. Exception: if that is still worth it and the whole pass freed at least 1 MB, `left = 0`: files were probably deleted meanwhile, and another pass decides.
  - What was freed is only ever the fall of `on_disk`; writing changes `freeable` too. If `on_disk` has not fallen by at least 1 MB in this call when a pass is complete, always wait 6 s and measure once more (ZFS counts late; not in a dismount, which forgets the state anyway). Then: `on_disk` has fallen: freed. Neither has fallen: nothing was freed, remember `left`. Only `freeable` has fallen: somebody wrote meanwhile, so nothing is known; `left` and `why` stay as they were.
  - `worked` (in the state, until the next unlock): some trim made `on_disk` fall by at least 1 MB. `why = 'disk'` only if nothing was freed, without `worked`, after a pass from start to end in one go whose `freeable` was worth it before.
  - A pass that freed less than 1 MB does not replace `at` and `freed` of an earlier one that freed more.
  - One `log_event` line, `freed 1.2 GB of "name"`, if at least `trim_worth()` was freed. Remove `TRIM_FILE` in `finally`.
  - `trim` on a volume that is being trimmed already answers ok, `Space on "2026" is already being freed.`, and does not interrupt it.
  - `--start` checks everything first, then starts itself as `command_fix_permissions` starts its tool.
- [ ] **Step 4:** Run; passes. **Step 5:** Commit "TRIM: free the space in slices, vcmount trim".

### Task 4: Everybody else goes first

**Files:** Modify `P/scripts/vcmount` (`take_lock`, `command_busy`, `command_idle_check`, `stray_dependents`), `P/scripts/trim.php`; test `tests/enginetest-local.sh`.

**Interfaces:** Produces `const YIELD_FILE = RUN_DIR . '/yield'`; `take_lock(bool $ask = true)`.

- [ ] **Step 1: Failing tests,** with a stand-in `fstrim` that takes 30 s and notes when it is ended.

```bash
# during "trim": "dismount" succeeds in under 12 s; the trim's answer has gave_way true
# during "trim": "busy" says false; "check" returns at once and does not stop the trim
# during "trim": "cancel-unlock --array-stop" ends it in under 8 s
# during a dismount's own trim (alone false): "busy" says true
# trim killed with SIGKILL: trim_running() is null, the next "dismount" needs under 3 s, list shows no "working"
# lock held by another action, no trim: still code 6 in under 1 s
```

- [ ] **Step 2:** Run; fails. **Step 3: Implement.** `take_lock(true)`: if the lock is taken, look up to 3 times, 100 ms apart, for `trim_running()`; without one, code 6 as today. With one, write `YIELD_FILE` and try the lock every 100 ms, for at most 10 s, and only as long as a trim is what stands in the way: if none has been seen for 1 s and the lock is still taken, code 6 (the stop hooks, the page and Cancel rely on that). `trim_volume()` removes an old `YIELD_FILE` before it writes `TRIM_FILE`, both under the lock, so no request is lost. The minute check uses `take_lock(false)`.
- [ ] **Step 4:** Run; passes. **Step 5:** Commit "TRIM: gives way to every other action".

### Task 5: When dismounting

**Files:** Modify `P/scripts/vcmount` (`do_dismount`, `dismount_all`, `command_dismount`); test `tests/enginetest-local.sh`.

**Interfaces:** Produces `const TRIM_AT_DISMOUNT = 20`; `do_dismount(string $name, ?array $volume, ?array $live, bool $force, bool $first_pass = false, ?float &$trim_seconds = null)`: seconds still allowed, less what was used; null means never.

- [ ] **Step 1: Failing tests.** FAT32 image: the PHP lines tried on 2026-12-27 (512-byte sectors, 1 sector per cluster, 1009 sectors per FAT, 64 MB; enlarge to 200 MB), because WSL has no `mkfs.vfat`.

```bash
# dismount: the file is below 150 MB afterwards, the volume locked, no note about it
# dismount --force, and dismount --all --array-stop also with force_at_array_stop off: size unchanged
# slow fstrim: dismount takes under 25 s and succeeds; "--all" with three such volumes under 30 s
# FAT32: "trim" is refused with "at_dismount"; dismount frees the space, kept file intact
# FAT32 with a file open for writing: dismount says busy, size unchanged, and the volume is writable afterwards
# FAT32 held only by a shell standing in it: dismount says busy without trimming first, and the volume is writable
# somebody enters the volume during the trim: busy; writable, share and dependents back as before
# Ctrl+C during the trim, then busy: share and dependents back as well
# after a dismount another volume gets the same dm number: its trim_last is null
```

- [ ] **Step 2:** Run; fails. **Step 3: Implement.** After `stop_dependents()`, before the first `umount`: if `trim_due(…, true)`, no stop is asked for, the array is started and no program works in the volume (`holders()`; not `mount_users()`: a container that sees all of `/mnt` would count for ever), `trim_volume(…, alone: false)` with signals deferred. For `vfat` first `mount -o remount,ro`; if refused, no trim. `mount -o remount,rw` right after the trim, whatever came of it. A stop signal that came only during the trim of a single dismount ends just the trim (`--all` keeps it). `clear_trim_state()` beside `clear_idle_entry()`. A trim that fails never fails the dismount. No note in the answer: the page would open a message window for it. The log line of Task 3 is enough.
- [ ] **Step 4:** Run; passes. **Step 5:** Commit "TRIM: up to 20 seconds when dismounting".

### Task 6: In quiet moments

**Files:** Modify `P/scripts/vcmount` (`command_idle_check`); test `tests/enginetest-local.sh`.

**Interfaces:** Produces `const TRIM_QUIET = 180`, `const TRIM_PER_CHECK = 45`, `const TRIM_PER_CHECK_BTRFS = 600`; answer field `trimmed` (names).

- [ ] **Step 1: Failing tests.** They age the entry in `/run/vcmount/idle` instead of waiting, and use a stand-in `/var/local/emhttp/var.ini` with `mdState="STARTED"`.

```bash
# trim on, no idle lock, quiet for 170 s: nothing; for 180 s: space freed, still mounted
# trim on, idle lock 5 min, quiet for 300 s: first check trims, the next one locks
# "since" is the same before and after the trim, although the trim itself read from the volume
# parity running, or why "disk": not trimmed, and the idle lock locks as before
# slow fstrim: the check ends within 55 s, and the next one goes on at the saved place
# fstrim that fails, or never gets on: tried once, not again in the next check; the idle lock locks as before
# somebody uses the volume during the last slice, or during the wait after it: not locked, "since" starts anew in the next check
# a volume is used while another one is trimmed: it is not trimmed, and not locked by the next check
# files deleted right before the check, not synced: not trimmed, not locked by the next check; trimmed once quiet again
# a quiet volume is still trimmed after these looks
# idle lock without trim: behaves as today (existing checks)
```

- [ ] **Step 2:** Run; fails. **Step 3: Implement.** Watched = has an idle lock **or** `trim`. Per volume: quiet for `TRIM_QUIET` and `trim_due()`: `trim_volume(…, alone: true, quiet: true)`, then store the new `io_count()` with the old `since`, and do not lock in this round. If `trim_volume()` throws, or a round that nobody interrupted neither moved `next` nor finished nor freed 1 MB: no automatic trim of this volume for 25 hours (`later` in the state, asked by `trim_due()`; the button still works), and the idle lock goes on as usual. With `$quiet`, `trim_pass()` also looks for use after the last slice and after the wait for late counts, and reports it as `gave_way` (with `done` true). `gave_way`, or `clear` false: keep the old `io`, so the next check sees the use, and end the check. Real use must never be taken for the trim's own: directly before the trim compare `io_count()` with the entry once more (differs: skip, leave the entry alone); with `$quiet`, `gave_way` without trimming if the first `sync -f` wrote data (sectors written, field 7 of the device's `stat`; not the write count, which every sync raises by one); after a Btrfs trim longer than 5 s `since` starts anew, as one long call sees no use in between. Three `gave_way` rounds in a row that freed nothing, not caused by an action or a stop: `later`, so that a file system busy with itself cannot postpone the idle lock for ever. `low` is worked out here once per check. Volumes without an idle lock are never locked. The idle lock's own `do_dismount()` also passes `TRIM_AT_DISMOUNT`: FAT32 has no other moment.
- [ ] **Step 4:** Run; passes. **Step 5:** Commit "TRIM: in quiet moments".

### Task 7: The pages

**Files:** Modify `P/include/actions.php`, `P/VeraCryptMountVolumes.page`, `P/js/vcmount.js`, `.gitignore` (`.cache/`); create `tests/page/serve.py`, `tests/page/checks.js`, `tests/page/README.md`.

**Interfaces:** Consumes `trim_view()` and `vcmount trim <name> --start`. Produces the action `trim`.

- [ ] **Step 1:** Move the pretend server and its checks to `tests/page/`, with the column check in Firefox (2026-12-27). Unraid's styles stay out of Git: `serve.py` reads them from `.cache/webGui`, and the README says how to fetch them.
- [ ] **Step 2: Failing checks.**

```js
// ticking #e-trim opens the warning, Cancel has the focus and leaves the box unticked
// "Hidden volume" ticked: #e-trim is off and disabled, and the other way round; also with "Read-only"
// saving sends trim: true; summary of Mount options contains "gives space back"
// Usage: "57 MB free of 105 MB · btrfs · 48 MB on disk"; working: "freeing space…"; trim off: as before
// information window: "On disk 48 MB of 105 MB, about 30 MB can be freed", button "Free space now"; working: "Freeing space… 40 %"
// one text per trim_state, no button except for "on"; a press sends action "trim" once
// low_disk: the warning line is there
```

- [ ] **Step 3:** Run; fails. **Step 4: Implement** with these texts:
  - Label: `Give free space back to the disk (TRIM)`. Note: `The file then takes up only what is in it. This shows anyone with access to the disk how much of the volume is used, and where. Not possible with NTFS.`
  - Warning: title `Does this file hold a hidden volume?`, text `Never use this if the file also holds a hidden volume. It would be destroyed.`, button `Switch on`.
  - The answer to the warning belongs to one file. If the volume file at Apply differs from the one it was given for (the saved file, or the one chosen at `Switch on`), the page asks again before saving; Cancel saves nothing and leaves TRIM unticked in the open window.
  - `next_mount`: `Works from the next mount on.` `disk`: `The disk's file system cannot give space back.` `filesystem`: `Not possible with this volume's file system.` `at_dismount`: `FAT32: space is given back when you dismount.` `parity`: `Waits for the parity check to finish.`
  - Low disk: `The disk is nearly full, and this volume can still grow by 40 GB. If the disk fills up, writing to the volume fails.`
  - Last result: `Freed 30 MB today at 14:02`.
- [ ] **Step 5:** Run in the built-in browser and in Firefox, desktop, tablet and phone width, light and dark; passes. **Step 6:** Commit "TRIM: the pages".

### After Task 7: corrections of the final review

- TRIM and a hidden volume of the same file exclude each other also when they stand in two entries (compared with `same_file()`, so `/mnt/user/…` and `/mnt/diskN/…` are one file): saving is refused by the engine and by the page, with the name of the other entry. If a settings file changed by hand holds both, TRIM counts as off for that file; the other volumes go on working. "Mount a file once" with "hidden volume" is refused if a saved entry for the same file has TRIM.
- "The same file" also means: the same device and inode number (bind mounts such as `/mnt/rootshare`, hard links), and the same path below two different disks or pools if one of the two files is not there at the moment (it may have been moved).
- TRIM cannot be newly saved for a file of which a hidden volume is open at that moment, mounted once or by an entry that has been changed since. The message says so.
- These comparisons touch the volume files only where TRIM is about to be allowed, used or saved. The array stop never makes them: it does not trim, and a file on a dead network mount must not hold it up. A list, or a minute check with nothing mounted that uses TRIM, does not wake a disk for them.
- A disk that does not answer in time is not a conflict. At a mount all looks together wait up to 20 s (a sleeping disk needs 10 s and more), giving way to a stop. If there is still no answer: mounted without TRIM, with a text of its own that says the disk did not answer and that mounting again helps, also in the answer to the mount. In the minute check it is tried again at the next checks (3 tries, as for `TRIM_BUSY`) before `later`. Only a real conflict is called one.
- The "already in use" check of a mount never makes a mount wait long for a disk of another volume: at most 5 s in all, and nothing at all is looked at if the paths alone decide. Equal inode numbers mean the same file, whatever else did not answer.
- An open device counts as an ordinary volume only if it is smaller than its file by exactly 512 sectors, or by exactly 1 sector (old TrueCrypt format). Everything else counts as hidden.
- As long as a file is open and its device accepts discards, no entry for that file can be saved as hidden, also not when the same save switches TRIM off: Unraid's own TRIM schedule would still reach it. The message says to dismount the volume first.
- `vcmount trim` takes at most 10 minutes in all; the next time goes on from there.
- `TRIM_LATER` is 25 hours (longer than the longest idle lock, 24 hours).
- A volume due for locking always gets half of `TRIM_PER_CHECK` for its trim, also in a slow check, so it is never put off again and again.
- `trim_volume()` itself refuses a file system that is not in `TRIM_FILESYSTEMS`, except FAT32 that is read-only at that moment.

### Task 8: Try it on Bob, document it

- [ ] **Step 1:** Update `docs/SPEC.md` (new requirement, decision log), `docs/DESIGN-engine.md`, `docs/DESIGN-ui.md`, `README.md` (what it does, hidden volumes, privacy, NTFS and FAT32, Unraid's own TRIM schedule).
- [ ] **Step 2:** `php -l` on all PHP files, `bash scripts/localtest.sh`, `python scripts/build.py <version>` for a test package; all clean.
- [ ] **Step 3 (ask first, lock line in Bob's notes):** put the development version on Bob; on temporary copies of the throwaway volumes: XFS, Btrfs, exFAT, FAT32, ext4 and one cipher chain, each trimmed by button and by dismount, kept files compared.
- [ ] **Step 4 (the owner):** one normal evening with the setting on for a throwaway volume; a trimmed volume opened in VeraCrypt on Windows; the phone.
- [ ] **Step 5:** Still open from the design: the mover (the pool: done 2026-12-27), the time per slice on a large volume. Each asked for on its own.
- [ ] **Step 6:** Commit. External audit, then a release, each with the owner's go-ahead.
