# Open questions — fill in your answers here

> **How to use this file:** each question below is a decision that was not
> covered by the 2026-12-22 input, or that needs a concrete value only you
> have. Write your answer in the `> YOUR ANSWER:` block under it (replace
> the placeholder line). Leave the question text untouched. When an answer
> lands, the relevant spec file (`PROJECT_STRUCTURE.md`,
> `CONFIG_AND_SECRETS.md`, `SERVICE_REGISTRY.md`, `CADDY_AND_ACCESS.md`,
> `INSTALL.md`, `UPDATE_AND_BACKUP.md`) and `PLANNING_GAPS.md` are updated
> from it — this file is the inbox, not the record. Questions marked
> _deferred_ are explicitly parked; answering them is optional for now.
>
> Closed 2026-12-22 and recorded in `CADDY_AND_ACCESS.md` (removed from
> this file): Q-CAD1 (Rust `daemon sync` queries NetBird) and Q-CAD2
> (explicit `allowed_groups`/`disallowed_groups`, no hierarchy mechanism).
>
> Status at creation: §3 (status/diagnose) and §4 (acceptance/testing) of
> `PLANNING_GAPS.md` were **accepted as deferred / to-be-defined before
> implementation** and stay in `PLANNING_GAPS.md` — they are not repeated
> here except where a concrete decision is needed now.

---

## Q-P1 — Gatekeeper on a second Mac _(blocks Phase 0/4)_

The `homelab` binary is unsigned today. If you copy it to a second Mac and
run it, macOS Gatekeeper may block it. Options: (a) sign with a Developer
ID certificate + notarise, (b) tell the user to clear quarantine once
manually (`xattr -cr`), (c) don't care — single machine only.

> YOUR ANSWER:
> It is a single Maschine, so I would expect to give the binary a chmod +x and execute it. Otherwise, we need to consider Developer ID certificate from Apple.

---

## Q-CFG1 — `homelab.toml` version & migration _(blocks Phase 0 schema)_

When the schema is written: a `schema_version` field, and what happens when
a future schema change makes an old TOML invalid — hard error, or migrate?

> YOUR ANSWER:
> There will only ever be one Mac. SO if the Toml changes, it changes. I will then copy the new binary with the new Toml over, and run delete all and then install all. Note: Install Requires the ABility to use Backups. I recommend using flags + paths of where those backups can be found (searched for after NAS Share Mount)

---

## Q-CFG2 — Deployed `homelab.toml` _(blocks Phase 0/4)_

Where does the _deployed_ copy live on the target (repo copy vs. installed
copy under `/usr/local/services/` or `libexec`), who writes it, and do
ticks re-read it on every run or trust the plist environment?

> YOUR ANSWER:
> The Truth is stored on github. The file will be copied once to the Mashine and not touched unless the binary needs changing. Thus it is ok for it to be re-read, especially for later status updates. it will live somewhere like Admin User's Desktop, where the binary will also exist (a different user than the svc User, as apple requires me having 1 Admin user Installed)

---

## Q-CFG3 — `.env` key set & strictness _(blocks Phase 0 `secrets`)_

Exact key list beyond the known three (NAS user, IONOS API, NetBird API):
anything else pre-known? What happens on a missing key (hard fail at which
step?) and on extra/unknown keys (ignore or fail)?

> YOUR ANSWER:
> The current exact known keys are defined. If we require more keys / different keys, these will simply be added during Production and Development of the Code. If a Required Key is not set, depending at which stage we are, we need to hard fail (e.g. Nas, Ionos Netbird require hard failure). Also, inside the Rust binary I want to validate both the .env and the toml file by hashing them, such that if either file has been modified without also a correct update of the binary, we stop and report the problem. The Hash should as such be Hardcoded.

---

## Q-SVC1 — Per-job env & log paths _(blocks Phase 4)_

Confirm, job by job (table in `SERVICE_REGISTRY.md` §4): `PATH`,
`SUDO_USER`, `HOME`, XDG values for Caddy, and the exact log path per job.
The current table is from `services.nix`; it needs a human confirmation
pass before plists are generated from it.

> YOUR ANSWER:
> _(write here — one line per job, or "table confirmed as-is" if so)_

---

## Q-INST1 — Bootstrap sequence detail _(blocks Phase 4)_

`INSTALL.md` §1 fixes the order roughly (Xcode CLT → Homebrew as admin →
go/xcaddy → Caddy → `svc` → plists). Give the exact sequence you want, or
confirm the rough order is enough and let the implementer refine it.

> YOUR ANSWER:
> Ok, Implementor can refine

---

## Q-INST2 — `uninstall` contract _(blocks Phase 4)_

Two modes are decided (everything / specific apps + data, always confirm).
Still open: the exact flags, and what "everything" includes — `svc` user,
`/etc/kcpassword`, auto-login settings, data directories, plists, split
secrets, and whether Homebrew itself is ever touched. Also: should mode 1
keep the NAS backup folder (presumably yes — say so)?

> YOUR ANSWER:
> We will only ever delete locally on mac. Everything means everything (except Homebrew, XCode CLI and those likes). But the User and everything related to the User requires deletion.

---

## Q-BKP1 — Per-service backup matrix _(blocks Phase 3/5)_

For each service (Jellyfin, Sonarr/Radarr/Lidarr/Prowlarr, Bazarr, Seerr):
what exactly is backed up, what is excluded (caches/logs assumed), and
what is the restore path? Quiesce (stop-first) is decided yes for all;
this question is only about contents and restore.

> YOUR ANSWER:
> We want to Save the Settings, the Indexers already Configured and for Jellyfin the User Data, so a corruption of which does not reset everyone and I need to recreate the users. API Keys are derived, so they need to backup. Also keep in mind that most Systems provide a Backup functionality, so we want to trigger that and then save the result somewhere (and reverse this when we restore).

---

## Q-BKP2 — NAS backup user & folder names _(blocks Phase 3/5)_

The dedicated backup user and dedicated shared folder on the NAS do not
have fixed names yet. What should they be?

> YOUR ANSWER:
> Decided during Implementation

---

## Q-BKP3 — NetBird policies backup _(documentation, Phase 4)_

NetBird policies/groups are manual in the dashboard. How often should
they be exported, and where should the export live?

> YOUR ANSWER:
> Never, Netbird is not going to Backup, as it is setup once.

---

## Q-BKP4 — Secret-restore gap _(blocks Phase 3 only if you say so)_

Restore of secrets = re-run `install --env` from the master `.env`.
Acceptable as decided, or do you want a different story for any specific
secret (e.g. NAS credentials)?

> YOUR ANSWER:
> Why would this be needed? We will not kill the NAS Mount. If Secrets break, that is a big problem and we should probably stop.

---

## Q-BKP5 — Standalone restore _(blocks Phase 3)_

Rollback-only inside `update` (restore snapshot, re-sign, restart via
mount tick), or a standalone `homelab restore` command too?

> YOUR ANSWER:
> Yes, Homelab Restore. With a flag we can define which app to restore. If ommited we attempt to restore all apps. This should also be executable (with the same flags) using homelab install --env path/env --restore, such that after a System Wipe Backups can be directly restored from the NAS. Internally this should just run install and after install it should run restore.

---

## Q-D5 — Seerr & dashboard _(deferred — Phase 4 scope)_

Seerr is down (no route, no installer). Dashboard is last.

- Seerr: fix it (install step + Caddy route), keep it down, or drop it?
- Dashboard: build the React frontend, or keep Rust generating only data
  for it later?

> YOUR ANSWER:
> Still Deferred

---

## Q-ARR1 — `*Arr` settings file formats _(blocks Phase 0/4 secret split)_

Where do Sonarr/Radarr store their API keys, and in what format? This must
be verified on the live system before coding the split — do not guess, and
do not overwrite user settings on every run. Record the verified format
here once checked.

> YOUR ANSWER:
> Checked using Radarr: The Settings are a config.xml file located at /radarr/config.xml. This file is findable in the 'docs/radarr_config.xml' File.
