# Homeland Zero-Trust Architecture Plan

## Executive Summary

This architecture implements a **Hub-and-Spoke, Device-Trust, Zero-Trust-style model**. The Mac mini acts as the central gateway and authorization layer. Access is determined by the NetBird (WireGuard) address of the connecting device, which is cryptographically bound to that device's key. **NetBird group membership is the single source of truth**: a small script reads it through the NetBird API and generates the Caddy authorization matchers and the per-device dashboard data. Requests from addresses that belong to no authorized group have their connection aborted without any HTTP response.

---

## The Three-Layer Security Specification

### Layer 1: Network (NetBird)

- **Topology:** Hub-and-Spoke. All client traffic must flow through the Mac mini.
- **Enrollment:** Devices join with **one-off setup keys**, one per device, with a short expiry and an auto-assigned group (Family, Friends, or Endpoints). No user logins.
  - A one-off key can be used only once. After enrollment the device authenticates with its own WireGuard keypair, so the spent key is useless to anyone else.
  - NetBird's docs advise against setup keys for end-user devices (they expect SSO for people). Skipping user logins is a deliberate trade-off here, which is why keys must be one-off and short-lived.
  - To revoke a device, delete the peer in NetBird. The tunnel is cut immediately.
- **Routing Rules (NetBird Policies):** Delete the default allow-all policy first.
  - `Family-Devices` -> `Mac-Gateway`: **TCP 443 only** (optionally UDP 443 for HTTP/3)
  - `Friends-Devices` -> `Mac-Gateway`: **TCP 443 only**
  - `Mac-Gateway` -> `Endpoints` (e.g., remote NAS): only the port(s) Caddy proxies to
  - *Note:* Clients cannot ping each other or reach the Endpoints. They can only see the Mac, and only on port 443. Backend services (e.g., port 8989) stay bound to `127.0.0.1` and need no policy, because Caddy reaches them locally.
- **Addressing:** NetBird peers receive an IPv4 address (default range `100.64.0.0/10`) and, depending on your NetBird version, an IPv6 address. The sync script includes both in the matchers so a device is never locked out by connecting over IPv6. A peer's IP can be pinned through the NetBird API if you want it to stay fixed.

### Layer 2: Proxy & Authorization (Caddy)

Caddy intercepts all traffic hitting the Mac's NetBird IP and enforces authorization with named matchers (`remote_ip`) that `sync.sh` generates.

- **TLS:** Certificates come from an ACME **DNS-01 challenge**, so nothing needs to be reachable from the internet. Point your hostnames at the Mac's NetBird address.
- **Local Services:** Caddy reverse-proxies to `127.0.0.1` (e.g., Passwords / Vaultwarden).
- **Remote Endpoints:** For NAS devices not on the Mac's LAN, Caddy reverse-proxies the request back into the NetBird mesh to the Endpoint's NetBird IP (e.g., `100.64.0.20`).
- **Abort on unauthorized:** Requests that match no authorized group hit a `handle { abort }` block, which closes the connection without a response. The TLS handshake has already completed by then, so this is not true stealth. The real protection is Layer 1, where unauthorized peers cannot reach the Mac at all.

**Structural Caddyfile Example:**

```caddyfile
# Matchers must be imported INSIDE each site block (named matchers are site-scoped).
# The generated file defines @family, @friends (one per group in services.json) and @known.

home.yourdomain.com {
    import /etc/caddy/matchers.caddy

    handle @known {
        # Per-device data: each caller can only ever read their own file.
        handle /api/me {
            root * /usr/local/var/homeland/dashboard
            rewrite * /me/{remote_host}.json
            header Cache-Control no-store
            file_server
        }
        # Static React build (contains no endpoints or device data).
        handle {
            root * /usr/local/var/homeland/dashboard/site
            try_files {path} /index.html
            file_server
        }
    }
    handle { abort }
}

passwords.yourdomain.com {
    import /etc/caddy/matchers.caddy

    handle @family {
        reverse_proxy 127.0.0.1:8080   # Vaultwarden; adjust to your port
    }
    handle { abort }
}

nas.yourdomain.com {
    import /etc/caddy/matchers.caddy

    handle @family {
        reverse_proxy 100.64.0.20:80   # Proxies over NetBird to the Endpoint
    }
    handle { abort }
}
```

### Layer 3: Application & Dashboard Layer

- **Native Apps (e.g., Vaultwarden):** Rely entirely on their native app authentication (Master Passwords) once Layers 1 and 2 are passed.
- **Dashboard (IP-based personalization, not SSO):** A static React application with no custom backend. It personalizes the UI only; real access control stays in Layer 2.

**The Static Dashboard Flow:**

1. Caddy serves the React static build. The build contains no endpoints and no device list.
2. The React frontend fetches `/api/me`.
3. Caddy rewrites that request to `/me/<caller's NetBird address>.json` and serves that one file. Nobody can request another device's file, because the path is built from the connecting address, not from anything the client sends.
4. The file contains only that device's display name, group(s), greeting, and permitted service tiles, for example:

   ```json
   {
     "name": "Example iPhone",
     "groups": ["Family"],
     "greeting": "Welcome home",
     "tiles": [
       { "name": "Passwords", "url": "https://passwords.yourdomain.com" },
       { "name": "NAS", "url": "https://nas.yourdomain.com" }
     ]
   }
   ```

5. React renders the greeting and the tiles. Tiles are cosmetic; keep them consistent with the Caddy site blocks, which enforce access.

---

## Single Source of Truth & Automation

**Who belongs to which group** lives in NetBird only. A device's group is set by the auto-group of the one-off key it enrolled with, and its display name is the peer name (rename peers in the NetBird dashboard). The only hand-maintained file is `services.json`, which maps NetBird group names to dashboard tiles. That is configuration, not identity.

### File layout

| Path | Purpose |
| --- | --- |
| `/etc/caddy/Caddyfile` | Hand-written Caddy config |
| `/etc/caddy/services.json` | Hand-maintained: group name -> greeting and tiles |
| `/etc/caddy/matchers.caddy` | Generated: `@family`, `@friends`, `@known` |
| `/etc/caddy/netbird.token` | NetBird API token, mode `600` |
| `/usr/local/var/homeland/dashboard/site/` | React static build |
| `/usr/local/var/homeland/dashboard/me/` | Generated: one JSON file per device address |
| `/usr/local/bin/sync.sh` | The sync script below |

On macOS you cannot create `/srv` on the system volume, which is why the dashboard lives under `/usr/local/var`.

### `services.json`

Group names must match the NetBird group names exactly. Each listed group gets a matcher named after it in lowercase (`Family` -> `@family`).

```json
{
  "groups": {
    "Family": {
      "greeting": "Welcome home",
      "tiles": [
        { "name": "Passwords", "url": "https://passwords.yourdomain.com" },
        { "name": "NAS", "url": "https://nas.yourdomain.com" }
      ]
    },
    "Friends": {
      "greeting": "Welcome",
      "tiles": [
        { "name": "Media", "url": "https://media.yourdomain.com" }
      ]
    }
  }
}
```

### NetBird API access

- Create a **service user** in NetBird with a personal access token, and give it the lowest role that can still list peers.
- Save the token to `/etc/caddy/netbird.token` and run `chmod 600` on it. The script refuses to run if the permissions are looser.
- The script calls `GET /api/peers`, which returns each peer's name, IP addresses, and groups. The base URL is `https://api.netbird.io/api` on NetBird Cloud. If you self-host, set `NB_API`.

### `sync.sh`

What it does, in order:

1. Fetches the peer list. On any API error or an empty/malformed list it exits **without touching anything**, so the last-known config stays active.
2. Generates `matchers.caddy`. A group with no members gets a never-routable placeholder address so the syntax stays valid and nobody matches.
3. Generates one JSON file per overlay address (IPv4 and IPv6) for peers in a group listed in `services.json`.
4. Applies only what changed. Matchers are validated with `caddy validate` and rolled back on failure. The per-device directory is swapped in with a rename.
5. Runs `caddy reload` only when the matchers changed.

Only characters that can appear in an IP address are accepted from the API, so a malformed value can never be injected into the Caddy config or a file name.

```bash
#!/usr/bin/env bash
# sync.sh - build Caddy matchers and per-device dashboard JSON from NetBird.
#
# NetBird group membership is the source of truth. services.json only maps
# NetBird group names to dashboard tiles. Written for macOS (uses `stat -f`).
#
# Test without touching the system:
#   NB_PEERS_FILE=peers.json SERVICES=services.json DRY_RUN=1 ./sync.sh
set -euo pipefail

# ---- Configuration (override via environment) -------------------------------
NB_API="${NB_API:-https://api.netbird.io/api}"
NB_TOKEN_FILE="${NB_TOKEN_FILE:-/etc/caddy/netbird.token}"
SERVICES="${SERVICES:-/etc/caddy/services.json}"
MATCHERS_OUT="${MATCHERS_OUT:-/etc/caddy/matchers.caddy}"
CADDYFILE="${CADDYFILE:-/etc/caddy/Caddyfile}"
WEB_ROOT="${WEB_ROOT:-/usr/local/var/homeland/dashboard}"
NB_PEERS_FILE="${NB_PEERS_FILE:-}"   # optional: read peers from a local file
DRY_RUN="${DRY_RUN:-0}"              # 1 = write results to DRY_OUT, change nothing
DRY_OUT="${DRY_OUT:-./dry-run}"

ADDR_RE='^[0-9a-fA-F:.]+$'           # only IP-address characters are accepted
EMPTY_ADDR="192.0.2.255"             # TEST-NET-1: never routable, matches nobody

die() { echo "sync.sh: $*" >&2; exit 1; }

# ---- Preflight --------------------------------------------------------------
for bin in curl jq; do
  command -v "$bin" >/dev/null || die "missing dependency: $bin"
done
[ "$DRY_RUN" = 1 ] || command -v caddy >/dev/null || die "missing dependency: caddy"
[ -f "$SERVICES" ] || die "services file not found: $SERVICES"
jq -e '.groups | type == "object" and length > 0' "$SERVICES" >/dev/null \
  || die "$SERVICES needs a non-empty \"groups\" object"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ---- 1. Fetch peers from NetBird (fail static on any error) ------------------
PEERS="$WORK/peers.json"
if [ -n "$NB_PEERS_FILE" ]; then
  cp "$NB_PEERS_FILE" "$PEERS"
else
  [ -f "$NB_TOKEN_FILE" ] || die "token file not found: $NB_TOKEN_FILE"
  case "$(stat -f '%Lp' "$NB_TOKEN_FILE")" in
    400|600) ;;
    *) die "token file must have mode 600 or 400: $NB_TOKEN_FILE" ;;
  esac
  # Header goes through a private file so the token never shows up in `ps`.
  printf 'Authorization: Token %s\n' "$(<"$NB_TOKEN_FILE")" > "$WORK/auth.hdr"
  curl -sf --max-time 20 -H "Accept: application/json" -H @"$WORK/auth.hdr" \
    "$NB_API/peers" -o "$PEERS" || die "NetBird API request failed; keeping current config"
fi
jq -e 'type == "array" and length > 0' "$PEERS" >/dev/null \
  || die "peer list is empty or malformed; keeping current config"

# ---- 2. Caddy matchers: @<group> per services.json group, plus @known --------
{
  echo "# Generated by sync.sh from NetBird group membership. Do not edit."
  jq -r --slurpfile svc "$SERVICES" --arg ADDR "$ADDR_RE" --arg EMPTY "$EMPTY_ADDR" '
    def addr_ok: select(. != null and . != "" and test($ADDR));
    . as $peers
    | ($svc[0].groups | keys_unsorted) as $names
    | [ $names[] as $g
        | { name: ($g | ascii_downcase | gsub("[^a-z0-9]+"; "_")),
            ips:  [ $peers[]
                    | select(any(.groups[]?; .name == $g))
                    | (.ip, .ipv6) | addr_ok ] } ] as $rows
    | ($rows[], { name: "known", ips: ([$rows[].ips[]] | unique) })
    | "@\(.name) remote_ip \(if (.ips | length) > 0 then .ips else [$EMPTY] end | join(" "))"
  ' "$PEERS"
} > "$WORK/matchers.caddy"

# ---- 3. Per-device dashboard JSON (one file per overlay address) -------------
mkdir "$WORK/me"
ROWS="$(jq -c --slurpfile svc "$SERVICES" --arg ADDR "$ADDR_RE" '
  ($svc[0].groups) as $G
  | .[]
  | . as $p
  | [ ($G | keys_unsorted[])
      | select(. as $k | $p.groups // [] | any(.[]; .name == $k)) ] as $mine
  | select(($mine | length) > 0)
  | { addrs: [ $p.ip, $p.ipv6 | select(. != null and . != "" and test($ADDR)) ],
      doc: { name:     $p.name,
             groups:   $mine,
             greeting: ($G[$mine[0]].greeting // "Welcome"),
             tiles:    ( [ $mine[] | $G[.].tiles[]? ]
                         | reduce .[] as $t ([];
                             if any(.[]; .url == $t.url) then . else . + [$t] end) ) } }
  | select((.addrs | length) > 0)
' "$PEERS")"
[ -n "$ROWS" ] || die "no peers belong to a group listed in $SERVICES; keeping current config"

while IFS= read -r row; do
  doc="$(jq -c '.doc' <<<"$row")"
  while IFS= read -r addr; do
    printf '%s\n' "$doc" > "$WORK/me/$addr.json"
  done < <(jq -r '.addrs[]' <<<"$row")
done <<<"$ROWS"

# ---- Dry run: show results and stop ------------------------------------------
if [ "$DRY_RUN" = 1 ]; then
  rm -rf "$DRY_OUT"; mkdir -p "$DRY_OUT"
  cp "$WORK/matchers.caddy" "$DRY_OUT/matchers.caddy"
  cp -R "$WORK/me" "$DRY_OUT/me"
  echo "Dry run complete; results in $DRY_OUT"
  exit 0
fi

# ---- 4. Apply only what changed ----------------------------------------------
ME_DIR="$WEB_ROOT/me"
MATCH_CHANGED=1
ME_CHANGED=1
if [ -f "$MATCHERS_OUT" ] && cmp -s "$WORK/matchers.caddy" "$MATCHERS_OUT"; then MATCH_CHANGED=0; fi
if [ -d "$ME_DIR" ] && diff -rq "$WORK/me" "$ME_DIR" >/dev/null 2>&1; then ME_CHANGED=0; fi

if [ "$MATCH_CHANGED" = 0 ] && [ "$ME_CHANGED" = 0 ]; then
  echo "No changes."
  exit 0
fi

if [ "$MATCH_CHANGED" = 1 ]; then
  [ -f "$MATCHERS_OUT" ] && cp -p "$MATCHERS_OUT" "$WORK/matchers.prev"
  install -m 0644 "$WORK/matchers.caddy" "$MATCHERS_OUT"
  if ! caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null; then
    [ -f "$WORK/matchers.prev" ] && install -m 0644 "$WORK/matchers.prev" "$MATCHERS_OUT"
    die "Caddy validation failed; previous matchers restored"
  fi
fi

if [ "$ME_CHANGED" = 1 ]; then
  mkdir -p "$WEB_ROOT"
  STAGE="$WEB_ROOT/.me.new"
  rm -rf "$STAGE" "$ME_DIR.old"
  cp -R "$WORK/me" "$STAGE"
  chmod -R a+rX "$STAGE"
  [ -d "$ME_DIR" ] && mv "$ME_DIR" "$ME_DIR.old"
  mv "$STAGE" "$ME_DIR"
  rm -rf "$ME_DIR.old"
fi

if [ "$MATCH_CHANGED" = 1 ]; then
  caddy reload --config "$CADDYFILE" --adapter caddyfile
fi
echo "Sync complete."
```

### Install and test

```bash
sudo install -m 0755 sync.sh /usr/local/bin/sync.sh

# Dry run against a saved copy of the peer list. Touches nothing on the system.
# Check that matchers.caddy and the me/ files look right before going live.
NB_PEERS_FILE=peers.json SERVICES=services.json DRY_RUN=1 ./sync.sh

# Live run
sudo /usr/local/bin/sync.sh
```

### Run it automatically (launchd)

Save as `/Library/LaunchDaemons/com.homeland.sync.plist`, then run `sudo launchctl load /Library/LaunchDaemons/com.homeland.sync.plist`. The script only reloads Caddy when something changed, so a short interval is cheap.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.homeland.sync</string>
  <key>ProgramArguments</key>
  <array><string>/usr/local/bin/sync.sh</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardErrorPath</key><string>/var/log/homeland-sync.log</string>
</dict>
</plist>
```

### Day-to-day workflow

**Add a device**

1. In NetBird, create a one-off setup key with a short expiry and the right auto-group (Family, Friends, or Endpoints).
2. Enroll the device with that key.
3. Rename the peer in NetBird to the display name you want on the dashboard.
4. Wait for the next sync, or run `sudo /usr/local/bin/sync.sh`.

**Remove a device**

1. Delete the peer in NetBird. Its tunnel is cut immediately.
2. The next sync removes it from the matchers and deletes its dashboard file.

---

## Hardening Checklist

- Delete NetBird's default allow-all policy. Limit client policies to TCP 443.
- Use one-off, short-lived setup keys. Never reuse a key across devices.
- Give the NetBird API service user the lowest role that can list peers. Keep the token file at mode `600`.
- Bind Vaultwarden and every other backend to `127.0.0.1` only.
- Keep the macOS firewall on and keep the OS, NetBird, and Caddy patched. The Mac mini is a single point of failure and the highest-value target in the design.
- Keep `services.json` tiles consistent with the Caddy site blocks. Tiles are cosmetic; Caddy enforces access.
- Back up the Caddyfile, `services.json`, and your NetBird configuration. The matchers and per-device files are regenerated, so they need no backup.

## Status of this document

- `sync.sh` passed a `bash -n` syntax check. Its `jq` filters were reviewed but **not executed**, because `jq` was unavailable where this was written. Run the dry-run command above first and inspect the output.
- The `/api/me` rewrite, the IPv6 file names, and the launchd setup are untested. Verify them on your own Mac before relying on them.
- NetBird roles, IPv6 support, and API fields differ between versions and between Cloud and self-hosted setups. Check them against your own instance.
