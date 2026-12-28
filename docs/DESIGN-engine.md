# Design note: the command-line engine

Version 1, 2026-11-15. Status: agreed by the owner on 2026-11-15, including all eight
decisions in section 12. Nothing here is built yet.

The **engine** is the one program that mounts and dismounts volumes. The web pages, the
Dashboard tile and the event hooks all call it and contain no mount logic of their own
(CLI-1). This note covers what step 4 needs (mount and dismount one volume) and shows
where the later parts plug in.

Points marked **Decision** need a yes or no from the owner. Points marked **To test** are
assumptions that a small test on a throwaway volume must confirm before we rely on them.

## 1. Language: PHP

**Decision D1.** Write the engine in PHP rather than as a shell script.

- PHP ships with Unraid and the web pages are PHP anyway, so there is one language.
- PHP can start a program with a list of arguments and no shell in between. User input
  then cannot be misread as a command, which is what SEC-3 asks for. In a shell script
  this depends on getting the quoting right every single time.
- Reading the configuration and printing machine-readable output is built in.

The price: the engine is a little longer than a shell script would be.

## 2. Name and location

**Decision D2.** The command is called `vcmount`.

- The file lives in the plugin folder: `/usr/local/emhttp/plugins/veracrypt.mount/scripts/vcmount`.
- The package also places a link at `/usr/local/sbin/vcmount`, so typing `vcmount` in an
  SSH session works (CLI-3).

**Decision D3.** Confirm the plugin ID `veracrypt.mount` (it appears in every path below
and is hard to change later).

## 3. Commands

| Command | What it does |
| --- | --- |
| `vcmount list` | Lists the saved volumes and anything currently mounted. |
| `vcmount status <name>` | Shows one volume: locked, unlocked or mounted, and where. |
| `vcmount mount <name>` | Unlocks and mounts a saved volume. |
| `vcmount mount --file <path> --name <name> [options]` | Mount without saving (VOL-5). |
| `vcmount dismount <name>` | Stops the dependents, then dismounts and locks one volume. Not forced unless `--force` is given. |
| `vcmount dismount --all` | The same for every mounted volume. Used by the `unmounting_disks` hook. |
| `vcmount stop-dependents --all` | Stops the dependents of every mounted volume; the volumes stay mounted. Used by the `stopping_docker` hook. |
| `--within <seconds>` (with `stop-dependents --all` and `dismount --all`) | The hooks pass the time they have. The engine shortens grace periods and the wait before ending programs to fit, and leaves what no longer fits (a dependent running, a volume mounted) to Unraid, with a log line. A stop signal (SIGTERM, SIGINT, SIGHUP) only asks: the volume being worked on is finished first. The hooks run the engine under `timeout -k 15`, and on "busy" send `cancel-unlock --array-stop` on every retry before trying again (section 9a). The lock file is opened with close-on-exec, so a helper left running cannot keep it (audit S2). |
| `vcmount start-dependents --all` | Starts the dependents of every mounted volume in list order. Used by the `docker_started` hook after Docker was switched off and on (LIFE-4). |
| `vcmount cancel-unlock [--unlock-id <id> \| --array-stop]` | Writes the marker `/run/vcmount/cancel` (with `--array-stop` also `/run/vcmount/stop`, see section 9a) and nothing else; takes no lock. The marker holds the ID of the one unlock it is for: the page sends the ID it gave its own mount (16 to 64 hex characters, `--unlock-id`); without one (SSH, the array-stop hooks) the engine takes the ID of the running unlock from `/run/vcmount/unlocking`, and does nothing if none runs. A mount waiting for `cryptsetup` looks every half second and ends its own child only for its own ID (UI-8, review C3); a cancel written just before its mount took the lock is honoured, any other is removed. SIGINT, SIGTERM and SIGHUP end `cryptsetup` the same way. During the rest of a mount they are only noted (review C5): before the file system is mounted the volume is locked again and the mount ends as cancelled; after that, mount, share and dependents are finished (without the waits between dependents) and the engine then ends. `vcmount busy --json` adds `unlocking_for` (seconds since a running unlock was noted, first while it looks at volume files, then again when the password check begins; or null) and `unlock_id`. |
| `vcmount repair-shares` | Makes the SMB shares match the mounted volumes: adds missing ones, removes left-over ones (section 9b). |
| `vcmount options` | Lists the Unraid users and the Docker containers, for the web forms. Changes nothing. |
| `vcmount config` | Shows the saved settings as stored, with their revision (a SHA-256 fingerprint of the file, or `none`). Changes nothing. |
| `vcmount save-config [--revision <r>]` | Reads new settings as JSON on standard input, checks them with the same rules used when reading the file, and replaces the file in one step (Decision U1 in `docs/DESIGN-ui.md`). With `--revision` it refuses (code 3) when the file changed since it was read, so a change made in another browser tab is not overwritten unseen. It always refuses to rename or remove a volume that is mounted (decision D3, 2026-11-16), and to make a volume hidden while its file is open with TRIM (section 10b). |
| `vcmount busy` | Says whether another `vcmount` action is running. The web page uses it after a lost answer. A trim on its own does not count, as every other action goes first; one inside a dismount does. |
| `vcmount check` | Run once a minute by cron: stops dependents of locked volumes (DOC-6), then the idle lock (LIFE-8), section 10a, then TRIM in quiet moments (VOL-9), section 10b. `idle-check` is its earlier name. |
| `vcmount trim <name> [--start]` | Gives the free space of a mounted volume back to the disk (VOL-9), if switched on for it; section 10b. With `--start` it checks everything, does the work in the background and returns at once. |

`vcmount mount ... --over-http` is what the web page sends when the password came over
plain HTTP. It is refused (code 3) while the setting `require_https` is on (UI-5).
`vcmount list --json` also returns the plugin's settings.

Options for an unsaved mount: `--read-only`, `--hidden`, `--keyfile <path>` (repeatable).
For a saved volume these come from the configuration.

Every command accepts `--json`, which prints the result in a machine-readable form (JSON)
for the web pages. Without it the output is plain text for people.

Dependents and the forced dismount are in section 9a, shares in section 9b.

**Result codes.** Each run ends with a number that tells the caller what happened:

| Code | Meaning |
| --- | --- |
| 0 | Done. |
| 1 | Wrong usage or a fault in the configuration. |
| 2 | The volume could not be unlocked (wrong password, PIM or keyfile). |
| 3 | Refused by a safety check (see section 7). Nothing was changed. |
| 4 | The filesystem could not be mounted (dirty, or not NTFS/exFAT). The volume was locked again. |
| 5 | Dismount aborted because the volume is busy. It stays mounted. |
| 6 | Another `vcmount` action is still running. |
| 7 | The volume is mounted, but a dependent could not be started. |
| 8 | The volume is mounted, but its SMB share could not be added. |

## 4. How secrets travel

The engine **never reads the password itself**. It starts `cryptsetup` and lets it read
directly from the engine's own standard input:

- Typed over SSH: `cryptsetup` asks for the password on the terminal, without showing it.
- From the web page: the page starts `vcmount` (without a shell) and writes the password
  into its standard input. It goes straight through to `cryptsetup`.

So the password is never in a command line, an environment variable, a file or the
engine's memory (SEC-1). This is the method that worked in test 1.

- **Keyfiles:** only the *path* is handed to `cryptsetup` as an argument; `cryptsetup`
  reads the file itself. The path of a saved volume is not a secret (KEY-3). For an
  unsaved mount the path is briefly visible in the server's process list to anyone with
  root. I think that is acceptable, since root can see the mount anyway.
- **PIM:** `cryptsetup` can either take the PIM as an argument (not allowed by SEC-1) or
  ask for it after the password. **To test:** that the second way works through
  standard input (this is deferred test 4). Until then the engine supports password and
  keyfiles only, which covers the real volumes.

**No added waiting time after a wrong password** (decided 2026-11-15; SEC-5 dropped).
The engine adds no delay of its own. Each attempt still takes as long as `cryptsetup`
needs to check a password, which VeraCrypt makes slow on purpose; that is the real
protection against guessing.

## 5. Configuration

**Decision D4.** One file on the flash drive:
`/boot/config/plugins/veracrypt.mount/volumes.json`. This is where Unraid plugins keep
their settings so they survive a reboot.

- Format JSON (a common plain-text format), because a volume has an *ordered list* of
  dependents, which Unraid's simpler settings format cannot express well.
- Per volume: name, display name, path of the volume file, mount location, read-only,
  hidden, TRIM (`trim`), key source (ask / keyfile paths), and later share settings and
  dependents.
- **No secrets, ever** (KEY-5, SEC-4).
- The file is written **only when the user saves settings** in the web page. Mounting and
  dismounting never write to the flash drive.
- A volume **name** may contain only letters, digits, `-` and `_`, at most 32 characters.
  The name is used for the mount point and later for the share name.

## 6. State comes from the live system

The engine keeps no "what is mounted" file (LIFE-7). It asks the system each time:

- An unlocked volume shows up as a device named `/dev/mapper/vcm-<name>`. The prefix
  `vcm-` marks it as ours; the engine never touches a device without it.
- A volume with a cipher chain (AES-Twofish-Serpent) has helper devices below it,
  `vcm-<name>_1` and `vcm-<name>_2`. A device of ours that another one of ours stands
  on is such a helper and is not listed (2026-12-27).
- While a volume is unlocked, the file shown is the one really open, even if another
  path was saved meanwhile (2026-12-27).
- The system's mount table (`/proc/mounts`) shows whether and where that device is mounted.

A volume is therefore in one of three states: **locked**, **unlocked** (device exists,
not mounted; only seen after a failure) or **mounted**. This stays correct after a crash
or a plugin update, and it also shows unsaved volumes without storing anything.

## 7. Mount, step by step

1. Take the lock (section 9).
2. Check the name. Resolve the path of the volume file and check it is an ordinary file.
3. Safety checks; refuse with code 3 if any fails:
   - the volume is already unlocked or mounted;
   - the volume file is already in use as a device on the server;
   - the mount point exists and is not an empty folder;
   - **(VOL-7, Decision D5)** a network client has the volume file open right now,
     according to Samba's own list of open files. This guards against mounting on Bob
     and on Windows at the same time.
4. Unlock: `cryptsetup tcryptOpen --veracrypt <file> vcm-<name>`, plus `--readonly`,
   `--tcrypt-hidden` and `--key-file` as configured, and `--allow-discards` for a volume
   with TRIM on (never when hidden or read-only). Wrong password: stop with code 2.
5. Ask the system which filesystem is inside. If it is neither NTFS nor exFAT: lock
   again, stop with code 4.
6. Create the mount point and mount it with the options in section 8. If that fails
   (for example the volume is dirty): remove the mount point, lock again, stop with
   code 4 and explain the repair (FS-5). The engine never uses the "force" option.
7. Write one log line, add the share (section 9b), start the dependents (section 9a).

Whatever goes wrong, the engine undoes its own steps, so a failed mount leaves the
volume locked.

## 8. Mount options

- NTFS: kernel driver `ntfs3` (worked in test 1). exFAT: kernel driver `exfat`
  (**To test**, deferred test 2).
- Always: `nosuid,nodev` (programs inside the volume get no special rights) and
  `uid=99,gid=100` (files appear owned by `nobody:users`, the Unraid convention). **(FS-4)**
- Read-only volumes: additionally `ro`, and `cryptsetup` opens them read-only too.
- Never `discard`, also not with TRIM on (section 10b).
- **Decision D6 (FS-3).** `windows_names` on by default for NTFS: refuses file names that
  Windows cannot handle. **To test** that Unraid's `ntfs3` accepts the option.

**Decision D7, ownership (finding from test 1).** Files created on Bob keep the Linux
owner of whoever created them; only files created on Windows appear as `nobody:users`.
My proposal: accept this for version 1 and do not try to rewrite ownership.

- Files written over the network share will be made to belong to `nobody` by the share
  settings (as Unraid's own shares do), so normal use is unaffected.
- A container that writes as another user leaves files owned by that user, the same as
  on any Unraid share.
- We look at it again when sharing is built, with a practical test.

## 9. Dismount, step by step

1. Take the lock.
2. Without `--force`: if a Samba worker holds a **file** below the mount point open (a
   document, a video), stop with code 5 before changing anything. Removing the share
   would otherwise drop that file without asking (added 2026-11-27).
3. Remove the share (section 9b), so network clients that only look into folders let
   go, then stop the dependents (section 9a). Then, without `--force`, free the space of
   a volume with TRIM on if that is worth it, for up to 20 seconds (section 10b).
4. Dismount, plainly. Never "lazy", and not forced unless asked (LIFE-5). The short
   retries that wait for Samba's workers run only when a share was closed while Samba
   runs (not at array stop, when Samba has stopped).
5. If the volume is busy: list which programs hold it open, stop with code 5. The
   volume stays mounted and usable; without force, its share is added again and its
   dependents are started again (audit 2026-11-27c B2), except while the array or
   Docker is being stopped. With `--force`, see 9a.
6. Remove the empty mount point, then lock: `cryptsetup close vcm-<name>`.
7. Write one log line.

Dismount works from any state, so a volume left **unlocked** after a failure can be
locked with the same command.

## 9a. Dependents and the forced dismount (added 2026-11-15)

Compose stacks as dependents (DOC-10, 2026-12-10) are described in
`docs/DESIGN-stacks.md`: entries `{"stack": <project>}` next to `{"container": <name>}`,
handled by `stack_start`/`stack_stop` with a generic and a Compose Manager Plus backend.

**Configuration.** A saved volume has an ordered list `dependents`. Each entry has
`container` (the name of the Docker container), `grace` (seconds it gets to stop by
itself, default 10) and `delay` (seconds to wait after starting it, default 0). An entry
with `stack` instead of `container` is a Compose stack (DOC-10, default grace 30).

**On mount (DOC-3).** After the volume is mounted, the dependents are started in list
order. One that fails does not hold back the others; the volume stays mounted and the
result is code 7.

**On dismount (DOC-4, DOC-5).** Before the volume is dismounted, the dependents are
stopped in reverse order with `docker stop` and their grace period. Docker kills a
container that has not stopped by then. The engine reports and logs each kill.

**Forced dismount (LIFE-5).** Only with `--force`, and only after the plain dismount
has failed:

1. Programs on the server that hold the volume open get the stop signal and 10 seconds,
   then are killed. Programs inside a container are not killed one by one: their
   container is stopped with `docker stop` (audit 2026-11-27c S3). The plain dismount
   is tried again.
2. If the volume then cannot be locked because a container that is not a dependent
   still has a folder of it, that container is stopped with `docker stop` (10 seconds,
   then killed) and locking is tried again.

**At array stop (LIFE-1, LIFE-10).** Two hooks call the engine. `stopping_docker` runs
`vcmount stop-dependents --all` and takes at most half of Unraid's shutdown time-out.
`unmounting_disks` runs `vcmount dismount --all --array-stop` and takes at most a
quarter. With `--array-stop` the dismount is forced unless the configuration file says
`"settings": {"force_at_array_stop": false}`. When a hook finds another action
running (code 6), it calls `vcmount cancel-unlock --array-stop` on every retry: that
cancels a running unlock and writes the time to `/run/vcmount/stop`. The minute
check and the dependents' start delays look at it every second and give way, so they
cannot hold the lock through an array stop (audit 2026-11-27c S1).
A forced `dismount --all` works in two rounds (S1.4): first every volume without
force, so the free ones are done at once; then one look through all processes finds
what holds the volumes still in use, their programs get the stop signal together with
one shared wait, their containers one `docker stop`, and only then is each of them
dismounted with force. Three busy volumes take about as long as one: in the test
(`scripts/forcealltest.sh`, programs that ignore the stop signal, 22 seconds) all
three were locked after 18 seconds, where the one-by-one way left the third mounted.
`VCMOUNT_TRACE=1` prints the timing of each step on standard error.

**Notifications (LIFE-9).** Faults go to Unraid's notifications as well as the system
log, with the same text: a dependent that could not be started or stopped or was
killed, an aborted dismount, a forced dismount. Also when the disk of a mounted volume whose
file can still grow is nearly full (`note_low_disks()`, from the minute check, for every saved
volume; at most once a day per volume while it is mounted). Never for a volume that is not saved.
Not built yet: notifications for failed mounts; they come with automount.

The engine refuses to force when the command itself was started from inside the volume.
A "lazy" dismount is never used. Network clients are disconnected by removing the
share (section 9b). **To test** (part 4 of the Docker step): all of this section on a throwaway
volume and a throwaway container.

## 9b. SMB shares (added 2026-11-16)

**Configuration (SHR-1, SHR-2).** A saved volume may have a `share` entry:

```json
"share": { "export": "yes", "users": { "alice": "read-write", "guest-user": "read-only" } }
```

No `share` entry means no share. The share is named after the volume (`\\Bob\<name>`).
It works like Unraid's own "Private" share security (decided 2026-11-16): only the users
listed may connect, each `read-write` or `read-only`; at least one is required. Guests
never get access, so Unraid's "Public" and "Secure" levels are not offered: they would
let anyone on the network read the decrypted data. `export` is `yes` or `hidden` (hidden
from network browsing), as Unraid's "Export: Yes / Yes (hidden)". A volume that is
mounted read-only gives nobody write access. An unsaved volume (VOL-5) is never shared.

**How (SHR-3).** Unraid's own `/etc/samba/smb.conf` includes
`/etc/samba/smb-unassigned.conf`, which belongs to Unassigned Devices. The engine keeps
one file per share in `/etc/samba/veracrypt-shares/<name>.conf` and adds one line
`include = <that file>` to `smb-unassigned.conf`. Unassigned Devices keeps such lines as
long as the file exists (spec, test 10). Everything is in RAM; a reboot clears it, and
the share is added again when the volume is mounted.

**The share file.** `path` is the mount location; `valid users` all listed users;
`read only = yes` with `write list` naming the read-write users (left out when the
volume is mounted read-only); `browseable = no` when hidden; `guest ok = no`. Files are
written as `nobody:users` (`force user = nobody`, `force group = users`), as Unraid's
own shares do. That is also needed to write at all: the volume's files appear as owned
by `nobody` with no write right for other users. The file ends with `[global]`, as
Unassigned Devices does.

**Adding (after mounting).** Checks first: SMB is turned on in Unraid, every user exists,
and no other share has the same name (Samba ignores upper and lower case; the list comes
from `testparm -s`). Then write the file, add the include line, run
`smbcontrol all reload-config`. If a check fails the volume stays mounted, nothing is
written, and the result is code 8.

**Removing (before dismounting).** Delete the file, remove the include line, reload,
then `smbcontrol all close-share <name>`, which disconnects clients that are still
connected. A share that cannot be removed cleanly is logged; the dismount goes on.

**Writing `smb-unassigned.conf`.** The engine reads it, adds or removes only its own
line, writes the result to a temporary file next to it and renames that over the
original, so the file is never half written. Unassigned Devices takes no lock, so if
both write in the same instant one change can be lost; `vcmount repair-shares` puts
things right and the web page can call it when it loads.

**Open files (VOL-7).** Before unlocking, the engine asks Samba for its list of open
files (`smbstatus -L --json`). If the volume file is open from the network, the mount is
refused with code 3. The `/mnt/user/...` and `/mnt/<disk>/...` paths of one file count
as the same file. If Samba is running but cannot be asked, the mount is refused too.

## 10. Safeguards

- **Lock.** Only one `vcmount` action that changes something runs at a time. A second
  one stops at once with code 6 rather than queueing up. `list` and `status` need no lock.
  Only a trim is asked to stop, and the lock waited for (section 10b).
- **Time limits.** Each program the engine starts has a time limit, so the engine cannot
  hang forever. This matters for the event hooks, because Unraid waits for them (test 8).
- **Log.** To Unraid's system log, under the name `veracrypt.mount`. Events only:
  mounted, dismounted, failed, refused, with the volume *name*. Never a password, never
  a file name from inside a volume (PRIV-1). For an unsaved volume the engine logs
  nothing at all (VOL-5, PRIV-2). Limit: the system itself may still note that "a
  device" was mounted; the engine cannot prevent that.
- **No header changes.** The engine only ever calls `cryptsetup` to open, close and show
  status (SEC-7).

## 10a. Minute check: idle lock (LIFE-8) and dependents of locked volumes (DOC-6), added 2026-11-27

First the dependents: a container listed as a dependent of a saved volume runs, and every
volume it belongs to is locked. `docker ps` names only (Docker answers from memory, no
disk is read), without the lock and with a 10-second limit, so a hanging Docker service
never holds up a mount. Only if something has to be stopped is the lock taken and the
state looked at again; then the container gets `docker stop` with its grace period and a
notification. The folder Docker made for it is removed when it holds nothing but empty
folders (only under `/mnt/addons/`); otherwise the notification asks to move or delete
what is there. Then the idle lock:

A saved volume may carry `"idle_lock": <minutes>` (5 to 1440); without it the volume is
never locked for being idle. Unraid's cron runs `vcmount check` once a minute (the
plugin installs `/boot/config/plugins/veracrypt.mount/veracrypt.mount.cron` and runs
`update_cron`; removal takes it away again). Each run:

1. Stops at once if no volume has an idle lock time or TRIM on, if the array is not started
   (`mdState` in `var.ini`), or if another action holds the lock (it never waits).
2. Reads, per mounted watched volume, the kernel's counts of completed reads and writes
   (`/sys/block/dm-N/stat`, fields 1 and 5). If they changed since the last run, or the
   volume was mounted anew (another `dm-N`), the idle time starts again. Every access
   counts, from the share, a dependent or a program. Reads answered from Linux's memory
   cache do not reach the device and are not counted; writes always arrive.
3. When the time is up, looks for what would keep a dismount without force from working:
   programs holding the volume open (`holders()`), except that a Samba process counts
   only with a regular file open (Samba keeps every connected client inside the share's
   folder, so a connected drive alone does not hold it), and containers using it that
   are not its dependents. If there are any, the volume stays mounted, with one
   notification until it is used again.
   A volume with TRIM on is first trimmed, if that is worth it, and locked by a later run
   (section 10b).
4. Otherwise dismounts it as `vcmount dismount` does (share, dependents in reverse,
   unmount, lock), never forced, and sends a normal notification. If that fails, the
   dismount's own message is logged and the next try waits a full idle time.

Runtime files live in `/run/vcmount/` (mode 0700, checked to be a real folder owned by root, not a link, before every use; audit S12):
`lock`, `cancel`, `unlocking`, `idle`, `idle-error`, `stray`, `stop`, and for TRIM
`trimmed`, `trimming`, `yield` (section 10b). `linked` (JSON, saved volumes only) says for a volume
whose saved path is not the one the kernel names where that path led when it was mounted, so that
`shown_file()` need not follow it again: the list must not wait for a disk that does not answer.

The state (device, counts, since when, notified) is kept in `/run/vcmount/idle`,
in RAM, written and read like the other marker files (never through a link). `list
--json` adds per volume `idle_lock`, `locks_in` (whole minutes left as the last check
saw it, null if not watched yet) and `idle_blocked`; whole minutes, so the pages, which
draw again only on a change, are not redrawn every few seconds.

Cron sends the check's output nowhere, so a failure would go unnoticed and volumes
would quietly stay mounted. The first failure is logged and sent as an alert, later
ones are not while `/run/vcmount/idle-error` exists, and the first run that works
again says so and removes it. "Busy" is not a failure. A syntax error in the engine
itself cannot be reported this way; the release workflow refuses those (`php -l`),
as `scripts/deployweb.sh` does for the fast loop.

## 10b. Giving free space back to the disk: TRIM (VOL-9), added 2026-12-27

What it does and why is in `docs/DESIGN-trim.md`; this is where to find it. The code is in
`scripts/trim.php`: constants and functions only, loaded by `vcmount` and useless without
it. Both files must always be installed together.

**The three callers.** All hold the engine's lock and end in `trim_volume()`:

| Caller | When | Time |
| --- | --- | --- |
| `trim_when_quiet()`, from the minute check | No reads or writes for 180 seconds and worth it. Volumes whose idle lock is due come first, Btrfs last and on its own | 45 seconds for all volumes, a Btrfs volume 600 |
| `trim_at_dismount()`, from `do_dismount()` | After the dependents have stopped, if worth it and nothing holds the volume (`holders()`). | 20 seconds, for `dismount --all` together; also for the idle lock's own dismount. Never with `--force`, `--array-stop` or `--within` |
| `command_trim()`, `vcmount trim` | At least 1 MB can be freed | 600 seconds; the next one goes on from there |

A trim that fails never fails the dismount or the minute check. After one, the minute check
leaves the volume alone for 25 hours (`TRIM_LATER`, longer than `IDLE_MAX`). The first volume
of a check, one due for locking if there is any, always gets at least half of the 45 seconds,
so a slow check takes up to about 75. `trim_volume()` itself refuses a file system that is not in
`TRIM_FILESYSTEMS`. For such a volume (FAT32, NTFS) `do_mount()` also makes the unlocked device
refuse all trims, whoever sends them, before it is mounted (`trim_shut_off()`).

**Hidden volumes.** TRIM and `hidden` for the same file exclude each other, in one saved volume
and across two. `save-config` refuses, naming both. In a file changed by hand `check_config()`
takes TRIM as off for that file, and the next save from the page writes it so. It compares only
the paths (`same_file()`), as every action reads the settings, the array stop included.

Everything the paths do not show is found by looking at the files (`same_volume_file()`: device,
inode and size, the path without links, the place in the share, and the same path on two disks of
which one is gone). `look_at_files()` does it for all files of an action at once, each in a
program of its own that is left behind if it does not answer. `file_looker()` holds the one time
limit for all looks of an action: 20 seconds (`LOOK_TIMEOUT`), 5 in the minute check and for
`trim --start` (`LOOK_QUIET`); a stop, and at a mount Cancel, ends the wait. No answer is `unknown`: no TRIM,
but with words of its own and the reason `no_answer`, and in the minute check another try at the
next check (`TRIM_BUSY`). It is asked, always under the lock:
when TRIM or `hidden` is newly saved (`refuse_trim_on_hidden()`, also against volumes that are
open), before `--allow-discards` is given and at the start of every trim (`hidden_twin()`, in
`command_mount()` and `trim_pass()`). A volume refused at the mount is mounted without discards,
with a log line, `trim_note` in the answer and `trim_state` `hidden` or `no_answer`. `looks_hidden()`
tells an open hidden volume by its size: cryptsetup makes the device as large as the header says,
and an ordinary one is smaller than its file by exactly 512 sectors, or 1 in old TrueCrypt files.
`file_in_use()` compares the same way, in every mount: it takes 5 seconds at most, looks at nothing
if the paths decide, and does not count a file that does not answer. The unlock is noted in
`unlocking` before the first look, so `cancel-unlock` and `busy` know it from then on. An unsaved mount with `--hidden` is
refused (3) if a saved volume with the same file has TRIM. A mounted volume whose saved path now names another file is not trimmed
(`next_mount`): the hidden volume may be in the file that is open. And `save-config` refuses (3)
what becomes hidden by this save while its file is open on a device that accepts discards
(`refuse_hidden_in_open_file()`): it compares the loop device's file and asks the device, not the
setting, because Unraid's own TRIM schedule reaches the device until it is dismounted.

**Files in `/run/vcmount/`** (JSON, written like the other marker files):

- `trimmed`: what is remembered per volume. `dm` (the unlocked device it belongs to),
  `next` (where the next slice starts), `left` (bytes the last complete pass could not
  free), `at` and `freed` (when it ended and what it freed), `so_far` (what the pass under
  way has freed), `worked` (a trim has freed something on this device), `why` (`disk`: the
  disk gives nothing back; `hidden`: refused at the mount), `low` (the disk is nearly full; also without TRIM), `told` (when that was last notified), `later` (until when the
  minute check leaves it alone after a trim that did not work) and `busy` (tries in a row
  that found the volume in use). Removed when the volume is locked.
- `trimming`: exists only while a trim runs. `name`, `pid`, `start` (when that process
  began, so that a file left by a killed engine is recognised), `alone` (false inside a
  dismount) and `percent`.
- `yield`: written by an action that wants the lock: its process number and start time.

**Giving way.** When `take_lock()` finds the lock taken, it looks up to 3 times, a tenth of
a second apart, for a running trim. Without one it stops with code 6. With one it writes
`yield` and tries the lock every tenth of a second, for at most 10 seconds and only until no
trim has been seen for 1 second. The trim looks for `yield` and for stop requests between its
slices and, through `run()`'s `$give_way`, while `fstrim` runs, and ends it. The minute check
and `vcmount trim` call `take_lock(false)` and never ask. Signals are only noted during a
trim, so that it always removes its mark.

**`list --json`** adds per volume:

| Field | Meaning |
| --- | --- |
| `trim` | Switched on in the settings |
| `trim_state` | `on`, `working`, or why nothing is freed now: `off`, `read_only`, `filesystem`, `next_mount` (unlocked before it was switched on, or before another file was chosen), `hidden` (at the mount its file might have held a hidden volume), `no_answer` (at the mount a disk did not answer, so that could not be ruled out), `disk`, `parity` |
| `trim_percent` | How far a running trim is, null for Btrfs |
| `on_disk_bytes`, `can_grow_bytes` | What the file takes up on the disk, and the rest of its size; null unless mounted |
| `freeable_bytes` | What a trim could free, less what the last pass could not; null unless mounted with TRIM on |
| `trim_last` | `at` and `freed` of the last result since the volume was unlocked, or null |
| `low_disk` | The disk is nearly full and the file could outgrow it; worked out by the minute check. On anything but this server's own disks (`may_not_answer()`), sizes are asked for by a program with a limit of 3 seconds, and left out if there is no answer |

**`trim --json`** answers `freed_bytes`, `done` (got to the end) and `gave_way` (stopped for
somebody else). It is refused with code 3 and `details.reason`: a `trim_state` from above, or
`locked`. `check --json` adds `trimmed`, the names of the volumes with space freed.

**Tests:** `bash scripts/localtest.sh trim` on the development PC (WSL), and
`bash scripts/trimtest.sh engine` on the server.

## 10c. Formatting a volume without a file system (FS-7), added 2026-12-28

What it does and why is in `docs/DESIGN-format.md`. The code is in `scripts/format.php`,
loaded by `vcmount` like `trim.php`. `do_mount()` calls `check_formattable()` when `blkid` finds
nothing, and `make_filesystem()` as the last step before mounting, after the checks for
network clients and a cancel. An answer that offers formatting has `details.reason`
`no_filesystem` with the size and the file systems that fit.

## 11. Not in this note

Designed when their step comes: automount with
a keyfile, notifications, hidden-volume and PIM details, opening the file
by its disk path (VOL-8).

## 12. Decisions (all agreed 2026-11-15)

| No. | Question | Agreed |
| --- | --- | --- |
| D1 | Language of the engine | PHP |
| D2 | Command name | `vcmount` |
| D3 | Plugin ID | `veracrypt.mount` |
| D4 | Configuration as one JSON file on the flash drive, written only when settings are saved | Yes |
| D5 | VOL-7: refuse to mount while a network client has the volume file open | Yes |
| D6 | FS-3: `windows_names` on by default | Yes, if the test passes |
| D7 | Ownership of files created on Bob | Accept for version 1, revisit with sharing |
| D8 | CLI-1 to CLI-3, LIFE-7 and FS-4 as written in the spec | Confirm |
