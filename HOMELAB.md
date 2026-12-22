# Homelab — Source of Truth

> **Status:** Updated 2026-12-22. Caddy and access control are decided
> (Q-CAD1/Q-CAD2) and live in `docs/CADDY_AND_ACCESS.md`, the ground truth
> for Caddy — this document only summarises Caddy's job. Install,
> uninstall and rollback are decided (Q-INST1/Q-INST2/Q-P1) and live in
> `docs/INSTALL.md` — this document only summarises their job. Decisions made
> in the second planning pass now live in dedicated specs under `docs/` — read those instead of this
> document for detail: `docs/PROJECT_STRUCTURE.md`,
> `docs/CONFIG_AND_SECRETS.md`, `docs/SERVICE_REGISTRY.md`,
> `docs/CADDY_AND_ACCESS.md`, `docs/INSTALL.md`,
> `docs/UPDATE_AND_BACKUP.md`. Unanswered decisions are in
> `docs/OPEN_QUESTIONS.md`; remaining gaps in `PLANNING_GAPS.md`. This
> document remains the overview. The live system still runs on the shell/Nix
> setup described in §2.1 — the Rust target in §4 is not yet built. Do not
> treat a target-state section as "already true".
> **Read this first.** The other Markdown files are history, design background, or
> a superseded alternative plan — see §2.4 for what each one still means.

---

## 1. What this is

A family homelab run from **one Mac mini (Apple Silicon, macOS)**, with storage on
**Synology NASes** (one local NAS matters to the Mac; the others are not touched
by the Mac's code). The Mac is compute/orchestration only — it holds **no
irreplaceable data**. It runs, as a hidden auto-login service account:

- **Jellyfin** (media streaming, needs Apple's VideoToolbox → native macOS app,
  no Docker on the Mac),
- an **\*Arr media-automation stack** (Sonarr, Radarr, Lidarr, Prowlarr, Bazarr,
  plus Seerr and Recyclarr),
- **Caddy** as reverse proxy + TLS (IONOS DNS-01 ACME), and
- **NetBird** (WireGuard overlay) for remote access — **no open ports, no
  port-forwarding, no public services**.

Access is **zero-trust by device**: NetBird group membership decides which
device may reach which hostname. Caddy enforces it with generated matchers;
unauthorized requests are aborted. Backends listen on loopback only, except
Vaultwarden, which lives on the NAS and is proxied through Caddy. Caddy's
job, its routes, access rules, and the `daemon sync` contract are specified
in `docs/CADDY_AND_ACCESS.md` — consult it, not this overview, for detail.

**Goal of the Rust rewrite:** replace the shell scripts that currently do all of
this with **one Rust binary (`homelab`)** — an installer, upgrader, and
supervisor — driven by a **`.env` file that is consumed once at install time
and then split into individual secret files**, so that

1. no shell knowledge is needed to operate or change the system;
2. reinstalling the single Mac is _copy binary + `homelab.toml` +
   `.env`, run `homelab install --env <path>`_ — install, uninstall and
   rollback are specified in `docs/INSTALL.md`; this document only
   summarises them;
3. every behaviour is unit- and integration-testable (the current scripts are
   mostly untested — `sync.sh`'s `jq` filters were reviewed, never executed);
4. a status check is a flag on the same binary (design deferred to its own
   file — §4.5).

**Secrets model (decided):** the `.env` is an _installer input only_, never a
runtime input. `homelab install --env <path>` reads it once and splits it into
per-service secret files, each 0600 and owned by the one process that needs it
(§4.3). Daemons never see a general-purpose `.env`. The working copy on the
target is deleted after the split; the master copy lives in the password
manager. The `--env` source file itself is deleted only at the end of a
fully successful install (`docs/INSTALL.md` §2). Re-running `install`
with `--env` re-splits (the rotation path); re-running without it reuses
the existing split files and never fails for a missing `.env` — that is
what makes install idempotent.

---

## 2. Where the project stands

### 2.1 What is actually running (code in this repo)

| Piece                                 | Where                                           | State                                                                                                                                                                                                                        |
| ------------------------------------- | ----------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| nix-darwin flake + module             | `flake.nix`, `services.nix` (906 lines)         | Declarative: service account `svc` (uid/gid 470), packages (go, xcaddy, netbird, jq), power settings, LaunchDaemons/LaunchAgents, pf-lockdown, activation script. **Backbone today; removed from the target system (§4.3).** |
| Boot / mount supervision              | `services.nix` §1–§1b (generated shell scripts) | `session-bootstrap` (30 s) loads agents macOS 26 won't load at login; `nas-mount` (60 s) mounts the SMB share and only then starts media apps, via the `/usr/local/services/run/nas.mounted` sentinel.                       |
| NetBird → Caddy access control        | `sync.sh` (227 lines)                           | Every 300 s: `GET https://api.netbird.io/api/peers` → generates `matchers.caddy` + per-device dashboard JSON. Fail-static. Contract: `docs/CADDY_AND_ACCESS.md` §5.                                                          |
| Reverse proxy + TLS                   | `Caddyfile`, built by `activate_services.sh`    | Wildcard `*.brennbach.de`, IONOS DNS-01. Routes and access rules: `docs/CADDY_AND_ACCESS.md` §3–§4.                                                                                                                          |
| First-install / secrets               | `setup.sh`                                      | Sets `svc` password, writes `/etc/kcpassword` (auto-login), NAS credentials (`nsmb.conf` + `/usr/local/services/.nas_credentials`), verifies Jellyfin.app.                                                                   |
| Caddy/NetBird activation              | `activate_services.sh`                          | Builds custom Caddy (xcaddy: IONOS DNS + `rate_limit`), stores IONOS key + NetBird token (0600), deploys `services.json` + Caddyfile, runs `sync.sh` once, NetBird login. Details: `docs/CADDY_AND_ACCESS.md`.               |
| \*Arr installer/updater               | `install_arr.sh` (1142 lines)                   | Weekly (Wed 04:30) LaunchDaemon: version-checks 4 Servarr APIs, downloads bundles, ad-hoc signs them. Also `--status`, `--selftest`, `--resign`.                                                                             |
| Diagnostics / teardown / shell repair | `diagnose.sh`, `teardown.sh`, `repair_shell.sh` | `diagnose.sh` is read-only, secrets never printed. `teardown.sh`: `--keep-nix`, `--keep-app`, `--old-only`, `--yes`. `repair_shell.sh` exists only to repair nix-darwin damage — dropped in the Rust target.                 |
| Bootstrap from bare macOS             | `bootstrap_nix.sh` (562 lines)                  | Installs Nix, copies flake into `/etc/nix-darwin`, first `darwin-rebuild switch`, then runs `setup.sh` + `activate_services.sh` itself. **Obsolete in the target: `homelab install` does all of this.**                      |
| Recyclarr                             | `recyclarr.yml`, agent in `services.nix`        | Sonarr/Radarr quality profiles. ⚠️ Plaintext Arr API keys committed — rotation deferred (systems down, §2.3). Target: generated file, keys from `.env` written into the apps' settings.                                      |
| Seerr                                 | agent in `services.nix` (port 5055)             | ⚠️ **Down** (git history: "Seerr still down"). No Caddy route, no install step in any script. See open decision D5.                                                                                                          |

Install order today (all idempotent, re-runnable):

```sh
./bootstrap_nix.sh                                  # as admin, NOT sudo
# (or, on a machine that already has Nix:)
sudo darwin-rebuild switch --flake .#Mac-mini-von-Administrator
sudo ./setup.sh                                     # secrets + auto-login
sudo ./activate_services.sh                         # Caddy + NetBird
```

### 2.2 Hard-won invariants — the Rust rewrite must preserve these

These were each learned from a real failure. They are requirements, not style:

1. **Fail-static sync.** Any NetBird API error, empty or malformed peer list →
   exit non-zero, touch nothing. Last-known matchers stay live. (Full
   `daemon sync` contract: `docs/CADDY_AND_ACCESS.md` §5.)
2. **API data is untrusted text.** Only `[0-9a-fA-F:.]` characters accepted from
   peer IPs; a group with no members gets the unroutable placeholder
   `192.0.2.255` so the matcher syntax stays valid. `services.json` group names
   are slugified (`Family` → `@family`) and order-preserved. (See
   `docs/CADDY_AND_ACCESS.md` §2, §5.)
3. **Change-gated apply.** Compare before writing; only `caddy validate` +
   `caddy reload` when matchers actually changed. Validate failure → restore
   previous file; reload failure → restore previous file too (otherwise the
   next run compares equal and never retries). Per-device `me/` directory is
   swapped via rename, not edited in place. First run is special (no valid
   Caddyfile/matchers to validate against yet).
4. **Mount sentinel contract.** Media apps start only while the SMB share is
   provably readable (probe path `torrenting` exists). The mount point lives
   **outside** the data root (`/usr/local/services/mnt/nas`) and nothing ever
   `chown -R`s across it. Password source order: `nsmb.conf` (`-N`) first,
   credentials-file-in-URL second (password briefly visible in `ps` — accepted,
   file is 0600, single human user).
5. **\*Arr update lock + signing.** The updater holds
   `/usr/local/libexec/brennbach/arr-update.lock` (target: `homelab-update.lock`)
   while replacing bundles; the mount agent and session-bootstrap skip media
   agents while a lock younger than 120 min exists (stale locks must expire).
   Only the **four Servarr apps** need ad-hoc signing + de-quarantine, and the
   weekly run re-signs **all four even when nothing downloaded** (in-app
   self-updates drop the signature). Jellyfin, Bazarr and Recyclarr come from
   Homebrew and need no signing — weekly `brew upgrade` instead (§4.7).
   **Caddy must not be forgotten by the weekly update:** the running binary is
   a custom xcaddy build (IONOS DNS + `rate_limit`), _not_ the vanilla `brew`
   `caddy` formula. The weekly update rebuilds it when the base Caddy version
   or required modules have moved, validates, and only reloads on change.
   NetBird is force-updated via the admin console and is out of scope for
   `homelab update` (diagnose only checks it is loaded).
6. **Launchd realities.** Boot-critical executables live in
   `/usr/local/libexec/brennbach`, root:wheel — never under `/nix` (separate
   APFS volume, no ordering guarantee) and never under a `svc`-owned directory.
   `bootout` is asynchronous: wait (up to 30 s) until the label leaves the
   domain, retry `bootstrap` (5×), and report the **end state**, not the last
   exit code. Media agents: `RunAtLoad=false`, `KeepAlive.SuccessfulExit=false`.
   Jellyfin is launched directly (no shell wrapper, so TCC/Full Disk Access
   attributes access to Jellyfin) with explicit `--configdir/--datadir/
--cachedir/--logdir/--webdir/--ffmpeg`.
7. **Auto-login needs FileVault off** (macOS refuses otherwise) and a valid
   `/etc/kcpassword` (XOR-obfuscated `svc` password). This is a recorded
   trade-off, not a bug.
8. **pf-lockdown appends, never replaces.** Generated ruleset = Apple's
   `/etc/pf.conf` + `block drop in quick on {physical interfaces} tcp/udp
port {80, 443}` (loopback and the NetBird `utun` are thereby exempt).
   `pfctl -n` dry-run before loading; re-run every 120 s; no hardware ports
   found → leave pf alone.
9. **\*Arr downloads are allowlisted.** Only `github.com`,
   `objects.githubusercontent.com`, `release-assets.githubusercontent.com`,
   `servarr.com`, `sonarr.tv` (exact or subdomain). Version comes from the
   `changes` API; the bundle from a _different_ endpoint — conflating them
   once silently "succeeded" without installing anything. State file
   (`arr_versions`) lives root-owned in `libexec`, never under `svc`-owned
   `/usr/local/services`.
10. **Secrets never enter the Nix store** (world-readable), never appear in
    `argv` except the accepted SMB fallback above, and are checked for file
    mode 0600/0400 before use (NetBird token). Caddy calls always get the
    split Caddy `.env` as real environment variables plus the daemon's
    `HOME`/XDG values. The IONOS key is the most sensitive secret: written
    once by install, never logged, printed, or re-read by Rust.
    (`docs/CADDY_AND_ACCESS.md` §4–§5.)
11. **Loopback self-access is temporary.** While `/etc/hosts` points the
    hostnames at `127.0.0.1`, `sync.sh` injects `127.0.0.1` into the
    `Family` group. It must be removable (`LOCAL_ACCESS=0`) when the Mac goes
    standalone — and it means _any_ local process passes `@family` while set.
    (`docs/CADDY_AND_ACCESS.md` §5.)
12. **Plists are data, not logic.** Most plists point directly at the native
    binary (`jellyfin`, `Sonarr`, `caddy run`, `netbird service run`, …) — Rust
    must never wrap native apps in a shell/Rust shim (that breaks TCC
    attribution and signing). Only the five supervisory jobs run the Rust
    binary (§4.1). Rust _generates_ all plists; launchd then owns them.

### 2.3 Known gaps and discrepancies (verified 2026-12-21, do not "fix" silently)

- **`services.json` is missing from the repo** although `activate_services.sh`
  and `sync.sh` require it. It is decided to be **recreated from scratch,
  generated from `homelab.toml`** (D2, `docs/CADDY_AND_ACCESS.md` §2) —
  greetings/tiles are out of scope. **Phase 1 cannot be accepted until the
  generator exists.** Group names below are therefore _assumed_ from the
  NetBird plan, not verified.
- **No dashboard.** `sync.sh` generates `me/<addr>.json` files, but there is no
  Caddy site serving them, no `/api/me` rewrite, and no React build in the
  repo. The zero-trust plan's dashboard layer is design-only.
- **Seerr is down** and unreachable by design today (no route, no installer).
- **Recyclarr keys: rotation deferred.** The committed API keys cannot be
  rotated while the systems are down — the keys are generated inside Sonarr/
  Radarr. Ignored for now by decision; at install time the keys move from
  `.env` into the apps' settings and into a generated `recyclarr.yml`
  (§4.3). Revisit rotation once the systems are up.
- **No backup/update safety net yet.** There is no snapshot before updates
  and no allowance check (Full Disk Access) after them. This is now a
  first-class work item, not an afterthought — §4.7.
- **Brew package facts (verified 2026-12-21, decided 2026-12-22):** the
  brew `netbird` formula does **not** work for this setup (key sign-in) —
  install downloads the NetBird app instead (`docs/UPDATE_AND_BACKUP.md` §2).
  `caddy` (formula) exists but is vanilla — **unusable** (needs the IONOS DNS
  and `rate_limit` modules); the installer builds Caddy via `xcaddy` + `go`
  (both brew formulas) instead.
- **No Rust toolchain** is installed on this Mac (`cargo`/`rustc` absent).
  Installing it (rustup, dev machine only) is part of Phase 0.
- Uncommitted local work exists (`setup.sh` modified, `.env` present but
  git-ignored — its only key name is `IONOS_API_KEY`). The Rust `.env` design
  in §4.3 must not assume the current file's shape.

### 2.4 The other documents — what they still mean

| Document                                                                                         | Verdict                                                                                                                                                                                                                                                                                                        |
| ------------------------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `HOMELAB.md` (this file)                                                                         | **Source of truth** going forward.                                                                                                                                                                                                                                                                             |
| `services.nix`, `Caddyfile`, `*.sh`, `flake.nix`                                                 | **Live code** until Phase 6. Authoritative for what actually runs; superseded by `homelab install` + registry thereafter.                                                                                                                                                                                      |
| `homeland-zero-trust-architecture-plan.md`                                                       | The design that was actually built (NetBird hub-and-spoke, 3 layers). Background for §2.1/§4; its embedded `sync.sh` is an early draft — the repo `sync.sh` is newer.                                                                                                                                          |
| `Homelab_Sicherheitsanalyse.md`                                                                  | Threat matrix T-01…T-10 with implemented/accepted status. Security requirements live here until §7 absorbs them in Rust form.                                                                                                                                                                                  |
| `home_jellyfin_macos.md`                                                                         | Diagnosis log for the two Jellyfin faults (SMB mount-as-daemon dead end; `/data/cache` from a relative `--datadir`). Explains invariants 4 & 6.                                                                                                                                                                |
| `home_lan_setup.md`, `home_lan_setup_tutorial.md` (2483 lines), `home_lan_setup_reassessment.md` | ⚠️ **Superseded alternative: a Tailscale + dnsmasq + NFS plan.** No code in this repo implements any of it (no `tailscale`, `dnsmasq`, or `nfs` references in scripts/config). Kept for history and for decisions that may still apply (backup tiers, secondary admin, update policy). **Do not build on it.** |

---

## 3. Inventory (non-secret values only)

Single place to look. Anything not listed here is either a secret (→ `.env`,
§4.3), a Caddy route/access rule (→ `docs/CADDY_AND_ACCESS.md`), or NAS
configuration (→ the NAS).

| Item                      | Value                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| ------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Host                      | Mac mini, `aarch64-darwin`, macOS 27 (verified locally); nix-darwin config name `Mac-mini-von-Administrator` (historical only — no Nix in target)                                                                                                                                                                                                                                                                                          |
| Admin user                | `user` (`adminUser`)                                                                                                                                                                                                                                                                                                                                                                                                                       |
| Service account           | `svc`, uid/gid **470**, home `/Users/svc`, hidden, auto-login                                                                                                                                                                                                                                                                                                                                                                              |
| Data root                 | `/usr/local/services` (owned by `svc`)                                                                                                                                                                                                                                                                                                                                                                                                     |
| Boot-critical executables | `/usr/local/libexec/brennbach` (root:wheel) — includes the `homelab` binary                                                                                                                                                                                                                                                                                                                                                                |
| Log dir                   | `/usr/local/services/log` (monthly rotation, 3 kept, via `newsyslog`)                                                                                                                                                                                                                                                                                                                                                                      |
| NAS (SMB)                 | `192.168.0.37`, share `mediathek`, user `mediathekUser`, probe path `torrenting`                                                                                                                                                                                                                                                                                                                                                           |
| Mount point / sentinel    | `/usr/local/services/mnt/nas` · `/usr/local/services/run/nas.mounted`                                                                                                                                                                                                                                                                                                                                                                      |
| Domain                    | `brennbach.de` (IONOS), wildcard `*.brennbach.de`, TLS via DNS-01                                                                                                                                                                                                                                                                                                                                                                          |
| Caddy                     | `/usr/local/services/caddy/caddy` (custom xcaddy build: IONOS DNS + `rate_limit` — **not** the brew `caddy` formula). Paths, `Caddyfile`, generated `matchers.caddy`/`services.json`/`me/`, routes and access rules: `docs/CADDY_AND_ACCESS.md` (ground truth).                                                                                                                                                                            |
| NetBird                   | API `https://api.netbird.io/api` (`GET /peers`); daemon from the downloaded NetBird app (brew formula does not work — key sign-in); groups **planned: Admin, Family, Friends** (Admin + Family exist; dynamically loaded, never hardcoded). Policies: clients → Mac only TCP 443; Mac → Endpoints only proxied ports (manual, in NetBird dashboard). Updates via admin console, out of scope. Access rules: `docs/CADDY_AND_ACCESS.md` §3. |
| Jellyfin                  | `/Applications/Jellyfin.app` (Homebrew cask, not Nix), port **8096**, dirs `/usr/local/services/jellyfin/{config,data,cache,log}`. Requires manual Full Disk Access grant (§4.7).                                                                                                                                                                                                                                                          |
| \*Arr (all loopback)      | Sonarr **8989** · Radarr **7878** · Lidarr **8686** · Prowlarr **9696** · Bazarr **6767** (Homebrew) · Seerr **5055** (pnpm, down) — data under `/usr/local/services/<name>`                                                                                                                                                                                                                                                               |
| Recyclarr                 | `sync` agent (Homebrew), config dir `/usr/local/services/recyclarr`, generated `recyclarr.yml` (keys injected, 0600)                                                                                                                                                                                                                                                                                                                       |
| Schedules                 | `daemon sync` 300 s · `daemon pf` 120 s · `daemon mount` 60 s · `daemon bootstrap-session` 30 s · `homelab update` Wed 04:30                                                                                                                                                                                                                                                                                                               |
| Secrets (names only)      | `IONOS_API_KEY`, NetBird API token, NAS (SMB) password, `svc` password (generated, only in `/etc/kcpassword` + `nsmb.conf`/`/usr/local/services/.nas_credentials`), Sonarr/Radarr API keys (Recyclarr)                                                                                                                                                                                                                                     |

---

## 4. Rust architecture

### 4.1 Shape: installer, supervisor, checker — three roles, one binary

`homelab` is a **controller/overseer**, not a wrapper around the native apps.
It has three distinct roles, and keeping them apart is what makes the design
coherent:

1. **Installer** (`homelab install`): creates the user, installs Homebrew and
   all apps, splits secrets, and _generates_ the launchd plists from the
   service registry (§4.2). After install, launchd owns the plists; Rust
   only touches them again when a plist actually changed. The fixed order,
   idempotency/rollback rules and `uninstall` contract are specified in
   `docs/INSTALL.md` (§1–§4); this section only states the role.
2. **Supervisor** (the five supervisory jobs): launchd runs narrow,
   short-lived Rust ticks — `daemon sync`, `daemon mount`,
   `daemon bootstrap-session`, `daemon pf`, and the weekly `homelab update`.
   These are the _only_ plists whose `ProgramArguments` point at the Rust
   binary. Everything else — Jellyfin, the \*Arr apps, Caddy, NetBird,
   Recyclarr, Seerr — runs its **native binary directly** (invariant 12).
   The plists need Rust only because _someone_ must do the logic: fetch
   NetBird peers, render matchers, mount the SMB share and kickstart media
   apps when the probe passes, regenerate pf rules. A plist alone declares
   _when_ and _what_; it cannot decide _whether the NAS is really mounted_.
3. **Checker** (`homelab diagnose`): read-only health and allowance checks
   (§4.7). No mutation, no secrets printed.

```mermaid
flowchart TD
    ENV[".env (0600, --env path)<br/>installer input only"] --> INSTALL[homelab install]
    TOML[homelab.toml<br/>non-secret inventory] --> INSTALL
    INSTALL --> PLISTS[launchd plists<br/>generated from registry]
    INSTALL --> SECRETS[per-service secret files<br/>0600, least privilege]
    INSTALL --> BREW[Homebrew + apps<br/>xcaddy build of Caddy]
    PLISTS --> NATIVE[native daemons/agents<br/>jellyfin, *Arr, caddy, netbird]
    PLISTS --> TICKS[homelab daemon sync / mount / pf / bootstrap]
    TICKS --> NB[NetBird API GET /peers]
    TICKS --> MATCH[matchers.caddy + me/*.json]
    TICKS --> CADDY[Caddy validate + reload]
    TICKS --> NAS[SMB mount + sentinel]
    UPD[homelab update Wed 04:30] --> ARR[*Arr download + re-sign]
    UPD --> CADDYBUILD[Caddy xcaddy rebuild if moved]
    UPD --> BREWUP[brew upgrade jellyfin/bazarr/recyclarr]
    DIAG[homelab diagnose] --> CHECKS[launchctl, ports, logs, allowances]
```

### 4.2 Module layout (pure core, effects at the edge)

The rule that makes this testable: **rendering and parsing are pure functions
of data; anything touching the OS goes through a thin `run()` wrapper** that
integration tests can fake by putting stub executables (`caddy`, `launchctl`,
`brew`…) first on `PATH`.

```
.                    # single binary crate at the repo root; Cargo.lock committed
  Cargo.toml
  src/
    main.rs             # clap dispatch, exit codes, version banner
    registry.rs         # ServiceSpec + registry (§4.2 below) — source of plists
    config.rs           # homelab.toml (serde) + defaults
    secrets.rs          # .env loading (--env), split into per-service files,
                        #   0600/0400 mode checks, no secret in argv/logs
    install.rs          # user/power/brew/apps, plist generation + diff-reload,
                        #   secret split, /etc/hosts, netbird login
    netbird.rs          # GET /peers client + Peer/Group deserialization
    render.rs           # PURE: peers + services.json -> matchers.caddy, me/*.json
    caddy.rs            # xcaddy build, validate/reload via Command, change detection
    launchd.rs          # plist generation (plist crate), print/bootstrap/bootout/
                        #   kickstart, wait-for-drain, parse `launchctl print`
    probe.rs            # lsof port owners, TCP/HTTP probe (401 counts as "alive" for *Arr)
    mount.rs            # SMB mount, sentinel, supervisor loop for one tick
    pf.rs               # PURE: networksetup output -> pf ruleset; load via pfctl
    arr.rs              # PURE: release parsing, host allowlist, version compare + update flow
    update.rs           # weekly: Servarr + Caddy rebuild + brew upgrades, snapshots, lock
    backup.rs           # pre-update snapshots + config backup bundle (§4.7)
    diagnose.rs         # read-only collection, secret-safe (existence + mode only)
    util.rs             # run(), atomic_write(), tempdir, timestamped markers
  tests/
    fixtures/           # recorded NetBird peers.json, services.json, launchctl print output…
    integration.rs      # dry-run sync vs golden files; fake caddy/launchctl/brew;
                        #   plist generation goldens; install --dry-run diff
```

**Extensibility (decided):** a `ServiceSpec` in `registry.rs` declares label,
kind (daemon/agent), exec + args, environment (non-secret refs + secret-file
refs), ports, `mount_gated`, keep-alive / interval / calendar, and optionally
a Caddy route and health probe. Most services (Jellyfin, Seerr, Recyclarr,
Bazarr) are pure data; only Servarr (download + sign), Caddy (xcaddy build)
and the mount tick need special code. `install`, `update` and `diagnose`
iterate the registry automatically — a new service (e.g. an AI endpoint) is
one registry entry plus a probe, no new binary, no new script. Rust traits
provide the polymorphism where it earns its keep; no class hierarchy, and no
abstraction beyond what the first five services need.

### 4.3 Configuration: one inventory, one installer-time `.env`, no Nix

**Decided 2026-12-21: Nix is removed from the target system.** nix-darwin's
"declarative" module was ~400 lines of embedded, untested shell in an
activation script, and `bootstrap_nix.sh` existed largely to fight Nix
(error 77, `/etc/zshrc` breakage, the `/nix` boot-race that caused several
supervision bugs). A second machine would need Nix _before_ it could get the
binary — the opposite of "one Rust file + one `.env`". The Rust toolchain
(rustup) is a dev-machine-only concern; the target never needs it. Rust
wraps the same CLIs Nix used (`dscl`, `defaults`, `pmset`, `launchctl`,
`networksetup`, `pfctl`, `brew`, `codesign`, `xcaddy`) — no FFI/Swift Mac
APIs. Brew versions are not pinned and there is no drift check — the
weekly update moves to newest stable (`docs/CONFIG_AND_SECRETS.md` §1).
Rollback is specified in `docs/INSTALL.md` §2 (current-run changes only,
never user generation) plus `uninstall` (`docs/INSTALL.md` §4) —
acceptable for a one-machine homelab, not a fleet.

- **`homelab.toml`** (committed, non-secret): the single inventory —
  paths, ports, labels, NAS host/share/user/probe, schedules, NetBird
  base URL, group mapping. This replaces all eight hand-copied §0
  inventory blocks. Deployed always as `homelab.toml` in the same
  directory as the binary (`libexec`), placed once by a human shell
  script, re-read on every invocation; no `schema_version` or migration
  (breaking change = `uninstall --all` then `install --env … --restore`).
  Schema and validation: `docs/CONFIG_AND_SECRETS.md` §1.
- **`--env <path>` on `homelab install`** (decided): the explicit,
  idempotent installer input. Behaviour: `--env` given → preflight
  validation (mode ≤ 0600, missing required key = hard fail, unknown
  keys warned + ignored, no content hashing), split secrets
  (runtime-generated `*Arr` keys first, then consumers such as the
  generated `recyclarr.yml`), delete the source file only at the end of
  a fully successful install; `--env` omitted (re-run, no `--restore`) →
  search for the existing split secret files and stop with a hard fail
  if any is missing. OS-mandated files (`/etc/kcpassword`, `nsmb.conf`,
  `/usr/local/services/.nas_credentials`) are generated from the split.
  The `svc` password is generated randomly and printed, never stored in a
  file. Secret split detail: `docs/CONFIG_AND_SECRETS.md` §2–§3; install
  order: `docs/INSTALL.md` §2.

### 4.4 CLI surface

```sh
homelab install [--env PATH] [--restore] [--app <name>...]
                [--backup-root PATH] [--dry-run] [--no-start]
                # full system; idempotent; --restore runs restore after install (§2.1)
homelab restore [--app <name>...] [--backup-root PATH]  # NAS backups; --app omitted = all
homelab update [--check] [--only NAME] [--dry-run]      # weekly: Servarr + Caddy + brew
homelab backup [--dry-run]                              # config + app-settings bundle (§4.7)
homelab diagnose [--output FILE]                        # read-only
homelab uninstall --all [--yes]            # everything local (§4 below)
homelab uninstall --app <name> [...] [--yes]  # one app + its data; always
                                        # confirm unless --yes — see docs/INSTALL.md §4
homelab daemon sync | mount | bootstrap-session | pf    # hidden; launchd only
homelab config validate
homelab --version
```

Rules carried over from the scripts: every command is idempotent and
re-runnable; root-only commands refuse to run as non-root and say what to run
instead; `--dry-run` writes to `./dry-run` and touches nothing. The weekly
launchd job runs the same `homelab update` (no interactive prompts; uses the
split secret files, `SUDO_USER` set so brew runs as the admin user, never as
root). The `sync.sh` `--peers-file` test hook is kept as a hidden
`--peers-file` flag on `daemon sync` — it is the integration-test entry
point. There is deliberately **no** `homelab test` (use `cargo test`) and
**no** `repair-shell`, `setup`, `activate`, `teardown`, or `status` command:
`repair-shell` only fixed nix-darwin damage; `status` is deferred (§4.5).

### 4.5 Status — deferred

`homelab status --json` is **out of scope for now**. What it reports, who
consumes it over NetBird, and its JSON schema get a dedicated file
(`STATUS.md`) when work starts there. Nothing in §4.1–§4.4 or §5 depends on
it. `homelab diagnose` (§4.4) is the interim human-facing health check.

### 4.6 What Rust does _not_ replace

- **Native services** — Jellyfin, the \*Arr apps, Caddy, NetBird, Recyclarr,
  Seerr keep running their own binaries. Rust generates their plists and
  supervises them; it never wraps them.
- **`Caddyfile`** — hand-written, versioned. Rust only generates
  `matchers.caddy` and validates/reloads. All Caddy detail lives in
  `docs/CADDY_AND_ACCESS.md` §4–§5.
- **NetBird policies and peer/group management** — manual in the NetBird
  dashboard (one-off setup keys), including force-updates. Rust only _reads_
  `GET /peers` (via `daemon sync`, `docs/CADDY_AND_ACCESS.md` §1).
- **NAS/DSM configuration** (Vaultwarden container, SMB share, Synology
  Photos) — untouched, as today.
- **The dashboard frontend** (React) — deferred (D5); Rust generates the
  `me/*.json` data it would consume, nothing more for now.
- **Nix / nix-darwin / `bootstrap_nix.sh`** — removed from the target in
  Phase 6 (§5), not preserved. `homelab install` is their replacement.

### 4.7 Backup and update strategy (decided principles, details in Phase 3/5)

**Backup tiers.** The Mac holds no irreplaceable data, but rebuilding
Jellyfin's library metadata and the \*Arr databases by hand is hours of work,
so:

| Tier                           | Contents                                                                     | Where                                                                                       |
| ------------------------------ | ---------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| 1 — irreplaceable              | `homelab.toml`, `Caddyfile`, `services.json`, master `.env`                  | Password manager / offline backup. **Never** in git, never on the target after install.     |
| 2 — reconstructable, expensive | App settings + databases (Jellyfin config/data, \*Arr config, Seerr, Bazarr) | Pre-update snapshots (§ below) + weekly `homelab backup` bundle. Destination/retention: D9. |
| 3 — expendable                 | Media library, transcode caches, logs                                        | NAS itself; not backed up from the Mac.                                                     |

**Pre-update snapshots.** `homelab update` snapshots each app's
config/data directory (excluding caches) to a timestamped archive on the
**NAS** (dedicated backup user + folder, keep **2** per service) _before_
touching anything — stop-first (quiesce: bootout → snapshot → restart via
mount tick), since backup takes < 5 min. A failed update restores the
snapshot, re-signs (Servarr), and restarts through the normal mount-tick
path. The update lock (invariant 5) is held for the whole run; the
mount/bootstrap ticks respect it. See `docs/UPDATE_AND_BACKUP.md` §3.

**Weekly update contents (decided):** all four Servarr apps (download +
ad-hoc sign + de-quarantine, version-aware) **plus** a Caddy rebuild when
the base version or required modules have moved (validate, reload only on
change, rollback on failure) **plus** `brew upgrade` for Jellyfin, Bazarr
and Recyclarr. NetBird is excluded (admin-console force-update).

**Allowances — Full Disk Access.** Only **Jellyfin** needs it (TCC gates
network volumes / file access); the grant cannot be automated — there is no
public API for it, and editing the TCC database by hand is unsupported and
harmful. So: `homelab install` prompts for the one manual grant and
`homelab diagnose` verifies _symptoms_ instead — Jellyfin running, cache
writable, NAS probe visible, recent permission errors in its log — and
fails loudly with instructions if the grant is missing. After a Jellyfin
`brew upgrade`, `diagnose` re-verifies (bundle identity normally persists
the grant, but if it doesn't, we want to know the same day, not weeks
later). All other services run as `svc` with `svc`-owned data directories;
`diagnose` checks ownership/modes on those instead of TCC.

---

## 5. Migration plan

One supervisory job at a time, **keep the shell version in place until the Rust
version passes its acceptance check**, and switch one plist's
`ProgramArguments` per install. Never migrate two daemons in one install.
Rollback is always "point the plist back at the script". The Nix system stays
live until Phase 6.

| Phase                                                       | Deliverable                                                                                                                                                                                                                                      | Acceptance                                                                                                                                                                                    |
| ----------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **0 — Foundations**                                         | Cargo project, `homelab.toml` from §3, `--env` split logic, `homelab --version` / `config validate`. Install rustup (dev machine). Download NetBird app (brew formula does not work); generate `services.json` from `homelab.toml` (D2 decided). | `cargo test` green; `config validate` passes against current `services.nix`.                                                                                                                  |
| **1 — `daemon sync`** (lowest risk, highest testability)    | Port `sync.sh` → `render.rs` (pure) + `caddy.rs`. Keep `--peers-file` / dry-run semantics.                                                                                                                                                       | Dry-run output byte-identical to `sync.sh` dry-run on the same fixture `peers.json` (golden test). Then one live run, diff `matchers.caddy`, then switch the `de.brennbach.caddy-sync` plist. |
| **2 — `diagnose`**                                          | Read-only collection incl. allowance symptom checks (§4.7).                                                                                                                                                                                      | Golden integration test with fake `launchctl`/`lsof`; run against the live Mac and eyeball vs. `diagnose.sh` + `install_arr.sh --status`.                                                     |
| **3 — `update`**                                            | Servarr download/sign + Caddy xcaddy rebuild + brew upgrades, pre-update snapshots, lock.                                                                                                                                                        | `--check` matches shell `--status` on fixture APIs; one `--dry-run` + one live re-sign run; then switch the weekly plist.                                                                     |
| **4 — `install` / `uninstall`**                             | Registry → plist generation with diff-reload, user/power/brew bootstrap, secret split (`--env`), `uninstall` — contract in `docs/INSTALL.md` (§1–§4).                                                                                            | `install --dry-run` diff against the live Nix system reviewed line-by-line; one full install on the real Mac after a teardown loop.                                                           |
| **5 — `daemon mount`, `bootstrap-session`, `pf`, `backup`** | Supervisor ticks + backup bundle.                                                                                                                                                                                                                | Each tick exercised live before its plist switches; `pf` ruleset golden-tested from canned `networksetup` output.                                                                             |
| **6 — Remove Nix**                                          | Delete `flake.nix`, `services.nix`, `bootstrap_nix.sh`, `setup.sh`, `activate_services.sh`, `teardown.sh`, `repair_shell.sh` (history stays in git).                                                                                             | Fresh-machine test: copy `homelab` + `.env` → `homelab install --env …` → working system, no Nix anywhere.                                                                                    |

---

## 6. Testing strategy

- **Unit tests** for every pure function: matcher rendering (empty group,
  IPv6, slugification, loopback injection), dashboard JSON (multi-group
  merge/dedup, first-group greeting), address validation, `arr` release
  parsing + host allowlist (incl. `evilservarr.com` must fail), pf ruleset
  generation from canned `networksetup` output, kcpassword XOR round-trip,
  `launchctl print` parsing, version comparison, plist generation from a
  `ServiceSpec`.
- **Integration tests** (`tests/integration.rs`): run the real binary with
  temp dirs, fixture `peers.json`, and stub `caddy`/`launchctl`/`brew`
  scripts on `PATH`; assert golden `matchers.caddy`/`me/*.json`, golden
  generated plists, `install --dry-run` diffs, and fail-static behaviour
  (stub `caddy validate` failing → previous file restored; malformed API
  fixture → nothing written).
- **Live tests are manual, scripted, and recorded** (not in CI — no real
  NetBird/Caddy on CI): dry-run diff vs. shell, one live `sync`, one
  `--resign`, sentinel-drop behaviour, FDA symptom check after a Jellyfin
  upgrade. macOS-only tests are marked as such; pure tests must pass on
  Linux too, so the crate can be developed anywhere.
- **Fixtures are committed** (peers, services, launchctl output, Arr API
  responses) — recorded once from the real system, sanitised (no real IPs
  beyond documentation ranges where avoidable, no tokens).

---

## 7. Security and secrets

- `.env` is installer input only, via `--env`; mode ≤ 0600 enforced, split
  into per-service files (§1, §4.3), working copy deleted after a successful
  split. Values never logged, never interpolated into command lines, never
  written into generated files (`matchers.caddy`, `me/*.json`,
  `homelab.toml`). NetBird token file-mode check (0600/0400) retained.
  The IONOS key is written once and never re-read by Rust.
- `recyclarr.yml` is generated from `.env` (0600, `svc`-owned); the committed
  plaintext-key copy is retired. **Rotation of the two committed Arr keys is
  deferred** (systems down, keys generated inside the apps — §2.3); revisit
  once the systems are up.
- Threat model carries over from `Homelab_Sicherheitsanalyse.md` (T-01…T-10);
  the Rust ports must not weaken: fail-static sync (T-08), pf lockdown (T-03),
  Vaultwarden rate-limit + `X-Real-IP` (T-09), no public exposure. FileVault-off
  for auto-login stays a documented accepted risk (T-02/T-10).
- The `LOCAL_ADDRS` loopback exception (§2.2 #11) remains a temporary
  convenience with a removal path — do not bake it into Rust as permanent.

---

## 8. Open decisions — need your call

Decided in discussion 2026-12-21 (not repeated here): secret split at
install via `homelab install --env`; Nix removed from the target; weekly
update covers Servarr + Caddy + brew upgrades (not NetBird); `repair-shell`
dropped; status deferred to its own file; Rust generates all plists but
runs only the supervisory jobs.

Decided 2026-12-22 (see `docs/` specs): D2 — recreate `services.json` from
scratch, generated from `homelab.toml` (greetings/tiles out of scope);
D9 — backups to the NAS, dedicated backup user/folder, keep 2 per service;
D10 — rebuild Caddy only on new stable base/modules; D11 — brew formula
does not work, install downloads the NetBird app. `status`/`diagnose`
merged and deferred; crate at repo root, aarch64/macOS 27 only, no CI,
no brew-version pinning, `.env` deleted at end of successful install,
`svc` password printed, install == update codepath, auto-updates off.
Q-CAD1 — Rust `daemon sync` (300 s) queries NetBird; Caddy never does.
Q-CAD2 — access via explicit `allowed_groups`/`disallowed_groups` in
`homelab.toml`, disallow wins, no hierarchy mechanism. Both recorded in
`docs/CADDY_AND_ACCESS.md` §1, §3.

Q-INST1 — bootstrap order fixed in outline (Xcode CLT → Homebrew as
admin → `go`/`xcaddy` → Caddy → NetBird → `svc` → services → secrets →
plists), implementer refines sub-steps; Q-INST2 — `uninstall --all` /
`--app`, confirmation always (unless `--yes`), local-only, `svc` user
and user-related state deleted, Homebrew/Xcode and NAS backups kept;
Q-P1 — single machine only, unsigned binary, local copy + `chmod +x`,
no signing/notarisation. All recorded in `docs/INSTALL.md`.

Q-CFG1 — no `schema_version`, no migration; breaking change = copy new
binary + TOML, `uninstall --all`, `install --env … --restore`; Q-CFG2 —
`homelab.toml` always co-located with the binary, human shell script
places both, re-read every run; Q-CFG3 — exactly three pre-known keys,
missing = hard fail in preflight, unknown = warn + ignore, no content
hashing; Q-BKP4 — `--env` re-split, or search split files and stop if
incomplete; Q-BKP5 — standalone `homelab restore` plus `install --env
… --restore` (install first, then restore). Recorded in
`docs/INSTALL.md`, `docs/CONFIG_AND_SECRETS.md`, `docs/UPDATE_AND_BACKUP.md`.

Still open (answers in `docs/OPEN_QUESTIONS.md`):

- **D5 — Seerr and the dashboard.** Fix Seerr, keep it down, or drop it?
  Build the React dashboard, or keep Rust generating only data? (Q-D5)
- Per-service backup contents / restore paths (Q-BKP1); NAS backup
  user/folder names (Q-BKP2); per-job env/log-path confirmation (Q-SVC1);
  NetBird policies backup (Q-BKP3).

---

## 9. File map (old → new)

| Today                                                    | Rust (target)                                                                          |
| -------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| `sync.sh`                                                | `homelab daemon sync` (`netbird.rs`, `render.rs`, `caddy.rs`)                          |
| `install_arr.sh`                                         | `homelab update` (`arr.rs`, `update.rs`) + Caddy rebuild (`caddy.rs`)                  |
| `setup.sh` + `activate_services.sh` + `bootstrap_nix.sh` | `homelab install` (`install.rs`, `registry.rs`, `secrets.rs`)                          |
| `services.nix` §1 mount/bootstrap shell                  | `homelab daemon mount` / `homelab daemon bootstrap-session` (`mount.rs`, `launchd.rs`) |
| `services.nix` §1c pf shell                              | `homelab daemon pf` (`pf.rs`)                                                          |
| `services.nix` plists + activation script                | Generated by `homelab install` from `registry.rs` (`launchd.rs`)                       |
| `diagnose.sh` + `install_arr.sh --status`                | `homelab diagnose` (`diagnose.rs`)                                                     |
| `teardown.sh`                                            | `homelab uninstall`                                                                    |
| `repair_shell.sh`                                        | **Dropped** (nix-darwin damage only)                                                   |
| `homelab status --json`                                  | **Deferred** — own file, `STATUS.md`                                                   |
| §0 inventory blocks × 8                                  | `homelab.toml` + `.env` (via `--env`)                                                  |
| `recyclarr.yml` (with keys)                              | Generated from `.env` by install                                                       |
| `flake.nix`, `services.nix`, `Caddyfile`                 | `Caddyfile` unchanged; flake/`services.nix` **deleted** in Phase 6                     |

_When in doubt about a behaviour, the live script is still the authority —
read it, port the behaviour, and add a test that pins it. This document
records what we decided; the tests record what we proved._
