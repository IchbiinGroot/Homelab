# Install, uninstall & rollback

> **Status:** Decided 2026-12-22 (from `PLANNING_GAPS.md` §1.2, §1.5, §7, §4;
> Q-INST1, Q-INST2, Q-P1, Q-CFG1, Q-CFG2, Q-CFG3, Q-BKP4 and Q-BKP5
> closed and recorded here, in `CONFIG_AND_SECRETS.md`, and in
> `UPDATE_AND_BACKUP.md` 2026-12-22).
> Fresh-machine install is Phase 4; this file is its spec and ground truth
> for install/uninstall/rollback. Config/secret details →
> `CONFIG_AND_SECRETS.md`; service/plist detail → `SERVICE_REGISTRY.md`;
> update/backup → `UPDATE_AND_BACKUP.md`. What is still open before Phase 4
> is in §5 — nothing else in this file is provisional.

## 1. The one command

After a wipe, the only human action is:

```sh
homelab install --env path/to/env
```

Inputs are the `homelab` binary, a deployed `homelab.toml`, and the
`--env` file (mode ≤ 0600). Everything else is installed on the go:
**Xcode Command Line Tools, Homebrew, Caddy (xcaddy build), NetBird
(downloaded app), and all services.** No Nix, no shell scripts, no
`cargo`/`rustc` on the target.

`homelab.toml` is always named exactly `homelab.toml` and always lives
in the **same directory as the binary** (the `libexec` location, §1
below). GitHub is the source of truth; the human places both files
there once with a one-off shell script (and again only when the binary
changes) — Rust never writes or moves the deployed copy. Every
invocation re-reads the file; no tick trusts the plist environment for
it (`CONFIG_AND_SECRETS.md` §1).

Delivery (Q-P1, single machine only): the binary is unsigned and is
copied locally onto this one Mac, then `chmod +x` and executed. No
Developer ID signing, no notarisation. If the binary ever arrives
quarantined (e.g. via a browser download), clear quarantine once with
`xattr -cr` — that is a one-off workaround, not a signing path, and
signing is not adopted while the setup stays single-machine.

Flags (from `HOMELAB.md` §4.4):

```sh
homelab install [--env PATH] [--restore] [--app <name>...]
                [--backup-root PATH] [--dry-run] [--no-start]
```

- `--dry-run` writes the plan/diff to `./dry-run` and touches nothing:
  no prompts, no deletions, no loads — for `--restore` it dry-runs both
  the install and the restore phase (§2.1).
- `--no-start` installs everything but does not load/start the plists.
  It cannot be combined with `--restore` (restore restarts the
  restored services).
- `--env` is **required on a fresh install** (no split secret files
  exist yet) and **required with `--restore`** (§2.1). On a re-run
  without `--restore`, `--env` may be omitted: install searches for the
  existing split secret files and verifies that **all** expected ones
  are present; if any is missing it stops with a hard fail before any
  mutation. A supplied `--env` always brings the system to the same
  position: it is re-split from the named file (the secret-rotation
  path), regardless of what is already on disk.
- A supplied `--env` is validated in preflight, before step 1: mode ≤
  0600, and every required key present (currently exactly three: NAS,
  IONOS, NetBird API token — `CONFIG_AND_SECRETS.md` §3). A missing
  required key is a hard fail listing key **names** only, never
  values. Unknown keys are warned about and ignored (agent default).
  Neither the `.env` nor the TOML is content-hashed against the
  binary — that proposal was rejected (Q-CFG3); validation is schema
  and mode checks, not hashes.
- There is **no `schema_version` and no TOML migration** (Q-CFG1).
  An invalid TOML is a hard fail. Additive changes (a new service
  entry) are picked up by a normal `install`; a breaking schema change
  is: copy new binary + new `homelab.toml`, `uninstall --all`, then
  `install --env … --restore` (§2.1).
- `--restore`, `--app` and `--backup-root` only have meaning together
  (§2.1): `--restore` without `--env`, `--app` or `--backup-root`
  without `--restore` are hard fails in preflight.
- Install runs as the **admin user, never as root and never as
  `sudo homelab install`**: Homebrew is installed as the admin user,
  never via `sudo`, before any brew formula exists. Privileged steps
  (system daemons, `svc` user, `libexec`) escalate internally.
- Initial placement of the binary and `homelab.toml` in the
  boot-critical `libexec` location (root:wheel) is done by the human's
  one-off shell script (§1 above), not by Rust. How a running binary
  is atomically replaced afterwards is a Phase 4 design point
  (`PROJECT_STRUCTURE.md` §4); plists must point only at the `libexec`
  copy, never at the admin's working copy.

## 2. Fixed order, idempotent, rollback-capable

The rough order is fixed; the implementer refines the exact sub-steps
and halfway-failure end states (Q-INST1 closed as delegation — the
invariants below bind, the sub-step detail does not need another
decision):

1. Preflight as admin (not root) → Xcode Command Line Tools.
2. Homebrew as admin (never `sudo`) → `go` / `xcaddy` (brew formulae).
3. Caddy via `xcaddy` (IONOS DNS + `rate_limit` modules — never the
   vanilla brew `caddy` formula), then the NetBird app downloaded
   directly (the brew `netbird` formula does not work for this setup —
   key sign-in).
4. The `svc` user (uid/gid **470**, home `/Users/svc`, hidden) and its
   auto-login state.
5. Services (brew/cask Servarr neighbours and media apps, Servarr
   downloads with ad-hoc sign + de-quarantine), apps before their
   consumers.
6. Secret split (`CONFIG_AND_SECRETS.md` §2–§3; final destination/
   owner/mode table still open, §5 below): generate
   runtime secrets inside the apps first — `*Arr` API keys live in the
   apps' settings files (verified for Radarr: `<ApiKey>` in `config.xml`
   under the app's config dir, see `docs/radarr_config.xml`; never
   overwrite user settings on every run) — then hand them to consumers
   (e.g. generated `recyclarr.yml`), split the pre-known `.env` keys,
   and write `svc`'s password to `/etc/kcpassword`.
7. Generated plists (from the registry, `SERVICE_REGISTRY.md`) and
   generated config (`services.json`, matchers), diff-reloaded.
8. Load/start (unless `--no-start`), verify, print remaining manual
   steps (§3), then delete the `--env` file — and only then, if
   `--restore` was given, run the restore phase (§2.1).

- Install runs in a **fixed order** (required by runtime-generated
  secrets: apps first, keys generated, then consumers). Already-installed
  steps are skipped, but order is never changed by skipping.
- Every step verifies before skipping, so a halfway-failed install
  leaves a **re-runnable** state. Re-running `install` two times in a
  row must yield the same system (idempotency is a test, not a hope).
- **Rollback** undoes the changes made by the _current_ run — files,
  plists and split secrets it created or replaced, previous versions
  restored — and leaves pre-existing state from an earlier successful
  install intact. The exception is **user generation**: creating or
  deleting the `svc` user is never rolled back automatically; removal
  of the user is an explicit `uninstall` (§4). Rollback is exercised in
  integration testing, not just designed: install → rollback → install
  must be repeatable without manual cleanup.
- The `--env` file is deleted only at the **end of the entire install
  process**, after success (`CONFIG_AND_SECRETS.md` §2). A failed
  install leaves it in place so it can be re-run.
- Install and `update` share the same codepath for installing an app
  (`UPDATE_AND_BACKUP.md` §2); install is the first run of it.

### 2.1 Install with restore (`--restore`)

```sh
homelab install --env path/to/env --restore [--app <name>...] [--backup-root PATH]
```

This is the wipe-recovery form (Q-BKP5, Q-CFG1). It is two phases in
one command, in this order:

1. **Install, completely** — §2 steps 1–8, including deletion of the
   `--env` file at the end of a successful install. Restore never runs
   before install completes; if install fails, no restore is attempted
   and the `--env` file stays in place.
2. **Restore** — the same function as standalone `homelab restore`
   (`UPDATE_AND_BACKUP.md` §3), with the same flags.

- `--app` omitted restores **all** restorable apps; `--app <name>` may
  be repeated to restore only those. Unknown names are a hard fail in
  preflight, before any install mutation.
- Restore runs only after the NAS share is provably mounted (the
  mount/sentinel contract, `HOMELAB.md` §2.2 #4). Backups are searched
  in `--backup-root` if given, otherwise in the NAS backup folder
  defined by `homelab.toml`. All requested backups are verified
  present **before** any service is mutated; a missing backup is a hard
  fail naming the apps, and nothing is restored. The search never
  guesses at an unmounted path.
- Per-service restore contents (settings, indexers, Jellyfin user
  data, native backup trigger and its reverse) are specified in
  `UPDATE_AND_BACKUP.md` §3 (Q-BKP1 still open there); restore
  quiesces, re-signs Servarr apps, and restarts via the mount tick.
  Secrets are **not** restored from backups — they are never backed
  up; the install phase's `--env` re-split is what restores them
  (Q-BKP4). Caddy and Recyclarr are regenerated, not restored.
- If restore fails, the install stands and the `--env` file is already
  deleted (secrets are split). Restore is re-runnable standalone
  (`homelab restore`) — do not roll back the install for a restore
  failure.

## 3. Interactive parts (install is not fully unattended)

- **NetBird setup key is prompted for interactively** in the terminal
  during install. The key is entered by the human and **never stored**
  by Rust. (The NetBird **API token** is different: it comes from
  `--env`, not a prompt.) No TTY → hard fail, not a silent skip.
- The generated **`svc` password is printed** in the terminal so the
  executor can document it. No plaintext password file is written
  (supersedes the earlier file-based idea — see
  `CONFIG_AND_SECRETS.md` §3).
- **FileVault** is done manually by the human (auto-login requires it
  off). Install must not attempt to toggle it silently.
- **Full Disk Access for Jellyfin** is a manual grant and cannot be
  automated. Install instructs and lists it as a remaining manual step
  (§3 end); it does not claim the grant is in place. Verification is
  by symptom checks in `diagnose` (`UPDATE_AND_BACKUP.md` §4).
- At the end, install prints **all remaining manual steps** (e.g.
  FileVault off, Full Disk Access grant for Jellyfin, NetBird login
  if deferred) so nothing is left implicit.

## 4. Uninstall

```sh
homelab uninstall --all [--yes]
homelab uninstall --app <name> [--app <name>...] [--yes]
```

There is no default mode: `--all` or `--app` must be given explicitly,
and an unknown `--app` name is a hard fail before any mutation. Both
modes **always ask for confirmation** (no silent wipe) unless `--yes`
is passed — `--yes` only skips the prompt after an explicit mode was
given; it never selects a mode. The confirmation lists exactly what
will be removed.

### 4.1 `--all` — everything local, except the toolchain

Removes, in order: bootout of all generated plists; the service
folders under `/usr/local/services/` (unmounting the NAS share first,
then its `mnt`/`run`/`log` state); generated config (`services.json`,
`matchers.caddy`, `me/`, generated Caddy artefacts); all split secret
files; `/etc/kcpassword`, `nsmb.conf` and
`/usr/local/services/.nas_credentials`; auto-login settings; and the
`svc` user and its home. Removal is enumerated from the registry and
the known state paths above — never a blind recursive delete of
unknown data.

**Kept** (Q-INST2: only local Mac state is ever deleted): Homebrew
itself and its formulae/casks, Xcode Command Line Tools, `go`/
`xcaddy` and other toolchain packages, the `homelab` binary in
`libexec` and the deployed `homelab.toml` co-located with it (so a
fresh `install` stays possible), the NAS backup folder and the NAS
share/media, and the master `.env` (password manager — outside Rust
scope). NetBird policies/groups live in the dashboard, not locally,
and are untouched.

### 4.2 `--app <name>` — one app and its data

Stops (bootouts) that service's plist(s), removes its folder
`/usr/local/services/<name>/` (data and logs) and its split secret
file(s), and removes its plist(s). Everything else keeps running,
including the `svc` user, Homebrew, and other services' data and
secrets. Eligible: any service entry except the five supervisory Rust
jobs (`daemon sync`, `daemon mount`, `daemon bootstrap-session`,
`daemon pf`, weekly `update`), which only `--all` removes. This mode
exists for integration testing of installs, so it must be safe to use
repeatedly against a test system.

The old `teardown.sh` modes map as: `--keep-nix` → gone (no Nix in
the target); `--old-only` → gone (first-attempt legacy); `--keep-app`
→ subsumed by `--app` (keep everything except the named apps).

## 5. Still to fix before Phase 4

- Per-job env/log-path table confirmation (`SERVICE_REGISTRY.md` §4,
  Q-SVC1 — unanswered).
- FDA prompt UX: when install prompts, how the grant is verified
  before declaring success (symptoms only — `UPDATE_AND_BACKUP.md`
  §4).
- `.env` split table finalisation (destination/owner/mode per secret;
  pre-filled from the live system in `PLANNING_GAPS.md` §1.5).
- Per-service backup contents / restore paths (Q-BKP1) and NAS backup
  user/folder names (Q-BKP2, decided during implementation) —
  `install --restore` sequencing is decided (§2.1); what restore
  restores per service is not.
- Atomic replacement of a running binary in `libexec`
  (`PROJECT_STRUCTURE.md` §4). Initial placement is the human's
  one-off shell script (§1).
