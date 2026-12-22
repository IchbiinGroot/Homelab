# Service registry & launchd jobs

> **Status:** Decided 2026-12-22 (from `PLANNING_GAPS.md` §1.3, §1.6).
> This is the spec for how services are defined and run. Fields/validation
> details are filled in when the TOML schema lands; the decisions below are
> already binding. Access control → `CADDY_AND_ACCESS.md`; install order →
> `INSTALL.md`.

## 1. One entry per service (in `homelab.toml`)

Each entry declares everything non-secret needed to install, supervise, and
probe the service (see `CONFIG_AND_SECRETS.md` §1):

- Identity: label, domain (`system` / `gui/470`), user (`root` / `svc`)
- Exec + args, working directory, environment (non-secret values +
  references to secret _files_, never secret values)
- Schedule: `RunAtLoad`, `StartInterval`, or calendar trigger
- `KeepAlive`, mount-gated (NAS sentinel required before start)
- Ports, health probe, Caddy route (where applicable)
- HTTP endpoints used by the binary (fixed values included)
- Access groups (`allowed_groups` / `disallowed_groups` — see
  `CADDY_AND_ACCESS.md`; `disallowed` wins on conflict)
- Backup / update behaviour (see `UPDATE_AND_BACKUP.md`)

Required vs. optional fields per service kind, duplicate port/label/host
validation, mount-gated-without-probe rejection, and route-to-unregistered-
service rejection are validation requirements for `config validate` — the
concrete field list is written with the schema. **"Add a service" checklist:**
TOML entry + install/update strategy + probe + route (if any) + backup entry.

## 2. Rust installs, launchd runs — Rust never "runs" the apps

- Rust installs each service (brew/cask/download, config, secret files,
  plist) and then gets out of the way. Launchd owns the running process.
- Native apps — Jellyfin, the four Servarr apps, Bazarr, Seerr, Recyclarr,
  Caddy, NetBird — are launched **directly** by their plists, never wrapped
  in a shell or Rust shim (TCC/Full Disk Access attribution, signing).
- Only the five supervisory jobs run the Rust binary: `daemon sync`,
  `daemon pf`, `daemon bootstrap-session`, `daemon mount`, and weekly
  `homelab update`. Their plists need Rust because a plist alone can say
  _when_ and _what_, not _whether_ (is the NAS really mounted? did the API
  call succeed?).
- Services needing code beyond data (Servarr download/sign, Caddy xcaddy
  build, mount tick) get a behaviour implementation keyed by service kind;
  no over-abstraction beyond what the first five services need.

## 3. One folder per service

Each service gets **its own folder** under the existing data root
(`/usr/local/services/<name>/` — reuse the current structure where sensible)
where it can:

- write its log output, and
- optionally hold its own secret file (0600, owned by that service's user).

No shared scratch folders for service state; generated artefacts
(`matchers.caddy`, `me/*.json`, `recyclarr.yml`, generated plists) live with
the service that owns them (Caddy's folder for Caddy artefacts, etc.).

## 4. Job inventory (verified 2026-12-21 — still binding)

15 jobs: **6 system daemons (root) + 9 `gui/470` agents (`svc`)**.
Rust logic (★) vs. plist-only:

| Label                                          | Domain / user   | Schedule                       | Runs                                         | Rust role  |
| ---------------------------------------------- | --------------- | ------------------------------ | -------------------------------------------- | ---------- |
| `de.brennbach.caddy`                           | system / root   | `RunAtLoad`                    | `caddy run`                                  | plist only |
| `de.brennbach.netbird`                         | system / root   | `RunAtLoad`                    | `netbird service run`                        | plist only |
| `de.brennbach.caddy-sync` ★                    | system / root   | `RunAtLoad`, 300 s             | `homelab daemon sync`                        | logic      |
| `de.brennbach.pf-lockdown` ★                   | system / root   | `RunAtLoad`, 120 s             | `homelab daemon pf`                          | logic      |
| `de.brennbach.session-bootstrap` ★             | system / root   | `RunAtLoad`, 30 s              | `homelab daemon bootstrap-session`           | logic      |
| `de.brennbach.arr-update` ★                    | system / root   | Wed 04:30                      | `homelab update`                             | logic      |
| `de.brennbach.nas-mount` ★                     | gui/470 / `svc` | `RunAtLoad`, 60 s              | `homelab daemon mount`                       | logic      |
| `de.brennbach.jellyfin`                        | gui/470 / `svc` | `RunAtLoad=false`, mount-gated | Jellyfin directly (explicit `--configdir` …) | plist only |
| `de.brennbach.seerr`                           | gui/470 / `svc` | `RunAtLoad=false`, mount-gated | Seerr                                        | plist only |
| `de.brennbach.{sonarr,radarr,lidarr,prowlarr}` | gui/470 / `svc` | `RunAtLoad=false`, mount-gated | Native bundles                               | plist only |
| `de.brennbach.bazarr`                          | gui/470 / `svc` | `RunAtLoad=false`, mount-gated | brew `bazarr`                                | plist only |
| `de.brennbach.recyclarr`                       | gui/470 / `svc` | `RunAtLoad`                    | brew `recyclarr sync`                        | plist only |

Still open before Phase 4: per-job env (`PATH`, `SUDO_USER`, `HOME`, XDG for
Caddy) and exact log paths, confirmed against this table
(`OPEN_QUESTIONS.md` Q-SVC1). No Phase 4 without the confirmed table.
The confirmation should also cover whether macOS 27 still needs the
30 s `session-bootstrap` tick.

**Why the three supervisory jobs cannot be merged** (Q-SVC1 follow-up):
`pf-lockdown` (system/root, 120 s) regenerates the pf ruleset from
`/etc/pf.conf` and blocks 80/443 on the physical interfaces, with a
`pfctl -n` dry-run first; `session-bootstrap` (system/root, 30 s) loads
the `gui/470` agents once a GUI session exists, closing the macOS
login-scan gap; `nas-mount` (gui/470/`svc`, 60 s) mounts the SMB share,
writes the sentinel, and kickstarts the mount-gated media apps only when
the probe path passes. None of them waits for the NAS mount, and neither
of the first two can merge into `nas-mount`: different launchd domains
and privileges, and `nas-mount` is itself one of the agents
`session-bootstrap` loads (chicken-and-egg). One responsibility per
dæmon — the five supervisory jobs stay separate.

## 5. Plist generation

- Generated by Rust from the registry (TOML entries), never hand-edited.
  `plist` crate vs. hand-written XML is an agent decision (default: `plist`
  crate), golden-file tested.
- Activation diff-reload algorithm (compare → bootout only changed → wait
  for drain → retry bootstrap → report end state) and `newsyslog` generation
  are ported as tested functions, not inline shell. Invariants from
  `HOMELAB.md` §2.2 (bootout is async: wait up to 30 s, retry bootstrap 5×,
  report end state) still bind.
