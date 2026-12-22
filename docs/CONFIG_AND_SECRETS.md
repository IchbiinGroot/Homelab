# Configuration & secrets — `homelab.toml` and `.env`

> **Status:** Decided 2026-12-22 (from `PLANNING_GAPS.md` §1.3, §1.4, §1.5).
> This is the spec for the two input files. It will be filled out concretely
> (full schema + committed example) in a later pass; this file records the
> decisions that shape that schema. Service-level fields → `SERVICE_REGISTRY.md`;
> access groups → `CADDY_AND_ACCESS.md`; install order → `INSTALL.md`.

## 1. One inventory: `homelab.toml`

- **One entry per service.** Each entry contains _all_ non-secret information
  needed for that service for _every_ call of the Rust binary: identity,
  domain/user, exec/args, ports, schedule, health probe, Caddy route, HTTP
  endpoints (fixed values still belong here — they make `status`/`diagnose`
  and validation straightforward), and backup/update behaviour.
- **The TOML is the single source of truth for non-secrets.** It replaces all
  hand-copied inventory blocks (`services.nix`, `sync.sh`, `HOMELAB.md` §3,
  …). `homelab.toml` + the Rust binary must be sufficient to reproduce the
  whole system; nothing load-bearing may live only in a script or doc.
- **Schema created once, extended for the future.** Required vs. optional
  parameters per service; new services add entries, not new files. **No
  `schema_version` and no migration** (Q-CFG1, single machine only): an
  invalid TOML is a hard fail. Additive changes are picked up by a normal
  `install`; a breaking schema change is: copy new binary + new
  `homelab.toml`, `uninstall --all`, then `install --env … --restore`
  (`INSTALL.md` §1, §2.1).
- **Pre-known secrets are referenced by name, never by value.** If a service
  needs a secret that is known before install, the TOML entry registers the
  key name to look up inside the `.env` file. Runtime-generated secrets
  (see §3) have no `.env` name at all.
- **No pinned/expected brew versions.** Expect the newest _stable_ brew
  versions at install/update time. There is no "expected version" field and
  no drift check for brew formulae/casks — the weekly update _is_ the
  mechanism that moves to newest stable. (Servarr/Caddy versions are still
  resolved at update time from their release sources; that is version
  _discovery_, not pinning.)
- `config validate` cross-checks the TOML against the generated artefacts
  (ports/labels/hosts, `allowed_groups`/`disallowed_groups` vs. the generated
  `services.json`, routes vs. registered services). Whether `homelab.toml`
  is also the _source_ of the service registry vs. code-only registry is
  resolved by §1 below: **the TOML entry is the service definition**; code
  only supplies behaviour (install/update/probe implementations) keyed by
  service kind. There is therefore no second copy of ports/schedules to
  diverge from.
- **Deployed location (Q-CFG2):** `homelab.toml` is always named exactly
  `homelab.toml` and always lives in the **same directory as the binary**
  (the `libexec` location, root:wheel). GitHub is the source of truth; the
  human places both files there once with a one-off shell script, and again
  only when the binary changes. Rust never writes or moves the deployed
  copy. Every invocation re-reads it; no tick trusts the plist environment
  for it. Phase 0 acceptance needs a manual cross-check checklist against
  `services.nix`/`sync.sh` §0 values (no Nix parser).

## 2. `.env` — install-time only

- **`--env` is read only on `install`.** `status`, `diagnose`, `update`, and
  `backup` never read the `.env` and never need secrets in general-purpose
  form. They consume only the split per-service secret files (and, where a
  command must preserve a secret-bearing file it will overwrite, see §4).
- **Fixed install order.** Because runtime-generated secrets are handed to
  the services that need them (e.g. generated Recyclarr keys passed to
  Recyclarr's owner), install steps run in a fixed order. Already-installed
  steps are skipped, but the order is still fixed — skipping never reorders.
  The concrete order is specified in `INSTALL.md`.
- The `.env` file passed via `--env` is **deleted at the end of the entire
  install process** (the source file itself — not a temp copy; the user
  keeps their own backup elsewhere, e.g. the password manager, and that is
  the user's job, not Rust's). Deletion happens only after the _whole_
  install succeeds; a failed install leaves the file in place so it can be
  re-run. The master copy lives in the password manager, which is outside
  Rust scope (`UPDATE_AND_BACKUP.md` §1).
- Mode ≤ 0600 enforced on read. **Preflight validation (Q-CFG3):** a
  missing required key is a hard fail in preflight, listing key _names_
  only, never values; unknown keys are warned about and ignored (agent
  default). Neither the `.env` nor the TOML is content-hashed against the
  binary — hashing was proposed and rejected. Exactly three pre-known keys
  exist for now (NAS, IONOS, NetBird API token — §3); new keys are added
  with code changes. On a re-run without `--restore` and without `--env`,
  install searches for the existing split secret files and verifies that
  **all** expected ones are present; if any is missing it stops with a
  hard fail before any mutation (Q-BKP4 — `INSTALL.md` §1).

## 3. Known pre-known keys, and runtime-generated secrets

Pre-known (present in `.env` at install) — exactly these three for now;
new keys are added with code changes (Q-CFG3):

- NAS user (credentials for the SMB share)
- IONOS API key (Caddy DNS-01)
- NetBird API token (peer lookup)

Runtime-generated during install (never in `.env`):

- The `svc` user password (random).
- API keys for the `*Arr` apps that other services need (e.g. Recyclarr's
  Sonarr/Radarr keys), generated inside the apps at install time and then
  passed to the consuming service. The apps are installed first, keys are
  generated, then Recyclarr's generated config is written — hence the fixed
  install order.

**Superseded:** an earlier idea stored the `svc` password in plaintext in a
file next to where the binary was invoked, for the executor to document and
delete manually. **Replaced by `INSTALL.md` §3:** install prints the
password in the terminal and writes no such file.

## 4. Non-install commands and secret-bearing files

`update` / `diagnose` / `backup` do not know secrets. The pattern where they
must touch a secret-bearing file (e.g. an app settings file containing an
API key that an update would overwrite) is:

1. snapshot/preserve exactly that file (mode + owner intact),
2. perform the update,
3. reinstate the preserved file atomically,
4. on any failure, reinstate first, then report failure.

Is this bad practice? Not inherently — it is the standard
"preserve → mutate → restore" pattern — but it is only acceptable under
those guardrails: never log or print the preserved content, never write it
non-atomically, never leave it in a world-readable temp location, and
prefer _not touching_ secret-bearing files at all when the update can be
done without overwriting them (snapshot/restore only where overwrite is
real). A design that snapshots _everything_ and restores _everything_ is
not acceptable; scope it per file.
