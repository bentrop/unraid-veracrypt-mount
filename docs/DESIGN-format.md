# Design: formatting a volume without a file system (FS-7)

Agreed with the owner on 2026-12-28.

## 1. Why

VeraCrypt on Windows cannot create XFS, Btrfs or ext4 inside a volume. A user who wants
one of them creates the volume there with the file system "None" and expects to finish it
on Unraid. Until now the plugin unlocked such a volume, said "none found" and locked it
again.

Not goals: creating volumes, changing passwords, formatting a volume that already holds
something, repairing.

## 2. Approaches considered

| Way | For and against |
| --- | --- |
| **Offer it in the mount dialog, in a second request (chosen)** | The volume is locked while the user decides; the password is typed twice |
| Keep the volume unlocked while the user decides | No second password, but a closed browser tab leaves it unlocked |
| A "Format" button on the Edit page | Harder to find, and invites formatting volumes that are in use |

## 3. What the user sees

After the password was accepted, the dialog changes: "This volume has no file system yet",
a choice of XFS (preselected), Btrfs and ext4, a warning, the password again, the box
"Erase and format this volume", and **Format and mount**. File systems for which the volume is
too small cannot be chosen. In "Mount a file once" the file and its options can no longer be
changed at this point, so that what is formatted is what was looked at.

Over SSH: `vcmount mount <name> --format xfs`, also with `--file` and `--name`.

## 4. When it is empty

"blkid found nothing" is not enough: a volume with a damaged file system looks the same, and
so does a check that failed. All of this must hold, and it is checked again in the
request that formats, right before formatting:

1. `blkid -p` ended with code 2 (nothing found), not 8 (contradictory) or any other.
2. Samples of the volume hold only what an empty volume can hold: sectors of zeros, or
   sectors that look random. Whatever an unused part of the volume file contains, it
   decrypts to random-looking data. Every file system leaves sectors that are neither.
   Read are the first 8 MB, the last 1 MB, 256 places spread evenly (which include
   the quarters, where XFS has copies of its header) and the places where Btrfs, ext4
   and NTFS keep copies. A sector counts as random if its 512 bytes are spread evenly
   over the 256 values (chi-square test below 500; random data reach about 255 ± 23).
3. It is not read-only, and no other saved or open volume uses a hidden volume in the
   same file (`hidden_twin()`, as for TRIM). No answer from a disk counts as yes.

A hidden volume the plugin was never told about cannot be detected. The dialog says so.

## 5. Formatting

- In one run of the engine, under its lock: unlock, check, look once more for network
  clients and a cancel, format, mount. A cancel that arrives before formatting is obeyed.
- `mkfs.xfs`, `mkfs.btrfs`, `mkfs.ext4`, without their force option, so they refuse by themselves
  if they find something, and without discarding (`-K`, `-E nodiscard`): that would show in
  the volume file, and it is for TRIM to decide.
- Smallest volumes: XFS 300 MB, Btrfs 128 MB, ext4 8 MB.
- The VeraCrypt header is not touched (SEC-7): the tools see only the unlocked device,
  which begins after it.
- The new top folder goes to `nobody:users` with `0777`, as FS-6 does on request. It is
  empty, so nobody's permissions are changed.
- A stop of the array or of Docker ends formatting at once, so that the disks are not held up.
- If formatting is cut off, the volume is locked again and no longer looks empty. The message
  then says to create it again in VeraCrypt; there was nothing in it.

## 6. Building it

| Step | Files | Proven by |
| --- | --- | --- |
| Engine | `scripts/format.php` (new), `scripts/vcmount` | `scripts/localtest.sh format` |
| Web action | `include/actions.php` | the same |
| Dialog | `include/dialog.php`, `js/vcmount.js`, `css/vcmount.css` | `tests/page` (`format`) |
| Texts | `docs/SPEC.md`, `README.md`, changelog in the `.plg` | |
| On the server | | a volume made on Windows without a file system, copied for each of the three |

Inputs most likely to go wrong, each with a test: a damaged file system; contradictory
signatures; a volume that got a file system between the two requests; a read-only volume; a
cancel after the password was accepted; a volume too small for the choice.
