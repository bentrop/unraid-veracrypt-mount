# Design: Compose stacks as dependents

Status: **Built** (2026-12-10; all five recommendations in section 2 accepted, plus the
generic level in 3.2; tested on Bob, section 4). Requirement DOC-10 in `SPEC.md`.

## 1. What was found (Bob, Compose Manager Plus, read-only, 2026-12-10)

- **Stacks live in folders** under `PROJECTS_FOLDER` (Bob:
  `/mnt/user/appdata/compose.manager/projects`). Each folder holds the compose files plus
  small state files: `name` (display name), `project_name`, `autostart` (`true`/`false`),
  `profiles`, `last_result.json`, `started_at`, `wait_for_healthy`, `wait_timeout`.
  On Bob folder name = project name for all 20 stacks, but that is not guaranteed.
- **One public helper builds every command:** `scripts/compose_args.php --compose-root
  <root> --project <folder> --action up|stop|down --format json` returns project name,
  compose files (incl. override), `.env`, profiles and registry credential. Compose
  Manager's own autostart and shutdown use it.
- **One wrapper runs them:** `scripts/compose.sh -c up|stop|down -p <project> -f … -e …
  -g <profile> -s <stack folder> [--wait --wait-timeout N]`. It takes a per-stack lock
  (`flock`, `/var/run/compose.manager/<project>.lock`, waits up to 30 s) and records
  `last_result.json` / `started_at`, so Compose Manager's page stays right.
- **Autostart** (`event/docker_started`): detached, after Docker is ready, starts every
  stack whose `autostart` file says `true`, in the saved UI order, with
  `--force-recreate` if `AUTOSTART_FORCE_RECREATE` (Bob: true) and `--wait` per stack
  setting (Bob default: wait for healthy, 300 s). **All 20 stacks on Bob have autostart
  on.** This is the main race: it runs while every volume is still locked.
- **Shutdown** (`event/stopping_docker`): `docker compose stop` of every stack in
  parallel, 60 s limit, then `kill`. Unraid runs event scripts of plugins in name order,
  so `compose.manager` runs before `veracrypt.mount`: at array stop our stacks are
  usually already stopped when our hook comes.
- **Scheduled auto-update** (`compose_autoupdate.sh` → `compose.sh -c update
  --automatic-update`): **leaves stopped services alone** ("stopped containers are not
  included", forced for automatic updates). It does not start a stack that is down.
- `restart:` policies: `unless-stopped` stays stopped after `docker stop`, also across a
  Docker restart; `always` comes back on every Docker start.

## 2. Open questions (with recommendation)

1. **Granularity.** Whole stacks only (recommended), or single services of a stack too?
   Whole stacks keep it simple and match how Compose Manager shows them. A single
   container that belongs to a stack can still be added: the Add list shows such
   containers only after ticking "Show the containers inside stacks too" (decided after
   the first UI test), and its row says "(part of stack …)".
2. **Waiting on start.** Follow each stack's own "wait for healthy" setting in Compose
   Manager (recommended: it is the stack's author who knows), or never wait and use our
   delay only? With waiting, a mount takes until the stack is healthy (Bob: up to 300 s
   per stack), then our delay follows.
3. **stop or down on dismount.** `stop` (recommended): keeps containers and their logs,
   is what Compose Manager does at shutdown, and the next mount's `up -d` copes with
   both. `down` would also remove networks and containers.
4. **Compose Manager autostart on a dependent stack.** Warn only (recommended, as DOC-7
   does for containers), or offer a button that switches it off (writes into Compose
   Manager's `autostart` file, i.e. into another plugin's settings)?
5. **Grace period for a stack.** Compose's own `stop_grace_period` per service decides
   the clean stop; our grace period is the outer limit for the whole stack, after which
   what still runs is killed (DOC-5). Default **30 s** for stacks (recommended; 10 s
   would often cut a database short), editable like today.

## 3. Design

### 3.1 Configuration

A dependent entry gets a type. Old entries (no type) stay containers; no migration.

```json
{"container": "plex", "delay": 0, "grace": 10}
{"stack": "immich", "delay": 0, "grace": 30}
```

`stack` holds the Compose **project name** (see 3.2). Containers and stacks mix in one ordered
list (DOC-3/DOC-4 order applies to both).

### 3.2 Stack backends (seam for Unraid 8 native Compose)

All stack work goes through five functions. Two backends are built: a **generic** one
that works with any compose tool (Compose Manager, Dockge, Portainer, the command
line …) through the labels Docker Compose puts on every container, and the full
**Compose Manager Plus** one, used for a stack that lives in its projects folder.

| Function | Generic (Docker labels) | Compose Manager Plus |
|---|---|---|
| present | always (Docker running) | `compose.sh` and `compose_args.php` exist |
| `stack_list()` | distinct `com.docker.compose.project` labels of all containers (`docker ps -a`) | folders in `PROJECTS_FOLDER` with a compose file (name, project, autostart), merged with the generic list |
| `stack_containers($stack)` | `docker ps -a` filtered by label `com.docker.compose.project=<project>` | same |
| `stack_start($stack)` | `docker compose -p <project> start` (existing containers only) | `compose.sh -c up` with the args from `compose_args.php` (+ `--wait` per stack setting) |
| `stack_stop($stack, $grace)` | `docker compose -p <project> stop`, limited to `$grace`; then `docker kill` what still runs | `compose.sh -c stop`, same limit and kill |

The configuration stores the **project name** (`{"stack": "immich"}`); the Compose
Manager backend finds its folder by the `project_name` file (or folder name). Generic
limit: a stack without containers (after `down`, or never started) cannot be started;
the reason says "start it once in your compose tool". It never guesses compose files.

No `--force-recreate`, no pull, no build of our own: `up -d` only recreates what changed
and recreates removed containers (auto-update case). README wording: "works with any
compose tool through Docker; full support with Compose Manager Plus". Other tools'
autostart settings are not known to the plugin; the minute check covers them.

### 3.3 Mount, dismount, strays

- **Start** (DOC-3): like a container; "failed" reasons: Compose Manager missing, stack
  folder gone, `up` failed (last lines of output), timed out.
- **Stop** (DOC-4/5): result per stack: stopped / killed (some service ended with 137 or
  had to be killed) / failed. Messages name the stack: `Stopped dependent stack "immich"`.
- **Strays** (DOC-6): the minute check also asks Docker (names + project label, from
  memory) for running containers of stacks whose volumes are all locked, and stops the
  stack. Catches Compose Manager autostart, `restart: always` and a user's "Compose Up".
- **Busy check / force** (LIFE-5): `force_stop_containers` already stops containers that
  hold files; unchanged.
- **Array stop / Docker stop**: our hooks stop dependent stacks like containers. Compose
  Manager's own hook has normally stopped them already; then there is nothing to do.
- **Docker restart while mounted** (`docker_started`, LIFE-4): our hook starts the
  dependents of mounted volumes, stacks included; Compose Manager's autostart may start
  the same stack at the same time, and its lock makes the second one wait and then find
  it running.
- **Safety rules from audit 2026-12-10.**
  - `compose.sh` and `docker compose` run as a process group of their own (`setsid`); at
    the time limit the whole group ends, so no `docker compose` is left holding Compose
    Manager's stack lock. `compose.sh -c stop` has no time option, so the limit is ours.
  - A starting stack gives way at once to a stop of Docker or the array (the stop marker
    or a stop signal). Mounts from the page (`--within 270`) and the Docker-start hook
    pass a time limit; a stack's wait until healthy is shortened to fit it, and a stack
    that started but is not healthy in time is reported as such.
  - Stopping covers every active container of the stack (running, restarting, paused),
    also one started meanwhile; if Compose Manager gives up early, `docker compose stop
    -t <rest>` follows; what still runs is stopped with `docker stop -t 0`. During array
    stop a stack's grace period leaves 13 s for this.
  - Every value from `compose_args.php` is checked: plain text, no leading `-`, paths
    absolute and existing under `/mnt` or `/boot` without `..`, `stackPath` equal to the
    stack folder, profiles and credential IDs by pattern, at least one compose file.
    Stack folder files are read without following links, plain files only, at most 256
    bytes. Two folders naming one project: the one named like it wins, else neither.
  - A stack and a single container of it tied to different volumes: while either volume
    is mounted, the stray check leaves both alone (mounted wins).

### 3.4 Conflict check (DOC-7)

The edit panel marks a dependent stack with "Compose autostart on" (from its `autostart`
file) and, per service, a `restart: always` policy (read from `docker inspect` of its
containers). `unless-stopped` gets no mark for stacks: Compose sets it by default and we
stop the stack before Docker stops.

### 3.5 Interface

- Dependents picker: one list with two groups, **Compose stacks** first, then
  **Containers** (only containers outside stacks, unless the checkbox below the list is
  ticked; it is off whenever the panel opens and is not saved). A stack row shows a stack
  icon, "stack", its name and "(N containers)", plus "other compose tool" when Compose
  Manager does not run it. Choosing in the list changes nothing until Add.
- Volumes tab / Dashboard / Main: a stack counts as one dependent; its status is
  "running" if all its containers run, "partly running" otherwise.
- `VeraCryptMountVolumes.page` note and `vcmount` header lose "Not built yet: Compose
  stacks".

### 3.6 Docs

SPEC: DOC-1/DOC-8 updated, new DOC-10 (stacks), decision log; DESIGN-engine and
DESIGN-ui sections; README feature list; changelog.

## 4. Test plan (Bob, throwaway only)

The test server is shared with other admins, so changes there follow its own
coordination rules (owner's setup). Volume: an existing `throwaway-*` volume.
Throwaway stack `vcm-test` in Compose Manager's projects folder: two small alpine
services; one with `stop_grace_period: 60s` and a command that ignores SIGTERM, one with
a healthcheck. A second, plain stack `vcm-test-plain` outside it. Removed at the end (folder,
containers, network, image if unused), and listed in the report.

| # | Test | Expect |
|---|---|---|
| 1 | Mount → stack starts after the container before it, with delay | order + delay kept, healthy before next |
| 2 | Dismount → stack stops before the lock | stop, then dismount |
| 3 | Stop longer than grace (SIGTERM ignored) | killed, notification, dismount continues |
| 4 | "Compose Up" by hand while locked | minute check stops it, notification |
| 5 | `up -d --force-recreate` while locked (auto-update stand-in) | minute check stops it |
| 6 | Containers removed (`down`) while locked, then mount | `up -d` recreates and starts |
| 7 | Mixed list: container + stack, start and reverse stop order | order kept |
| 8 | Stack folder renamed/deleted while configured | mount works, "stack not found" reported |
| 9 | Array stop, force off and on | stack stopped, volume dismounted |
| 10 | Docker restart while mounted | stack runs again afterwards |
| 11 | Compose Manager page after our start/stop | shows the right state |
| 12 | Edit panel: autostart mark, `restart: always` mark | marks shown |
| 13 | Generic backend: plain `docker compose` stack outside the projects folder, mount/dismount/stray | start/stop by project name works |
| 14 | Generic backend, stack after `down` | mount works, "start it once in your compose tool" reported |

**Results 2026-12-10:** automated cases `stacks` and `stacks-down` (`scripts/enginetest.sh`)
cover tests 1–8, 13 and 14 (except the rename variant of 8): all passed; the old
`dependents` case passed unchanged. Tests 11 and 12 checked in the browser by the owner.
Open: 9 (array stop) and 10 (Docker restart), not run: they restart Docker or the array.

Tests 9 and 10 restart Docker or the array: only with the owner's OK for that moment, and
never while the server is in use for something that must not be interrupted.
