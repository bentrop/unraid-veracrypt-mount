# VeraCrypt Mount for Unraid

An Unraid plugin that unlocks and mounts **VeraCrypt volumes** (container files stored
on your shares) with the `cryptsetup` that Unraid already includes. Mounted volumes can
be shared over SMB, and Docker containers that keep their data on a volume can be
started after it is mounted and stopped before it is dismounted. Volumes are
dismounted cleanly before the array stops or the server shuts down.

The volumes stay ordinary VeraCrypt volumes: you can still open them with VeraCrypt on
Windows, just not on both at once.

> **Status: beta.** Feature-complete, tested thoroughly and audited, but used on few
> servers so far. Try it with a copy of a volume first, and keep backups. An XFS volume and
> its copy cannot be mounted at the same time (they share a file system ID); the plugin
> says so and refuses the second. Btrfs copies can.

## Screenshots

The Volumes tab: shares, dependent containers and stacks, usage, how much a volume file
really takes up, and the time left before an idle volume is locked.

![The Volumes tab](docs/images/volumes-tab.png)

Each volume has its own settings: what unlocking needs, lock when idle, TRIM, who may use
the share, and what runs only while the volume is mounted.

<img src="docs/images/edit-volume.png" width="720" alt="The settings of a volume">

The information window shows the details, what TRIM has freed, and frees more at once.

<img src="docs/images/volume-info.png" width="560" alt="The information window of a volume">

Mounting a volume that needs a PIM and a keyfile.

<img src="docs/images/mount-dialog.png" width="440" alt="The mount dialog">

The Dashboard tile and the section on the Main page, each with a lock that mounts and
dismounts.

<img src="docs/images/dashboard-tile.png" width="600" alt="The Dashboard tile">

![The section on the Main page](docs/images/main-page.png)

## Features

- **Volumes tab** (Settings › User Utilities › VeraCrypt Mount): your saved volumes
  with their share, dependents and usage; mount, dismount and edit; **Mount all**,
  **Dismount all**; **Mount a file once** for a volume that is not saved and leaves no
  trace in the plugin's settings or log.
- **Per-user SMB shares** in the manner of Unraid's "Private" shares: each user gets
  no access, read-only or read/write; the share can be hidden from network browsing.
- **Dependents:** containers and Docker Compose stacks that run only while their
  volume is mounted. They start in the order you set and stop in reverse, each with its
  own grace period before it is stopped by force. A dependent started while its volume
  is locked (by hand or by Docker) is stopped again within a minute, so it cannot write
  into the empty mount folder. Stacks work with any compose tool through Docker; with
  Compose Manager Plus they get full support (stacks recreated if needed, its "wait until
  healthy" setting, its page kept up to date).
- **Safe dismount:** before the array stops or the server shuts down, the dependents
  are stopped and every volume is dismounted. A normal dismount never takes a volume
  away from a program or a computer that still uses it: with a file open over the
  network it stops before changing anything; with a program on the server it stops,
  says who holds it, and gives the volume back its share and the dependents it had just
  stopped. You can then force
  it (one confirmation, which names what forcing ends). At array stop force is on by
  default, so a busy volume cannot hold up the stop.
- **Protection against double use:** a volume is not mounted while a computer has its
  file open over a Windows share (SMB), because mounting it on the server and on
  Windows at the same time destroys it. NFS clients are not checked.
- **Lock when idle** per volume: dismounted after a chosen time (5 minutes to a day)
  without reads or writes, as VeraCrypt's own auto-dismount. A file open over its share
  or a program or other container using it keeps it mounted; its own dependents do
  not. The pages show the time left.
- **Free space given back (TRIM)** per volume: the volume file shrinks on the disk when you
  delete files inside the volume. Off by default; read
  [the section below](#giving-free-space-back-trim) before you switch it on.
- **Read-only switch** per volume, which also limits its share to read-only.
- **Dashboard tile** and an optional **section on the Main page**, each with a lock
  that mounts and dismounts; the Main page section also opens a mounted volume in
  Unraid's file manager.
- **`vcmount`**, a command-line tool for SSH, which is also the engine behind the
  pages. Run `vcmount help` for its commands.
- **Warning for File Activity:** if that plugin is installed and would record the
  names of files on your saved volumes, the Volumes tab shows the one exclusion line to
  add.

## Requirements and limits

- Unraid **7.4** or newer.
- VeraCrypt volumes opened with a **password** and/or **keyfiles**, optionally with a
  **PIM**, including **hidden volumes**, with **FAT32, exFAT, NTFS, ext2/3/4,
  XFS or Btrfs** inside. FAT32, exFAT and NTFS also open in VeraCrypt on Windows; ext4,
  XFS and Btrfs keep Unix owners and permissions, which containers need, but open only
  on Linux. VeraCrypt on Windows creates only the first three. For XFS, Btrfs or ext4,
  choose the file system **None** there: when you mount the volume, the plugin offers to
  format it. It does so only if the volume looks empty, and a hidden volume in the same file
  would be destroyed.
- **TrueCrypt volumes** (VeraCrypt's predecessor) should open the same way: the unlock
  recognises both formats by itself. Tested only with cryptsetup's official TrueCrypt
  sample volumes, not yet with a real TrueCrypt volume holding files. Not supported:
  volumes from TrueCrypt before 5.0 that use a cipher cascade in CBC mode or Blowfish,
  which the Linux kernel cannot open. TrueCrypt protects the password far more weakly
  than VeraCrypt: better copy its files into a new VeraCrypt volume. (VeraCrypt up to
  version 1.25.9 can also convert one in place: Volumes > Change Volume Password, with
  "TrueCrypt mode" ticked; later versions dropped TrueCrypt mode.)
- Not built yet: mounting automatically at array start.
- A Compose stack started by another tool than Compose Manager Plus is started and
  stopped through its existing containers only: after `docker compose down`, start it
  once in that tool before mounting.
- **Hidden volumes:** on Linux nothing protects a hidden volume while its outer volume is
  written to, so mount the outer one read-only. See [Hidden volumes](#hidden-volumes).
- FAT32, exFAT and NTFS have no Unix file permissions, so some containers (databases
  especially) will not run from them; use ext4, XFS or Btrfs for those. exFAT has no journal and is the more fragile
  choice after a power cut.
- On ext4, XFS and Btrfs a new volume's top folder belongs to `root`, so its share
  cannot write at first. After mounting, the page asks whether to let the share write
  (only the top folder is changed); the volume's information window offers the same,
  plus **Fix permissions…** for everything inside (Unraid's New Permissions).
- Volumes cannot be created or their passwords changed here; use VeraCrypt for that.
- By default a volume is mounted at `/mnt/addons/<name>`, outside your shares.
  Mounting it into a folder of a share is possible, but then everything that walks
  that share (backups, indexers, activity loggers) also walks into the decrypted data.

## Hidden volumes

A hidden volume lies in what looks like the free space of another volume, the outer one.
Nobody can tell from the file that it is there, and neither can this plugin. So:

- **Mount the outer volume read-only.** VeraCrypt on the desktop can protect the hidden
  volume while you write to the outer one; Linux cannot. The plugin warns you if one of
  your saved volumes opens the hidden volume in the same file.
- **Never switch on TRIM** for a file that holds one: it would be destroyed (see below).
- **To leave no trace, use Mount a file once.** A saved volume records in the plugin's
  settings, on the flash drive, that its file holds a hidden volume. A file mounted once is
  neither saved nor logged.
- **Beware of snapshots and old copies.** Whoever can compare the volume file at two points in
  time (ZFS or Btrfs snapshots, or backups with older versions) sees which parts have changed.
  Changes in what should be free space point to a hidden volume.

## Giving free space back (TRIM)

Normally a volume file never shrinks: delete 50 GB inside a volume, and its file takes up as
much of the disk as before. With TRIM switched on, the file gives that space back. It still
shows its full size, but takes up only what is really in it.

It works for both kinds of volume file that VeraCrypt creates. A **dynamic** file starts small
and grows; a normal one has its full size from the start and shrinks at the first trim, by
everything that was never used. After that there is no difference on the disk.

> **File systems: ext2/3/4, XFS, Btrfs and exFAT. Not NTFS yet, and not FAT32.**
>
> - **NTFS** is unlikely to be safe before **Linux 7.2.13 or 7.3** (Unraid 7.4 has Linux 6.18).
>   The present NTFS driver destroys data when it gives space back; those versions have a new
>   one. Once Unraid ships it, NTFS will be tested here again.
> - **Need the volume on Windows, too?** Choose **exFAT** for a new one: it works with this
>   today.

**Switch it on** per volume: Edit › Mount options › **Give free space back to the disk
(TRIM)**. For a mounted volume it starts with the next mount. After switching it **off**,
dismount the volume once: until then the open volume still accepts Unraid's own TRIM.

> **Never switch it on for a file that also holds a hidden volume. The hidden volume would
> be destroyed,** because it looks like free space. The plugin refuses TRIM if one of your
> saved volumes opens the hidden volume in the same file. It recognises that file by any path
> or link, but not a copy of it. If you never told it about a hidden volume, it cannot warn
> you.

**When it works.** By itself, only when it is worth it (1 GB, or a tenth of a smaller
volume, but at least 64 MB), and without a schedule:

- in the background, when nothing was read or written for 3 minutes;
- when you dismount, for up to 20 seconds; the rest follows another time. Never at a forced
  dismount or an array stop;
- at once, when you press **Free space now** in the volume's information window (or run
  `vcmount trim <name>`), for up to 10 minutes. The next time goes on from there; only
  Btrfs starts again.

Mounting, dismounting and an array stop go first. A file on the array waits for a running
parity check.

**What to know before:**

- **Privacy:** anyone with access to the disk can then see how much of the volume is in use,
  and where. They still cannot read it.
- **Full disk:** the file can grow again up to its full size. If its disk is full by then,
  **what you are writing to the volume at that moment can be lost**, even if the program said it
  was saved. Older files normally survive, but the volume may become read-only. Then make room on
  that disk, dismount and mount again, and check the last files. The file cannot continue on
  another disk of the array. This applies to every dynamic VeraCrypt file, with or without TRIM.
  While a saved volume is mounted and its disk is nearly full (less than 5 % or 5 GB free), the
  page warns and Unraid sends a notification.
- **Copying or moving** the volume file can fill its holes again, so that it takes up its full
  size, for example when it is copied over the network. The next trims free the space again.
- **Snapshots** (ZFS or Btrfs) keep the old content of the file. The space is free only after
  the snapshots that hold it are deleted.
- **Unraid's own TRIM schedule** (Settings › Scheduler) also covers XFS and Btrfs volumes that
  are mounted at that moment and have this switched on, even during a parity check. That is
  harmless. It does not reach locked volumes or other file systems, never touches a volume
  without this setting, and you do not need it for this.

**Known limits:**

- While a large Btrfs volume is trimmed or **Free space now** runs, "Lock when idle" waits
  for other volumes too, for at most 10 minutes.
- Very short use of a volume in the middle of a trim may go unnoticed by "Lock when idle",
  which may then lock it too early. A volume with a file open is never locked.
- The 20 seconds when dismounting are no hard limit if the disk hangs or much is still
  waiting to be written.
- FAT32 is left out because Linux's driver can damage a file that is written during a trim.
  It would be possible while dismounting. If you need it, please
  [open an issue](https://github.com/bentrop/unraid-veracrypt-mount/issues).

## Install

In Unraid, open **Plugins › Install Plugin**, paste this address and click **Install**:

```
https://raw.githubusercontent.com/bentrop/unraid-veracrypt-mount/main/plugin/veracrypt.mount.plg
```

Then open **Settings › User Utilities › VeraCrypt Mount** and add a volume: a name and
its file are enough to start.

**What runs in the background:** the plugin adds one job that runs every minute as
root (`vcmount check`). It locks volumes that were idle for their set time, stops
dependents that run while their volume is locked, and gives free space back for volumes
that have this switched on; with nothing to do it only reads a few files. At array start,
array stop and shutdown, three small hook scripts start and stop the dependents and
dismount the volumes.

**Updates** keep mounted volumes mounted. **Uninstall** through the Plugins page: it is
refused while any volume is unlocked or mounted (dismount them first; nothing is
changed). Your list of volumes stays in
`/boot/config/plugins/veracrypt.mount/volumes.json`, so a reinstall picks it up
again.

## Security and privacy

- **The password** travels from the browser to `cryptsetup` in the body of one request
  and then on standard input only. It is never stored, never put into a command line,
  a file, a log or a notification. The plugin keeps no password on the server. A PIM
  takes the same way, right after the password; keyfiles are stored only as paths.
- **HTTPS:** the setting **Require HTTPS to mount** is **on by default**. While it is
  on, a page opened over plain HTTP offers no password field at all, because over
  plain HTTP the password would cross your network unencrypted. If you use Unraid
  without HTTPS, switch the setting off once on the plugin's Settings tab; the page
  then warns before each mount. Behind a reverse proxy that talks plain HTTP to
  Unraid, the page counts as HTTP too. Over SSH (`vcmount mount <name>`) the password is
  always encrypted on the way.
- **Review:** the password path was reviewed separately from the code that implements
  it; see [`docs/REVIEW-secrets.md`](docs/REVIEW-secrets.md).
- **What a mounted volume does not protect:** while it is mounted, anything with root
  on the server, and anyone who can log in to Unraid's web interface, can read it.
  Encryption protects the data when the volume is locked.
- **Traces the plugin cannot prevent:** a container's settings stored outside the
  volume, recent-file lists and thumbnails on Windows computers that used the share,
  activity-logging plugins that record when the volume file is opened, and the shell
  history if you use `vcmount` over SSH with a file path, and the paths of the volume
  file and its keyfiles in the process list while a volume is being unlocked (up to
  three minutes with a large PIM).
- **Keyfiles** must lie under `/mnt/` (a share, disk or removable drive). A keyfile kept
  on the same server does not protect against someone who takes the whole server.
- **Hidden volumes** need some care so that nobody can tell they exist: see
  [Hidden volumes](#hidden-volumes).

Questions and problems: the [support thread on the Unraid forum](https://forums.unraid.net/topic/201479-plugin-veracrypt-mount-unlock-and-mount-veracrypt-and-truecrypt-volumes-on-unraid/). Found a security
problem? Please report it privately, as described in [`SECURITY.md`](SECURITY.md).

## How it was made

This is an AI-assisted project. I wrote the requirements and the design, decided every
feature and every trade-off, reviewed every change before it went in, and tested every
release on my own server with throwaway volumes.

**Security first:** the password never touches a disk, a log or a command line, and the
plugin does nothing risky without asking. The password path has been reviewed several
times, including independent AI-assisted audits whose findings were fixed and are
published in [`docs/`](docs/). There has been no professional third-party audit yet. If
you find a problem, please report it privately ([`SECURITY.md`](SECURITY.md)).

## Development

- `src/` mirrors the server's file system; `plugin/` holds the `.plg`.
- `docs/SPEC.md` holds the requirements and every test result;
  `docs/DESIGN-engine.md` and `docs/DESIGN-ui.md` describe how the engine and the
  pages work.
- **Build:** `python scripts/build.py <version>` (versions are dates, such as
  `2026.11.17`, with a letter for further builds that day) writes the package to
  `build/` and its version and SHA256 into the `.plg`. Builds are reproducible.
- **Release:** commit the `.plg` and push the version as a tag. The workflow in
  `.github/workflows/release.yml` rebuilds the package, checks it against the `.plg`
  and publishes both as a GitHub release.
- **Helper scripts** in `scripts/` copy files to a test server and run tests there.
  They read the server's address from `.secrets/server` and a test user from
  `.secrets/test-user` (one line each; `.secrets/` is never committed). Test only
  with throwaway volumes. `localtest.sh` needs no server: it runs engine tests in the
  WSL Ubuntu of a Windows PC. The checks of the Volumes tab in
  [`tests/page/`](tests/page/README.md) need none either. Among the others: `deployweb.sh` (copy the pages
  and the engine; `install-demo` switches to the demo volumes of `tests/volumes.demo.json` for
  screenshots), `enginetest.sh` and `actiontest.sh` (one test case each),
  `tctest.sh` (cryptsetup's TrueCrypt sample volumes), `trimtest.sh engine` (TRIM with
  every file system, on temporary copies) and `forcealltest.sh` (array
  stop with several volumes in use; `VCMOUNT_TRACE=1` shows the engine's timing).

## Licence

MIT, see [LICENSE](LICENSE).
