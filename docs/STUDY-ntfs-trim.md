# Giving free space back from NTFS volumes: study

2026-12-27. A study only: no product code. **Decided the same day: N2 is not built; NTFS waits for the new kernel
driver `ntfs`** (SPEC, FS-2). Section 9 has a short test on the
server, done after the rest was written.
The experiments it names (`sim3.py`, `e2e.sh`, `fuzz2.sh` and others) are not in the repository.

How sure each statement is:
**[T]** tested here, on made-up images in WSL's memory or by simulation ·
**[S]** read in source code · **[A]** assumed, still to be checked.

## 1. Summary and recommendation

**Recommendation: keep NTFS out of the first TRIM version, then build N2 as a step of its own**, with one
addition that makes the difference: before anything is given back, a second, independent program must confirm
the volume's "used" map. That program is `ntfsresize --info`, which only reads. If it finds one cluster that
does not fit, nothing is touched.

- **The second `ntfs3` fault is explained** (section 2). The driver shortens a variable for the last block of
  a request and then uses the shortened value to work out the next position. Every request that ends before
  the end of the volume is affected. A line-by-line copy of the function reproduces both results seen on the
  server: 96 used clusters lost, and the boot sector destroyed.
- **There is no dependable way to call `ntfs3`'s trim.** Neither fault is fixed in Linux 7.4 or linux-next.
- **`ntfs-3g`'s fault (N3) concerns practically every VeraCrypt volume,** not a few: their cluster count is
  almost never a multiple of 8.
- **N2 works in the prototype:** 13 nasty images through real `dm-crypt` and loop devices, no used cluster
  changed; 2,448 deliberately damaged images, no used cluster ever offered for trimming.
- **Not tested:** `ntfsresize` itself (missing in WSL), volumes written by real Windows or by `ntfs3`, and
  the server's disks. These come first if N2 is built.

**Remaining risk:** small but not zero, and higher than leaving NTFS out, which adds none (section 7).

## 2. Why `ntfs3` destroys data

All in `fs/ntfs3/bitmap.c`, `ntfs_trim_fs()`. The function is identical in 6.18.64, 6.18.71, 7.0.14, 7.3.11,
7.4 and linux-next **[S, compared]**.

**Fault 1 (known).** `if (!wnd->free_bits[iw]) continue;` skips a completely full block without closing the
free stretch that is being counted. The stretch then goes on behind the full block, with the wrong length.

**Fault 2 (new).** Three lines together:

```c
for (; iw < wnd->nwnd; iw++, wbit = 0) {
        CLST lcn_wnd = iw * wbits;                /* position of block iw            */
        ...
        if (lcn_wnd > lcn_to) break;
        if (lcn_wnd + wbits > lcn_to)
                wbits = lcn_to - lcn_wnd;         /* shortened, and never set back   */
```

`wbits` is the number of clusters per block (4096 for 512-byte clusters). When the request ends in or at the
start of a block, `wbits` becomes smaller, often 0. In the next round `iw * wbits` is therefore far too small, so
the loop does not stop. It reads the later blocks of the map, but applies them to clusters near the
**start** of the volume. With `wbits = 0` the last block of the map is applied to cluster 0: the boot sector.

The earlier `sim.py` calculated the position with a constant, so it could not show this. The faithful copy
(`sim3.py`, `sim3-boot.py`), run on a map modelled on the server's test image **[T, simulation]**: the whole volume hits 96 used
clusters, the number seen there; a call for block 6 or 7 alone hits all 1,200 used
clusters at the start of my model, including the boot sector.

On 5,000 random maps:

| | Whole volume | One block per call |
| --- | --- | --- |
| as in the kernel | 2,237 damaged | 2,379 damaged |
| only fault 1 repaired | 0 | 2,254 |
| only fault 2 repaired | 2,263 | 0 |
| both repaired | 0 | 0 |

So these two faults explain everything, and the repair is about two lines. The rounding in `ntfs_discard()`
is correct **[S]**.

**Is any call safe?** A request that ends early never stops where it should: checked for every combination up
to 500 blocks. A request that runs to the end of the volume avoids fault 2, and is safe only if
no block ending in free space is followed by a full block (9,708 random maps, no damage). Real volumes have
that pattern, and it can appear while the volume is in use. It would also need the `discard` mount option. **Not usable.**

**Upstream.** No fix and no report of either fault found (two web searches and the file's history; the mailing
list archive itself was not searched).

**The new `ntfs` driver** (first called ntfsplus) is in mainline from **Linux 7.1** **[S]**. It does FITRIM, but
its first versions also destroyed data:

- 7.1.x (to 7.1.13, the last one) and 7.2.x up to 7.2.12: **faulty** on a PC. They cut into used space if the disk's trim
  unit is larger than a cluster (fixed by commit `03c6ecc4b4b1`).
- From 7.2.13, and 7.3 and 7.4: looks correct on a PC. A further fix (`055a8d19788f`) concerns only machines with large memory pages.

The trim unit of a loop device is the block size its file system reports **[S]**, so ZFS with 128 KB records
would meet that fault.

**In practice:** Unraid 7.4 has kernel 6.18, so none of this helps now. Even later the plugin would have to go by
version numbers, and Unraid would have to include the driver. N2 does not depend on any of this.

## 3. N2 in detail

### Who can still have the volume?

- **`blkdiscard` without `-f` opens the device exclusively** (`O_EXCL`) **[S]**. A mounted file system holds that
  claim, in every namespace. Tested: a mount left over in another namespace, invisible in `/proc/mounts`, makes
  `blkdiscard` fail with "Device or resource busy" **[T]**. So a container still holding the volume is noticed.
- **`-f` must never be used:** in the same situation it went through **[T]**.
- `dmsetup info -c -o open` must show 0 beforehand. It showed 1 with the hidden mount **[T]**.

### Reading the map

- **`ntfscat -i 6 <device>`** copes with fragmented maps and attribute lists. Trap: on a read error it stops
  but still returns "success" **[S]**. So the length must be checked: at least `ceil(clusters / 8)` bytes, at
  most 8 more.
- Our own code reads only the boot sector:
  - sector size 512 to 4096;
  - sectors per cluster: 1 to 128, or a code from 240 up meaning 2^(256 - code), for clusters up to 2 MB;
  - cluster count = sectors / sectors per cluster, rounded down.
- **The backup boot sector must be where the first one says, with the same values.** The fuzzing found this gap:
  a damaged sector count made the volume look larger, and the sums still agreed **[T]**. With the check, no more hits.
  The backup lies behind the last cluster, so it is never touched.

### What counts as free

**Only whole zero bytes of the map**, that is, groups of 8 free clusters. The last, incomplete byte is never used.
This gives up at most 7 clusters at each end of a stretch, but there is no counting of bits and
no special case at the end, the very places where both drivers fail. If the map is read in blocks, a stretch simply
ends at the block's edge; nothing is carried over.

### The independent proof

`ntfsresize --info <device>` goes through every file's list of clusters, builds its own map and compares it with
`$Bitmap` **[S]**. It ends with an error if one cluster is missing, extra, used twice or outside the volume.

- **Trap: `ntfsresize --check` does not do this.** It only opens the volume and always reports success if that works.
- It also refuses a dirty volume and a volume with bad clusters. It does **not** look at the journal in this mode,
  so we must.
- It belongs to the same standard set of tools as `mkntfs` and `ntfscat` **[S]**, both of which ran on the server.
  That it is installed there is **[A]**: check `/usr/sbin/ntfsresize`.

### When to refuse

| Condition | Why |
| --- | --- |
| Not mounted read-write by this plugin just before | Only then has `ntfs3` replayed and emptied the journal |
| Any flag set in `$Volume` | Dirty, or waiting for chkdsk |
| `$LogFile` not entirely `FF` | Changes may be pending. After a read-write mount `ntfs3` leaves it like that **[S]**. Also covers Windows fast startup and hibernation, which leave a journal |
| Boot sector and backup differ | Wrong size |
| Map length wrong, or `ntfsresize --info` not successful | Map not trustworthy |
| Device open elsewhere | Someone else has the volume |
| Forced dismount, array stop, shutdown, hidden volume | As for the other file systems |

Not a problem: compressed and sparse files (their real clusters are marked used), `$BadClus` (marked used).
Windows shadow copies could lose old versions, but VeraCrypt's documentation excludes them for volume files **[A]**.

### Alignment, cache, interruption

- **Alignment cannot hurt.** The loop device turns a discard into a hole of exactly that size; the disk's
  file system zeroes partial blocks itself. 300 discards at odd 512-byte positions, volume file on ext4:
  nothing outside them changed **[T]**. XFS, Btrfs and ZFS: **[A]**, same interface.
- **The header is out of reach:** `dm-crypt` adds its own offset, so no discard can touch the VeraCrypt header.
- **Old data in memory:** when the last user closes the device, the kernel empties its cache **[S]**. An ext4 test with
  the device held open showed no old data **[T]**; `ntfs3` could not be tested. So run `blockdev --flushbufs` first.
- **Killed half-way:** harmless. N2 changes nothing inside NTFS, and each discard is right on its own. Killed three
  times in mid-work, no used cluster changed **[T]**.

### Time

| Step | Measured or estimated |
| --- | --- |
| Searching the map of a 4 TB volume (128 MB) | 0.1 s, worst case 1.6 s **[T]** |
| Our own walk through 200,000 files, from memory | 0.7 s **[T]** |
| `ntfsresize --info`, 1 million files | reads about 1 GB; perhaps 10 to 30 s on an array disk **[A]** |
| One `blkdiscard` call | 2 ms in memory **[T]**; more on an array disk |

20 seconds are therefore enough for small and medium volumes. For large ones the proof alone may take longer.
Largest stretches first: a few hundred calls normally free nearly everything.

## 4. Other ideas

| Idea | Safety | Effort | Verdict |
| --- | --- | --- | --- |
| Trim while mounted read-only (as for FAT32) | `ntfs3` still faulty; own discards would need `-f` | small | No: loses the exclusive check |
| Fill free space with zeros, then dig holes | Impossible: encrypted zeros look random, so the disk sees no zeros; the file even grows | - | No |
| `ntfs-3g`, mounted privately (N3) | Its fault hits the last incomplete byte of the map. For VeraCrypt volumes of whole MB the count is 7 (64 KB clusters: 3) modulo 8, never 0 **[T, arithmetic; A: usual layout]** | small | Only with a guard: safe if those last clusters are all free. But writes to the volume and cannot work in portions. **Second best** |
| Holes directly in the volume file | We would calculate the header offset ourselves; no exclusive check | medium | Worse than N2 |
| After unlocking, before mounting | Same as N2, but Windows' journal may still be full | medium | Worse, and delays opening |
| `ntfsclone` | Copies only used clusters into a new file: safe, but needs a second file and much time | medium | By hand, not built in |
| Own kernel module | A new module for every Unraid kernel | very large | No |
| Report the faults upstream | - | small | **Yes, anyway.** It protects others, but reaches Unraid late |

## 5. Design of the recommended way

**When.** Only while locking: at **Dismount**, and when "Lock when idle" locks. Never while mounted.

**Steps**, after `umount` succeeded everywhere and before `cryptsetup close`, under the engine's lock:

1. Worth it? Measured before unmounting, same rule as for the others.
2. `dmsetup` shows nobody has the device open; `blockdev --flushbufs`.
3. Read boot sector, backup, volume flags and journal; refuse as in section 3.
4. Read the map with `ntfscat` (A). Run `ntfsresize --info`. Read the map again (B). A and B must be equal.
5. Free stretches from whole zero bytes, at least 1 MB each, largest first, in pieces of at most 64 GB.
6. `blkdiscard -o … -l …` for each, never `-f`, standard input from `/dev/null`. Check each range before the call:
   above 0, inside the last whole byte of the map. Stop at the time limit, at a stop request or at the first error.
7. Read map, boot sector and the first 16 file records again: unchanged. If not, raise an alarm
   and never trim this volume again.
8. Close our own handle, `udevadm settle`, then lock as today.

A refusal never fails the dismount. The proof is repeated each time; no result is carried over to the next mount.

**Time limit.** 20 seconds in total when Dismount is pressed, the proof included. When the idle lock does it, nobody waits:
up to 10 minutes. If 20 seconds are not enough for the proof, the page says so.

**What the user sees**

- Setting: as for the others, with "NTFS: space is given back when you dismount."
- After a refusal, in the information window: "Free space was not given back: the volume's own records do not agree.
  Run chkdsk in Windows." No message window.
- Large volume: "About 300 GB can be freed. This needs longer than a normal dismount; it happens when the volume
  locks by itself."

**Size:** roughly 150 lines in the engine, more in tests. The prototype's own walk through the file records (about 60
lines) should live on in the tests as a third opinion.

## 6. Tests that would convince a sceptic

Always compare **every used cluster** and everything behind the last one, byte by byte, before and after.

**Already done here [T]** (`e2e.sh`, `misc.sh`, `fuzz2.sh`): cluster sizes 512 bytes, 4 KB, 64 KB, 2 MB; 4096-byte sectors;
counts 0, 3, 4 and 7 modulo 8; full blocks beside free ends; fragmented `$Bitmap` and `$MFT`; unused map
bits set to 0; bad clusters; dirty; journal in use; a file whose clusters the map calls free; map with attribute list;
stopped and killed. These used our own reader as proof, not `ntfsresize`, and images from our own generator.
Of 215 intact images, 11 were refused; the one looked at had an invalid entry written by the generator.

**Still needed**

1. `ntfsresize --info` on good and damaged images: does it really refuse each kind of damage?
2. Images made by `mkntfs`, filled and emptied through `ntfs3` for hours (many files, renames, compression, full
   volume), then trimmed. Does `ntfsresize` accept what `ntfs3` leaves behind? **If it often refuses, the feature is of little use.**
3. Volumes made, filled and fragmented by real Windows, including `$MFT` with attribute list. Afterwards
   `chkdsk` in Windows (read-only) must report no errors.
4. The same image trimmed by N2 and by `ntfs-3g`: N2 may never free a cluster `ntfs-3g` keeps, apart from the last seven.
5. A container holding the mount; a second mount during the step; array stop during the step; a full disk.
6. Volume files on XFS, Btrfs and ZFS, by share path and disk path.
7. A 4 TB sparse volume with a million files: time, and the 20-second limit.
8. An external audit of exactly these lines.

## 7. Remaining risk compared with leaving NTFS out

I cannot give a measured number. In words:

| What could go wrong | Protection | What is left |
| --- | --- | --- |
| Map wrong because of a driver fault or crash | Second program goes through all files | Both wrong in the same place: then the file's own record is already lost |
| Our arithmetic wrong | Whole bytes only, backup boot sector, range check, fuzzing | A mistake no test shows. **The main risk; reason for the audit** |
| Someone else uses the volume | Engine's lock, exclusive opening | Practically only deliberate action by root |
| Fault in kernel, FUSE or disk | Same path as the other file systems | Same as there |
| Hidden volume | Warning, off by default | **Certain loss** if the user ignores it, as with every file system |

Destroyed data cannot be brought back, and step 7 would only notice it, not undo it. Leaving NTFS out costs disk space, never
data. With tests 1 to 8 passed, I would rate N2 close to the ext4 trim for safety, and clearly above anything
that uses `ntfs3` or unguarded `ntfs-3g`. Without test 3 and the audit I would not release it.

## 8. Decisions for the owner

1. NTFS as a later step of its own (recommended), or leave it out for good?
2. Is "only when locking, and for large volumes only when they lock by themselves" acceptable?
3. May the two `ntfs3` faults be reported to the kernel developers? This is public and would go out under his name.

## 9. Short test on the server (2026-12-27)

`tests/ntfscheck-on-bob.sh`, made-up images in RAM only, kernel 6.18.64, 12 seconds.

- `ntfsresize`, `ntfscat`, `mkntfs` and `ntfsfix` are installed.
- **`ntfsresize --info` accepts what `ntfs3` leaves behind:** 700 MB (clusters of 4096 bytes) and 300 MB (512
  bytes), each freshly made and after four rounds of heavy use (1,500 small files, fragments, renaming,
  shortening, a file with holes, filled to the brim, whole folders deleted). 10 of 10 accepted.
- **It refuses a wrong map:** one used cluster marked free, one free cluster marked used. 4 of 4 refused.
- **`ntfs3` reuses deleted space.** In a file with holes (2 GB), 150 MB were written twelve times and the one
  before deleted each time: the file grew to 484 MB in three rounds and stayed there.
- Still not tested: volumes written by Windows, large volumes and times on an array disk, other damage.

**The other way: wait for the new kernel driver `ntfs`** (SPEC, FS-2; in Linux from 7.1). Its trim is separate
code. Until 7.2.12 it could free too much if the disk frees in larger blocks than a cluster; corrected in 7.2.13
and 7.3 **[S]**. Not tried on real volumes yet.

## Sources

Kernel: `fs/ntfs3/`, `fs/ntfs/`, `block/ioctl.c`, `block/bdev.c`, `drivers/block/loop.c`, `drivers/md/dm-crypt.c` (github.com/torvalds/linux,
github.com/gregkh/linux, versions as named). ntfs-3g 2022.10.3 (github.com/tuxera/ntfs-3g): `ntfsresize.c` (`check_cluster_allocation`,
`compare_bitmaps`), `ntfscat.c`, `volume.c`, `ioctl.c`. util-linux: `blkdiscard.c`. Copies in `src/`; the experiments lie beside this file.
