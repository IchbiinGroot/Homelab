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
> Closed 2026-12-22 and recorded in `INSTALL.md` (removed from this
> file): Q-INST1 (bootstrap order fixed in outline, implementer refines
> sub-steps), Q-INST2 (`uninstall --all` / `--app`, local-only, user and
> user-related state deleted, Homebrew/Xcode kept, NAS backups kept),
> and Q-P1 (single machine only: unsigned binary, local copy, `chmod +x`;
> no signing/notarisation).
>
> Closed 2026-12-22 and recorded in `INSTALL.md`, `CONFIG_AND_SECRETS.md`
> and `UPDATE_AND_BACKUP.md` (removed from this file): Q-CFG1 (no
> `schema_version`/migration; breaking change = `uninstall --all` then
> `install --env … --restore`), Q-CFG2 (`homelab.toml` co-located with
> the binary, human shell script places both, re-read every run),
> Q-CFG3 (exactly three pre-known keys; missing = hard fail in
> preflight, unknown = warn + ignore; no content hashing), Q-BKP4
> (`--env` re-split, or search split files and stop if incomplete), and
> Q-BKP5 (standalone `homelab restore` plus `install --env … --restore`).
>
> Status at creation: §3 (status/diagnose) and §4 (acceptance/testing) of
> `PLANNING_GAPS.md` were **accepted as deferred / to-be-defined before
> implementation** and stay in `PLANNING_GAPS.md` — they are not repeated
> here except where a concrete decision is needed now.

---

## Q-SVC1 — Per-job env & log paths _(blocks Phase 4)_

Confirm, job by job (table in `SERVICE_REGISTRY.md` §4): `PATH`,
`SUDO_USER`, `HOME`, XDG values for Caddy, and the exact log path per job.
The current table is from `services.nix`; it needs a human confirmation
pass before plists are generated from it.

> YOUR ANSWER:
> _(write here — one line per job, or "table confirmed as-is" if so)_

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
