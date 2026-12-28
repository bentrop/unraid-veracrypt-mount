# Design: give free space back (TRIM)

Status: **Agreed (2026-12-27), T1 to T5, and built** (`scripts/trim.php`). What is still to
be tried on Bob is in section 10. First version: exFAT, ext2/3/4, XFS and Btrfs.
**Not NTFS:** Linux's driver destroys data when it trims. **Not FAT32** (built, then taken out
on 2026-12-27; section 9).

## 1. What it is for

A volume file only ever grows. Delete 50 GB inside a volume, and its file on the disk
stays as large as before. TRIM is the message "this space is no longer used"; passed
down to the file, it lets the disk have that space back. The file then is *sparse*: it
still counts as 100 GB, but takes up only what is really in it.

**Goals**

- It works by itself inside the plugin: no User Script, no schedule to set up.
- It fits how volumes are used: mounted now and then, used, locked again.
- It never makes locking feel slow, and never holds up an array stop.
- It shows what it achieved, measured on the disk.

**Not goals:** creating volumes; trimming the SSD itself (Unraid does that); a weekly User
Script, a command for all volumes at once, or switches to ignore a parity check.

## 2. The idea: measure, then act

A schedule guesses. The plugin can know. For a mounted volume two numbers are cheap to
read:

- **on disk:** what the file really takes up there;
- **used inside:** what the file system in the volume says is used.

The difference is what a trim could give back. It is right whatever happened before: files
deleted over the network, by a container, or in VeraCrypt on Windows weeks ago. Nothing
has to be remembered, and a volume that was not mounted for a month misses nothing.

Measured on the development PC (ext4, 600 MB file, 300 MB deleted): 590 MB on disk, 100 MB
used inside; after the trim 116 MB on disk, in 36 milliseconds, the kept file intact. The
trim was done in 8 slices with the same result as in one go.

**Worth it** means: at least 1 GB can be freed, or 10 % of the volume if that is less, but
never below 64 MB. That is asked at the automatic moments; **Free space now** works from 1 MB
on. What a trim could not free is remembered in RAM, so it is not tried again and again.

## 3. Ways to build it

| | How | For | Against |
| --- | --- | --- | --- |
| **A. Measure and act (recommended)** | Trims when it is worth it: in a quiet moment while mounted, and before locking | Fits occasional use, catches everything, invisible | Most work to build |
| **B. Only when locking** | One trim during every worthwhile dismount | Simple | You wait every time; big volumes never get finished |
| **C. Continuous** (`discard` mount option) | The file system passes on every deletion at once | Least to build | Slows deleting on array disks, ignores a parity check, misses all space freed earlier or on Windows |

## 4. When it trims (A)

| Moment | What happens |
| --- | --- |
| Mounted, no reads or writes for 3 minutes | The minute check trims, for at most 45 seconds for all volumes together; the next check goes on from the same place |
| "Lock when idle" is about to lock | Trims first, in the same way. A later check locks, when no more can be freed |
| You press Dismount | After the dependents have stopped, for at most 20 seconds; "Dismount all": 20 seconds in total |
| Forced dismount, array stop, shutdown, or a dismount with a time limit (`--within`) | Never |
| **Free space now** in the information window, or `vcmount trim <name>` | At once, for at most 10 minutes; the next time goes on from there (Btrfs starts again). From the page in the background, with progress. Also while the volume is in use |

- **Slices.** It works through the volume in slices, each made to take about a second.
  Between two slices, and in the middle of one, it gives way to a mount, a dismount or an
  array stop, and goes on from there later. **Btrfs** counts in addresses of its own, so
  it is one call for the whole volume, which is ended when somebody wants something.
  The minute check gives it 10 minutes and takes it last.
- **Use comes first.** In a quiet moment it looks after every slice whether somebody reads
  or writes, and stops if so. It does not begin if something still waited in memory to be
  written, as that means the volume was just used. When dismounting it does not begin if a
  program has a file open in the volume or stands in it: the dismount will most likely
  fail, and says so at once.
- **Its own reading does not count as use**, or "Lock when idle" would never lock. After a
  Btrfs trim of more than 5 seconds the idle time does start anew, because use during
  that one call cannot be seen.
- It skips a volume while a **parity check** runs, if the file lies on an array disk or it
  is not known where it lies. A file on a pool is not affected.
- A container that writes all the time leaves no quiet moment. Such a volume is trimmed
  when it is dismounted, or with **Free space now**.
- **If it does not work** in a quiet moment (a fault, no progress, or in use at three tries
  in a row without anything freed), the minute check leaves the volume alone for 25 hours,
  with one log line. That is longer than the longest idle lock, which goes on as usual
  meanwhile. **Free space now** and the dismount still try.
- **An idle lock is not put off again and again.** Volumes due for locking are trimmed first,
  and the first one always gets at least half of the 45 seconds, also in a slow check. That
  check then takes up to about 75 seconds.

## 5. Safety

- **Off by default, per volume.** Existing volumes do not change.
- **Hidden volumes are the real danger.** To the outer volume, a hidden one looks like free
  space. A trim would **destroy it**, and nobody can detect that beforehand, unless the
  settings say so themselves. So:
  - it cannot be combined with "Open the hidden volume" (`cryptsetup` refuses that too),
    also not when the two stand in two saved volumes with the same file. Saving is refused,
    with both names. If a settings file changed by hand holds both, TRIM counts as off for
    that file, and the other volumes go on working;
  - **the same file** is recognised by its share or its disk path, through links of both
    kinds and through a folder mounted elsewhere (`/mnt/rootshare`). In a share a file has
    another number than on its disk, so the engine asks Unraid which disk it is on
    (`system.LOCATION`) and compares the number there, too: a hard link may lie outside every
    share, and a folder of a disk may be mounted a second time. What a second mount of a share
    shows comes from the kernel's mount table (`share_places()`). The same path on two
    disks or pools counts as one file while one of the two is not there: it may have been
    moved. A **copy** is another file, and nobody can tell that it holds the same hidden
    volume;
  - **a disk that does not answer is not a conflict.** There is no TRIM then either, but the
    messages say what happened, and it does not last. A mount waits up to 20 seconds in all,
    as a sleeping disk needs 10 and more; a stop or Cancel ends the wait. Without an answer
    the volume is mounted without TRIM, and the answer, the log and the list say so: mounting
    it again helps. The minute check waits 5 seconds and tries again at the next checks; after
    three tries in vain it waits 25 hours, as with a volume in use. The time without use goes
    on meanwhile. Saving waits 20 seconds, too, **Free space now** 5, a dismount within its 20;
  - TRIM cannot be newly saved for a file while a hidden volume of it is open, mounted once
    for example. Only an open device that is smaller than its file by exactly 256 KB, or by
    512 bytes (old TrueCrypt files), counts as an ordinary volume;
  - the files themselves are looked at only when TRIM is saved, when a volume with TRIM is
    mounted and before every trim, as that may wake a disk. If the danger only shows then, the
    volume is mounted without TRIM, or not trimmed. The list, a minute check without a trim
    and the array stop never look: a dead network folder must not hold them up. Where a saved
    path with a link in it leads is noted at the mount (`/run/vcmount/linked`);
  - none of this holds up other changes: only what a save makes new is refused;
  - what counts is the file that is open: if another one is chosen for a mounted volume,
    there is no trim until the next mount;
  - as long as a file is open and its device accepts trims, no volume can be saved as
    hidden for it, also not when the same save switches TRIM off: Unraid's own schedule
    would still reach it. The message says which volume to dismount first. A volume that
    is hidden already does not hold up other changes;
  - "Mount a file once" with a hidden volume is refused if a saved volume with the same
    file has TRIM;
  - ticking it opens a warning with Cancel focused: *"If this file also holds a hidden volume,
    TRIM will destroy it. The plugin cannot detect one. Continue only if you are sure there is
    none."*;
  - the answer belongs to one file: with another volume file chosen, Apply asks again;
  - "Mount a file once" never has TRIM itself;
  - **the log never mentions a hidden volume**, because Unraid copies it to the flash drive and
    into diagnostics. If TRIM stays off at a mount, the line is the same for both reasons (the
    file may hold a hidden volume, or a disk did not answer); the information window has the
    reason.
- **Privacy:** the holes show how much of the volume is in use, and where. The help text
  says so.
- **Snapshots** (ZFS, Btrfs) keep the space until they are deleted: the file shrinks, the pool
  does not. The README says so.
- **A full disk:** a sparse file can promise more than the disk has. If the disk fills up,
  writing inside the volume fails, and data in memory is lost: tried on the development PC
  (2026-12-28, ext4 in a sparse file on a full disk), the program was told that its new file was
  written, but it was damaged; the older file was intact, the volume became read-only, and it
  could be mounted again once there was room. For every saved volume, with or without TRIM, the
  page warns and Unraid sends a notification (once when it begins, at most one a day) while the disk has less than 5 % or
  5 GB free (whichever is more) and the file could still grow by more than what is left.
- **Read-only** volumes are never trimmed.
- **The work itself checks the file system again** (`trim_volume()`): only those of the list.
- **FAT32 and NTFS take no trims from anybody.** With TRIM on, the volume is unlocked before the
  plugin can see its file system. If that is not on the list, the unlocked device is told to
  refuse all trims (`trim_shut_off()`: `discard_max_bytes` set to 0) before it is mounted, so
  that `fstrim -a` in somebody's script cannot do harm either. The kernel does not let this be
  undone; it ends when the volume is locked.
- **After switching it off** for a mounted volume, the plugin stops at once, but the open
  volume still accepts trims, from Unraid's own schedule for example, until it is
  dismounted. The README says so.
- **A trim never makes a dismount fail.** Whatever goes wrong with it, the dismount goes on.
- **Unraid's own TRIM schedule** (Settings › Scheduler) also trims mounted XFS and Btrfs
  volumes that have this switched on, and does not look for a parity check. That does no
  harm to the data; the README says so.

## 6. What you see

- **Edit › Mount options:** "Give free space back to the disk (TRIM)", with the privacy note.
  It cannot be ticked together with "hidden volume" or read-only.
- **Volumes tab, Usage:** "57 MB free of 105 MB · btrfs · 48 MB on disk"; while it works,
  "freeing space…"; a warning triangle while the disk is nearly full.
- **Information window:** "On disk 48 MB of 105 MB, about 30 MB can be freed", and under
  TRIM the last result, "Freed 30 MB today at 14:02", with **Free space now**. While it
  works, "Freeing space… 40 %" (no percentage for Btrfs).
- **If it cannot work,** the reason in plain words: switched on (or another file chosen) but not mounted again yet;
  the disk's file system cannot do it; the volume's file system cannot do it;
  a parity check runs; the volume is read-only.
- **Log:** one line when at least the worthwhile amount was freed, and one when it did not
  work. No notifications, except for a disk that is nearly full (section 5).
- **`vcmount trim <name>`** does the same as the button, which adds `--start` to do it in
  the background.

## 7. How it works underneath

- Field `trim` (yes/no) in `volumes.json`; missing means no.
- With it, `cryptsetup` gets `--allow-discards`. The volume is **not** mounted with `discard`.
- **Measuring:** on disk is `st_blocks` of the volume file; used inside is its size less
  the free blocks of the file system (`stat -f`).
- **A pass** goes from the start of the volume to its end, in slices of
  `fstrim --offset … --length …`: first 1 GiB, then twice or half as much, depending on how
  long the last one took (64 MiB to 64 GiB). It may be interrupted and taken up again.
- **Success** is judged only by the file's size on the disk before and after. What `fstrim`
  reports is not used: it counts free space, not freed space. If nothing
  seems freed, it looks once more after 6 seconds (not in a dismount).
- **ZFS** counts what a file takes up only when the pool writes out: every 5 seconds, or as
  set there (15 on the test server). So before each of these measurements, and before a
  dismount decides whether there is enough to free, the plugin has the pool write out
  (`zpool sync <pool>`). It then need not wait, whatever the setting. If the pool does not
  do it in time, nothing is concluded, and a quiet moment does not try again for 25 hours.
- **"The disk cannot do it"** is concluded only after a whole pass in one go that freed
  nothing although it was worth it, and only if no trim has freed anything since the volume
  was unlocked. Then the plugin stops trying until the next mount.
- **Remembered in RAM** (`/run/vcmount/trimmed`), per volume and only for the unlocked
  device it was seen on: where the next slice starts, what could not be freed, the last
  result. Forgotten when the volume is locked.
- **Giving way.** The trim holds the engine's lock, but marks it with
  `/run/vcmount/trimming`. An action that finds this mark writes `/run/vcmount/yield`, the
  trim stops, and the action takes the lock. It waits only as long as a trim stands in the
  way: 1 second without one and it answers "busy" (code 6), as it does behind any other
  action; 10 seconds at most in all. The minute check and `vcmount trim` do not ask, they
  leave it for later.
- **Path:** the file is opened by its share path (`/mnt/user/...`), and holes get through
  (test 1). Where it really lies is asked only for the parity check and the warning about a
  full disk (`system.LOCATION`).

`docs/DESIGN-engine.md`, section 10b, has the commands, fields and files.

## 8. Limits accepted

- **Other volumes wait.** While a Btrfs volume is trimmed in a quiet moment or **Free space
  now** runs, at most 10 minutes each, the minute check does nothing else: other volumes are
  locked for being idle that much later, and a dependent started while its volume is locked
  is stopped that much later.
- **Short use may go unseen.** Somebody who uses a volume for a moment in the middle of a
  slice is not noticed, because the trim reads, too. The idle lock may then come up to one
  idle time too early for them. It never locks a volume with a file open.
- **20 seconds are no hard limit.** Writing out what waits in memory, or a disk that does
  not answer, can take longer; a program that hangs in the kernel cannot be ended.
- **Containers that are not dependents.** One that sees the volume only through a folder
  above it (such as `/mnt`) does not prevent the trim when dismounting, and a file it has
  open under another path is not seen. "Busy" then comes up to 20 seconds later. So every
  container that uses a volume should be one of its dependents.
- **An array stop during the trim of a dismount:** if the volume then turns out to be in
  use, its dependents may start again for a moment before the stop ends them.
- **Switching on "Lock when idle"** for a mounted volume that already has TRIM counts the
  time it was unused before.
- **Writing during a trim** can hide how much was freed. The plugin then says that it is not
  clear, and has another pass later.

## 9. Tests on Bob before building

Each on throwaway copies:

1. Does a file shrink through `/mnt/user`, and by its disk path? On the array and on a pool.
2. Do slices work with NTFS, exFAT, FAT32, XFS and Btrfs? Are the kept files intact?
3. How long does a slice take on an array disk with parity?
4. Does the mover leave a mounted volume's file alone, for both kinds of path?
5. Does the trimmed volume still open in VeraCrypt on Windows? (the owner)

### Results (2026-12-27, `scripts/trimtest.sh`, temporary copies on Bob's array)

| Volume | On disk before | After 8 slices | Slowest slice | Kept file |
| --- | --- | --- | --- | --- |
| XFS 400 MB, share path | 400 MB | 94 MB | 28 ms | intact |
| XFS 400 MB, disk path | 400 MB | 94 MB | 3 ms | intact |
| exFAT 50 MB | 50 MB | 4 MB | 2 ms | intact |
| FAT32 100 MB | 100 MB | 41 MB (39 used) | 7 ms | intact |
| ext4 100 MB | 100 MB | 20 MB | 12 ms | intact |

- **Test 1 passed on the array, by both paths.** The share path is enough; no need to look
  up the disk path. The pool was tested later, see section 10.
- **Btrfs works** (300 MB image in RAM, `scripts/trimtest.sh ram`): 300 MB before, 83 MB
  after a full trim, kept file intact. Slices cut by the size of the volume reach only a part
  (144 MB), because Btrfs counts in addresses of its own. It needs a full trim or slices over
  those addresses.
- **FAT32: only while nobody can write** (found in the driver's source, 2026-12-27). In
  mid-trim the driver briefly lets go of its lock but keeps its count of free space, so a
  file written at that instant could be wiped (`fat_trim_fs()`, same code in today's master).
  Not seen in a test. Way out: when dismounting, switch the volume to read-only, trim, then
  unmount; the kernel refuses the switch while a file is open for writing. Tried on the
  development PC: 35 MB to 5 MB, kept file intact. exFAT, ext4 and XFS do not have this fault.
  **Built that way, then taken out (2026-12-27):** while the volume was mounted, `fstrim -a` in
  somebody's script reached it, too, and blocking that also blocks the trim before the dismount.
  If somebody asks for it: the code is in commit `783f82d` (`trim_at_dismount()`,
  `trim_writable_again()`), and it needs a warning on the page.
- **NTFS: the Linux driver must never be used for trimming.** `ntfs3` (kernel 6.18.64)
  refuses unless the volume is mounted with `discard`. With it, trimming **destroys data**,
  shown on made-up images in RAM:
  - a trim of the whole volume emptied 96 clusters in use. The source explains it
    (`ntfs_trim_fs()`: a free stretch is not closed when the next block of the "used" map is
    completely full; same code in today's master);
  - trimming one block per call, which a simulation had shown to be safe, was worse: a call
    for one place emptied space in use elsewhere, once the boot sector. Not explained.
  - So the plugin must never mount NTFS with `discard`. Without it the driver refuses, which
    is safe, also for anyone who runs `fstrim` by hand.

The second fault was explained later the same day, and N2 was worked out: `docs/STUDY-ntfs-trim.md`
(proposed, not agreed).

### NTFS: ways left (agreed 2026-12-27: N1, until Unraid has the new driver `ntfs`; SPEC, FS-2)

| | How | For | Against |
| --- | --- | --- | --- |
| **N1. Leave NTFS out (first)** | The page says: not possible with NTFS | Nothing can go wrong | Volumes made on Windows are often NTFS |
| **N2. Our own step when locking** | After unmounting, before locking: read the volume's "used" map with `ntfscat`, give each free stretch back with `blkdiscard` | Independent of the driver; nothing else has the volume open | Our own code decides what is free: needs the most careful tests and an audit; only when locking |
| **N3. `ntfs-3g`** | Mount briefly with it and trim | Ready-made | By its source it judges the last up to 7 clusters by leftover data if the volume's size is not a multiple of 8 clusters |

## 10. Still to try on Bob

Each on throwaway copies, each asked for first:

1. The finished engine with every file system: `scripts/trimtest.sh engine`. Passed on the
   array on 2026-12-27, the trim in a quiet moment on XFS, exFAT and Btrfs included. The owner
   then tried it on the page with `throwaway-400-xfs` (2026-12-27): by the button, by itself and when
   dismounting, all as expected and without a noticeable delay.
2. A file on a pool: done on 2026-12-27 on a ZFS pool that writes out every 15 seconds
   (`scripts/trimtest.sh engine cache`). The first run showed that the plugin did not wait
   long enough there and took the pool for one that cannot give space back; since then it
   has the pool write out (section 7). Then all checks passed with every file system. Still
   open: whether the mover leaves a mounted volume's file alone. A Btrfs pool is not tested.
3. How long a slice takes on a large volume on an array disk with parity.
4. A volume with a cipher chain; none of the throwaway volumes that are large enough has one.
5. A trimmed volume in VeraCrypt on Windows: passed (2026-12-27, the owner, `throwaway-exfat`).

## 11. Decisions (agreed 2026-12-27)

| No. | Question | Agreed |
| --- | --- | --- |
| T1 | Way of building | A, measure and act |
| T2 | Longest extra wait when you press Dismount | 20 seconds |
| T3 | Default for new volumes | Off, because of hidden volumes |
| T4 | NTFS | Left out of the first version; the page says so. `discard` is never used as a mount option |
| T5 | FAT32 | Left out after the audit (first agreed: only when dismounting, switched to read-only). Only if somebody asks for it |

The building plan is `docs/PLAN-trim.md`.
