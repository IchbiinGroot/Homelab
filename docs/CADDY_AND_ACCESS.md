# Caddy & access control — `services.json`, groups, routes

> **Status:** Decided 2026-12-22. This is the **ground truth for Caddy and
> access control** — implementation, rules, and the `daemon sync` contract
> live here and only here. `HOMELAB.md` summarises Caddy's job and points
> here; `PLANNING_GAPS.md` carries no Caddy detail. Both questions that were
> open against this file are closed (Q-CAD1, Q-CAD2 — removed from
> `docs/OPEN_QUESTIONS.md` and recorded below). The only remaining
> Caddy-adjacent unknowns are service scope, not Caddy architecture:
> whether Seerr gets a route and whether the dashboard is built
> (`OPEN_QUESTIONS.md` Q-D5, deferred).

## 1. Who queries NetBird — Rust `daemon sync` (decided, Q-CAD1: (a))

- `homelab daemon sync`, run by LaunchDaemon `de.brennbach.caddy-sync`
  (`RunAtLoad`, every **300 s**), is the **only** caller of the NetBird API.
  It fetches `GET https://api.netbird.io/api/peers` and generates
  `matchers.caddy` + `me/*.json` (contract in §5).
- **Install** generates `services.json` from `homelab.toml` (§2), deploys
  the hand-written `Caddyfile` (§4), and runs `daemon sync` once. After
  install, install is not involved in access control again.
- **Caddy itself never queries NetBird.** No Caddy plugin, no NetBird
  xcaddy module, no NetBird token in Caddy's environment. Caddy only
  `import`s the generated `matchers.caddy`. The NetBird API token is read
  only by `daemon sync`, from `/usr/local/services/caddy/netbird.token`
  (root, mode 400/600).
- This rejects the earlier "install generates the file, after which Caddy
  pings the NetBird API" idea: one caller, one place for failure handling
  (fail-static, §5), one place for the token. The 300 s staleness for
  group downgrades (T-07) is accepted for a homelab.

## 2. `services.json` is generated from `homelab.toml`, from scratch

- **Recreated from scratch** — not recovered from the deployed Mac.
  Generation source is `homelab.toml` (D2: dynamically generate from TOML).
  There is no hand-maintained copy to drift from the TOML. `install`
  generates it; `daemon sync` only reads it.
- **Deployed** to `/usr/local/services/caddy/services.json`.
- The file is `services.json` everywhere. There is no `settings.json`.
- **Groups (planned): Admin, Family, Friends.** Admin and Family exist
  today; Friends is planned (create the group and its peers in the NetBird
  dashboard; the generator picks them up automatically). Group names are
  **case-sensitive** and must match NetBird exactly. Membership itself is
  never hardcoded in TOML or code — the TOML lists group names (in order);
  the runtime reads actual membership from the NetBird API.
  (The old assumption of `Endpoints` as a `services.json` group is dropped
  — NAS endpoints are hosts, not client groups; see §3.)
- **Order is behaviour.** `daemon sync` must preserve JSON object order
  (`serde_json` with `preserve_order`; the shell used `keys_unsorted`).
  Never sort groups with a `BTreeMap` — the first group a peer belongs to
  supplies the `me/*.json` greeting.
- **Greetings and dashboard tiles are out of scope for now.** The
  generator emits group entries only; `greeting` defaults to `"Welcome"`
  and `tiles` is empty. If they return, they belong inside the TOML's
  Caddy area, not in a hand-edited `services.json`.
- Matcher slugs are derived from group names: `ascii_downcase`, every run
  of non-`[a-z0-9]` → `_` (`Family` → `@family`).

## 3. Access rules live in `homelab.toml` — explicit allow/disallow (decided, Q-CAD2)

Each service/host entry in `homelab.toml` carries:

- `allowed_groups` — groups that may reach the service
- `disallowed_groups` — groups that may not

**If a group appears in both, disallow wins.** Omission from
`allowed_groups` is already a deny (default-deny, §4); `disallowed_groups`
records an explicit exclusion. Initially no service needs a
`disallowed_groups` entry.

**No hierarchy mechanism.** `Admin > Family > Friends` is only the general
expectation when _writing_ the lists below. It is **not** computed
inheritance: code must not expand `Friends` into `Family`/`Admin`, and
future services may break the hierarchy entirely. The explicit lists are
authoritative; `config validate` checks them against the TOML group list
and against the Caddyfile route handles (§4).

Initial policy (explicit lists, decided 2026-12-22):

| Service / host                                                            | `allowed_groups`             | Notes                                                                                                                                                                             |
| ------------------------------------------------------------------------- | ---------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `*Arr` stack (Sonarr, Radarr, Lidarr, Prowlarr, Bazarr, Recyclarr, Seerr) | `Admin`                      | No Caddy route today — backends are loopback-only. This binds any future route. Seerr's route is deferred (Q-D5).                                                                 |
| `videothek` (Jellyfin)                                                    | `Admin`, `Family`, `Friends` | `127.0.0.1:8096`                                                                                                                                                                  |
| `passwords` (Vaultwarden, on the NAS)                                     | `Admin`, `Family`            | `192.168.0.37:5555`. **Friends excluded** — least privilege; the old `@known` (any listed group) must not be kept once Friends exists. Existing Admin/Family access is unchanged. |
| NAS endpoints (future, e.g. `nas.parents.brennbach.de`)                   | `Admin`, `Family`            | Future hosts with group checks, not groups.                                                                                                                                       |
| Dashboard (future, deferred — Q-D5)                                       | `Admin`, `Family`, `Friends` | "For everyone" means every NetBird group — **never public/unauthenticated**. No route until the dashboard exists.                                                                 |
| Anything else under `*.brennbach.de`                                      | _(none)_                     | `abort` — fail closed.                                                                                                                                                            |

`Friends` does not exist in NetBird yet. Do **not** hand-edit the live
`Caddyfile` to add `@friends` handles until the group exists and
`daemon sync` generates the matcher — an undefined named matcher breaks
validation. The §4 target shape applies from the Phase 1 sync port on.

## 4. The Caddyfile — hand-written, target shape

- **Hand-written and versioned** (repo `Caddyfile`). Rust deploys it,
  `validate`s and `reload`s it — it never generates it. `config validate`
  cross-checks its route handles against the TOML `allowed_groups`.
- **Custom xcaddy build only** — IONOS DNS + `mholt/caddy-ratelimit`.
  The vanilla Homebrew `caddy` formula is unusable. Built by `install`
  and rebuilt by `update` only when the base version or a required module
  moves (`docs/UPDATE_AND_BACKUP.md` §2). Caddy runs as root with
  `HOME`/`XDG_*` under `/usr/local/services/caddy`; every Caddy call
  (`run`/`validate`/`reload`) gets the split Caddy `.env` (root, 0600,
  `IONOS_API_KEY` only) as real environment variables.
- Global block: `email scott@brennbach.de`;
  `order rate_limit before basicauth` (non-standard directive, no default
  position).
- Site block `*.brennbach.de`: `tls { dns ionos {$IONOS_API_KEY} }`
  (DNS-01). Then `import /usr/local/services/caddy/matchers.caddy`
  (generated, §5 — do not edit by hand).
- **One `handle @<group>` per allowed group** for each route, plus a
  fallback `handle { abort }`. The current live file uses `@known` for
  both routes; the target replaces it with the explicit handles from §3
  (e.g. `passwords`: `handle @admin` / `handle @family` only). `@known`
  is retired from access decisions (§5).
- Backends listen on loopback only, except Vaultwarden
  (`192.168.0.37:5555`). `passwords` keeps its brute-force protection,
  keyed by the client's NetBird address: `POST /identity/connect/token`
  10 per 5 min, `/admin*` 10 per 10 min → HTTP 429, and forwards
  `X-Real-IP {http.request.remote.host}` so Vaultwarden's own rate
  limits see the real client (T-09). Other routes have no rate limit.

## 5. `daemon sync` contract — matcher & `me/*.json` generation

Ported from `sync.sh` (verified 2026-12-21). This is the behaviour
Phase 1 must reproduce; byte-identical golden tests pin it.

**Fetch (fail-static on any error).** Token file mode must be 400 or 600;
`GET $NB_API/peers` with a 20 s timeout, token in a private header file,
never in `argv`. A `--peers-file` hidden flag reads peers from a local
file (integration-test entry point). Preflight: `services.json` `.groups`
must be a non-empty object; the peer list must be a non-empty JSON array.

**Matchers.** One `@<slug>` `remote_ip` matcher per group, in
`services.json` file order. Peer addresses come from `.ip`/`.ipv6` and
only `[0-9a-fA-F:.]` characters are accepted — API data is untrusted
text. A group with no members gets the unroutable placeholder
`192.0.2.255`, so the matcher syntax stays valid. Loopback injection
(see below) adds `LOCAL_ADDRS` to the `LOCAL_GROUPS` matchers.
**Legacy:** the generator also emits `@known` (union of all groups) in
the Phase 1 port so golden output stays byte-identical to `sync.sh` —
but no route may use it (§3–§4). Removing `@known` from generation is a
deliberate follow-up that updates the goldens; do not do it silently.

**`me/*.json` (dashboard data only — no Caddy route serves it yet).**
One file per overlay address:
`{name, groups (file order), greeting (first matching group's, default
"Welcome"), tiles (merged across groups, deduped by `url`, first
occurrence wins)}`. Peers in no listed group, or with no valid address,
are dropped. **Zero rows total → fail-static** (touch nothing).

**Loopback self-access (temporary).** While `/etc/hosts` points the
hostnames at `127.0.0.1`, `LOCAL_ADDRS` (default `127.0.0.1`) is injected
into `LOCAL_GROUPS` (default `Family`, space-separated). An unknown
`LOCAL_GROUPS` entry is a hard error. This must be removable
(`LOCAL_ACCESS=0`) when the Mac goes standalone — and while set, any
local process passes `@family`/`@known`.

**Fail-static.** Any NetBird API error, empty/malformed peer list, or
zero `me/` rows → exit non-zero, touch nothing. Last-known matchers
stay live.

**Change-gated apply.** Compare new `matchers.caddy` and `me/` against
the deployed ones before writing; only `caddy validate` + `caddy reload`
when matchers actually changed. Validate failure → restore the previous
file (`matchers.prev`); reload failure → restore the previous file too
(otherwise the next run compares equal and never retries). `me/` is
swapped via a staged rename, never edited in place. First run is
special: no valid Caddyfile/matchers to validate against yet, so no
validate — install validates right after. Dry-run (`DRY_RUN=1` /
`--dry-run`) writes to `./dry-run` and touches nothing; install's first
run uses `NO_RELOAD=1` semantics.

**Acceptance (Phase 1).** Sanitised fixture `peers.json` committed;
old `sync.sh` dry-run and new `daemon sync` dry-run produce
byte-identical `matchers.caddy` and `me/*.json` from the same inputs,
then one live run diffed before switching the `de.brennbach.caddy-sync`
plist.

## 6. What Caddy does and does not do; assessment

Caddy's job is only: TLS termination (wildcard, DNS-01), reverse proxying
to loopback/NAS backends, group-based allow/abort via generated
matchers, and Vaultwarden rate-limiting. It does **not** query NetBird,
manage NetBird policies/groups (manual in the dashboard), serve the
dashboard, or back itself up — the `Caddyfile` is versioned in git,
`services.json` is generated, and `matchers.caddy`/`me/` are regenerated
by `daemon sync` (`docs/UPDATE_AND_BACKUP.md` §3).

The shape is sensible for a one-Mac homelab, with two deliberate
non-"modern" choices: **polling** (300 s) instead of a NetBird webhook,
and **IP matchers** instead of identity-based auth (OIDC/forward-auth
would need an identity provider this setup does not have). Both are
contained here and do not leak into the rest of the system. The one
requirement that did _not_ follow modern guidance was `@known` for
`passwords` (any group, including future Friends, reaching the password
manager); §3 corrects it.
