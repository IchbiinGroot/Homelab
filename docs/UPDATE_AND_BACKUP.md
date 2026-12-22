# Update & backup

> **Status:** Decided 2026-12-22 (from `PLANNING_GAPS.md` §5, §6, §8 D9/D10/D11).
> This is the spec for `homelab update` and `homelab backup`. Status/diagnose
> are deferred (see `PLANNING_GAPS.md` §3); this file assumes only that
> `diagnose` will surface allowance symptoms (§4 below).

## 1. Password-manager boundary

The Mac is only a router for the password manager. Rust never backs it up,
updates it, reads its data, or learns its credentials — only the destination
is known. The master `.env` living in the password manager is the _user's_
backup; Rust's only password-manager surface is the Caddy route
(rate-limited, `X-Real-IP`). `diagnose` may check TCP reachability only.

## 2. Updates: one codepath, check first, backup first

- **Install and update share the same codepath** for downloading/installing
  an app. The only difference: update first checks whether a new stable
  version exists, and only then acts.
- **Auto-updates are disabled** for all apps. The weekly `homelab update`
  check is the only eligible updater. (Enforcing this per app — e.g.
  Servarr in-app updates — is part of the update implementation; `status`,
  when it exists, will verify it, but that is out of scope now.)
- Weekly flow: **check → if update available → backup → update → re-sign /
  restart**. Backup is therefore at most weekly, in practice less often.
  If nothing is new, no backup and no mutation.
- **Caddy rebuild trigger:** rebuild when a new stable base Caddy version or
  required module is released (checked the same way as other updates), then
  validate → reload only on change → rollback on failure. `--rebuild-caddy`
  forces one.
- **NetBird:** explicitly excluded from `homelab update` (admin-console
  force-update). Its brew formula does **not** work for this setup (key
  sign-in), so install **downloads the NetBird app** instead of using brew.
  Policies/groups remain manual in the NetBird dashboard; backup cadence
  for them is an open question (`OPEN_QUESTIONS.md` Q-BKP3).
- Brew-managed services (Jellyfin, Bazarr, Recyclarr) are upgraded with
  `brew upgrade` as the admin user (`SUDO_USER`), never as root. Servarr
  apps keep their download + ad-hoc sign + de-quarantine flow, including
  re-signing all four weekly even when nothing downloaded (in-app
  self-updates drop signatures).
- Unattended failure visibility: log-only for now, surfaced by `diagnose`
  when it lands (no monitoring exists).

## 3. Backup: NAS, two copies, stop-first

### Quiesce — explained, then decided

"Quiesce" means: make a service safe to snapshot without corrupting its
state — typically stopping it (bootout) so its databases are not written
mid-copy, snapshotting, then restarting it. For SQLite-backed apps, copying
live files risks a torn/inconsistent database.

**Decision: yes, stop first (quiesce).** Backup takes < 5 min, so stopping
the service is acceptable. Snapshot flow per app: bootout → snapshot →
restart via the normal mount tick. (Per-app restore paths and exact
exclusions are still to be finalised — `OPEN_QUESTIONS.md` Q-BKP1.)

### Destination & retention

- All backups go to the **NAS** (physically in the same LAN, fixed IPv4 —
  `192.168.0.37` in the current inventory) via a **dedicated backup user**
  and a **dedicated shared folder** for backups. The user name and folder
  name are not yet fixed — do not invent them (`OPEN_QUESTIONS.md` Q-BKP2).
- **Keep 2 backups per service.** Disk usage is then not a constraint
  (2 × each service does not fill a TB). No disk-space threshold is needed
  for now; archive format/manifest/checksums are agent defaults
  (`tar` + manifest, as before).
- If the NAS is unmounted at backup time: **retry later** — practically, the
  next scheduled run (the weekly update check is the natural retry point).
  Never delete old backups on a failed/unmounted attempt; fail-static.
- **Secrets are never backed up** (Q-BKP4, decided). `kcpassword`,
  `nsmb.conf` / `.nas_credentials`, split secret files: restore = re-run
  `install --env` from the master `.env` — the named file always brings
  the system to the same position via a re-split. Without `--env`, install
  searches for the existing split secret files and stops with a hard fail
  if not all are found; there is no separate secret-restore path.
  (`INSTALL.md` §1.)
- **Caddy needs no backup** — its config is regenerable from
  `homelab.toml` + the generated `services.json`. Same for Recyclarr
  (generated from install-time keys).
- **Standalone `homelab restore` exists** (Q-BKP5, decided):
  `homelab restore [--app <name>...] [--backup-root PATH]`, `--app`
  omitted = all restorable apps. `homelab install --env … --restore` runs
  the full install first, then the same restore function (`INSTALL.md`
  §2.1). Rollback inside `update` (restore snapshot, re-sign, restart via
  mount tick) remains the per-update failure path. Per-service contents
  are still Q-BKP1.

## 4. Allowances after update (Full Disk Access)

Only Jellyfin needs Full Disk Access; the grant cannot be automated.
`diagnose` verifies _symptoms_ only — Jellyfin running, cache writable,
NAS probe visible, no recent permission errors in its log — and fails
loudly with instructions when the grant is missing. After a Jellyfin
`brew upgrade`, `diagnose` re-verifies the same day. All other services:
ownership/mode checks as `svc`, no TCC involvement.
