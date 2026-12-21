#!/usr/bin/env bash
# sync.sh - build Caddy matchers and per-device dashboard JSON from NetBird.
#
# NetBird group membership is the source of truth. services.json only maps
# NetBird group names to dashboard tiles. Written for macOS (uses BSD `stat -f`).
#
# Layout (MUST match activate_services.sh §0 and services.nix §0):
#   /usr/local/services/caddy/caddy           custom Caddy binary (IONOS DNS + rate_limit)
#   /usr/local/services/caddy/.env            IONOS_API_KEY=...        (0600 root)
#   /usr/local/services/caddy/Caddyfile       deployed by activate_services.sh
#   /usr/local/services/caddy/matchers.caddy  written HERE, imported by the Caddyfile
#   /usr/local/services/caddy/services.json   group -> dashboard tiles
#   /usr/local/services/caddy/netbird.token   NetBird API token        (0600 root)
#
# Runs as root from a LaunchDaemon every 300s (services.nix), and once from
# activate_services.sh with NO_RELOAD=1.
#
# Test without touching the system:
#   NB_PEERS_FILE=peers.json SERVICES=services.json DRY_RUN=1 ./sync.sh
set -euo pipefail

# System tools first: a Nix coreutils `stat` would not understand `-f '%Lp'`.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin${PATH:+:$PATH}"

SCRIPT_VERSION="2026-10-01.01"

# ---- Configuration (override via environment) -------------------------------
CADDY_DIR="${CADDY_DIR:-/usr/local/services/caddy}"
CADDY_BIN="${CADDY_BIN:-${CADDY_DIR}/caddy}"
CADDY_ENV="${CADDY_ENV:-${CADDY_DIR}/.env}"
NB_API="${NB_API:-https://api.netbird.io/api}"
NB_TOKEN_FILE="${NB_TOKEN_FILE:-${CADDY_DIR}/netbird.token}"
SERVICES="${SERVICES:-${CADDY_DIR}/services.json}"
MATCHERS_OUT="${MATCHERS_OUT:-${CADDY_DIR}/matchers.caddy}"
CADDYFILE="${CADDYFILE:-${CADDY_DIR}/Caddyfile}"
WEB_ROOT="${WEB_ROOT:-${CADDY_DIR}/dashboard}"
NB_PEERS_FILE="${NB_PEERS_FILE:-}"   # optional: read peers from a local file
DRY_RUN="${DRY_RUN:-0}"              # 1 = write results to DRY_OUT, change nothing
DRY_OUT="${DRY_OUT:-./dry-run}"
NO_RELOAD="${NO_RELOAD:-0}"          # 1 = write files, do not touch the running Caddy
QUIET="${QUIET:-0}"                  # 1 = no "No changes." line (the 5-minute daemon)

# ---- THIS MACHINE'S OWN ACCESS (temporary) -----------------------------------
# While the Mac also uses its own services, /etc/hosts points the Caddy
# hostnames at 127.0.0.1 (activate_services.sh §5). Those requests arrive from
# loopback, which is in no NetBird peer list - so without this the Mac would
# lock itself out.
#
# WHEN THE MAC GOES STANDALONE: set LOCAL_ADDRS="" (or delete the next line) and
# run `sudo LOCAL_ACCESS=0 ./activate_services.sh` to drop the hosts entries.
#
# Note: any local process on the Mac passes @family and @known while this is set.
# Only IPv4 loopback: the hosts block is IPv4 only.
# `-` not `:-`, so LOCAL_ADDRS="" on the command line really disables it.
LOCAL_ADDRS="${LOCAL_ADDRS-127.0.0.1}"
LOCAL_GROUPS="${LOCAL_GROUPS-Family}"   # space-separated services.json group names

ADDR_RE='^[0-9a-fA-F:.]+$'           # only IP-address characters are accepted
EMPTY_ADDR="192.0.2.255"             # TEST-NET-1: never routable, matches nobody

die() { echo "sync.sh: $*" >&2; exit 1; }

# The Caddyfile reads {$IONOS_API_KEY}, and that is resolved by whichever
# process parses it - `validate` and `reload` as much as `run`. So every Caddy
# call here gets .env as real environment variables, plus the same HOME/XDG
# values the daemon has (services.nix), so nothing lands in the wrong place.
caddy_cmd() {
  local envargs=() line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) ;; *) envargs+=("$line") ;; esac
  done < "$CADDY_ENV"
  env HOME="$CADDY_DIR" XDG_DATA_HOME="${CADDY_DIR}/data" XDG_CONFIG_HOME="${CADDY_DIR}/config" \
      ${envargs[@]+"${envargs[@]}"} "$CADDY_BIN" "$@"
}

# ---- Preflight --------------------------------------------------------------
for bin in curl jq; do
  command -v "$bin" >/dev/null || die "missing dependency: $bin"
done
if [ "$DRY_RUN" != 1 ]; then
  [ -x "$CADDY_BIN" ] || die "Caddy binary not found: $CADDY_BIN (run activate_services.sh)"
  [ -f "$CADDY_ENV" ] || die "env file not found: $CADDY_ENV (run activate_services.sh)"
fi
[ -f "$SERVICES" ] || die "services file not found: $SERVICES"
jq -e '.groups | type == "object" and length > 0' "$SERVICES" >/dev/null \
  || die "$SERVICES needs a non-empty \"groups\" object"

# A typo here would silently leave the Mac locked out (or open), so check it.
for a in $LOCAL_ADDRS; do
  [[ "$a" =~ $ADDR_RE ]] || die "LOCAL_ADDRS entry is not an IP address: $a"
done
if [ -n "$LOCAL_ADDRS" ]; then
  [ -n "$LOCAL_GROUPS" ] || die "LOCAL_ADDRS is set but LOCAL_GROUPS is empty"
  for g in $LOCAL_GROUPS; do
    jq -e --arg g "$g" '.groups | has($g)' "$SERVICES" >/dev/null \
      || die "LOCAL_GROUPS names \"$g\", which is not a group in $SERVICES"
  done
fi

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
  jq -r --slurpfile svc "$SERVICES" --arg ADDR "$ADDR_RE" --arg EMPTY "$EMPTY_ADDR" \
        --arg LOCAL "$LOCAL_ADDRS" --arg LGROUPS "$LOCAL_GROUPS" '
    def addr_ok: select(. != null and . != "" and test($ADDR));
    ($LOCAL   | split(" ") | map(select(. != ""))) as $local
    | ($LGROUPS | split(" ") | map(select(. != ""))) as $lg
    | . as $peers
    | ($svc[0].groups | keys_unsorted) as $names
    | [ $names[] as $g
        | { name: ($g | ascii_downcase | gsub("[^a-z0-9]+"; "_")),
            ips:  ( [ $peers[]
                      | select(any(.groups[]?; .name == $g))
                      | (.ip, .ipv6) | addr_ok ]
                    + (if any($lg[]; . == $g) then $local else [] end) ) } ] as $rows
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
FIRST_RUN=0
[ -f "$MATCHERS_OUT" ] || FIRST_RUN=1
MATCH_CHANGED=1
ME_CHANGED=1
if [ "$FIRST_RUN" = 0 ] && cmp -s "$WORK/matchers.caddy" "$MATCHERS_OUT"; then MATCH_CHANGED=0; fi
if [ -d "$ME_DIR" ] && diff -rq "$WORK/me" "$ME_DIR" >/dev/null 2>&1; then ME_CHANGED=0; fi

if [ "$MATCH_CHANGED" = 0 ] && [ "$ME_CHANGED" = 0 ]; then
  [ "$QUIET" = 1 ] || echo "No changes."
  exit 0
fi

if [ "$MATCH_CHANGED" = 1 ]; then
  [ "$FIRST_RUN" = 1 ] || cp -p "$MATCHERS_OUT" "$WORK/matchers.prev"
  mkdir -p "$(dirname "$MATCHERS_OUT")"
  install -m 0644 "$WORK/matchers.caddy" "$MATCHERS_OUT"
  # The Caddyfile imports this file, so on the very first run there is nothing
  # valid to check against yet; activate_services.sh validates right after.
  if [ "$FIRST_RUN" = 0 ] && [ -f "$CADDYFILE" ]; then
    if ! VALIDATE_OUT="$(caddy_cmd validate --config "$CADDYFILE" --adapter caddyfile 2>&1)"; then
      printf '%s\n' "$VALIDATE_OUT" >&2
      install -m 0644 "$WORK/matchers.prev" "$MATCHERS_OUT"
      die "Caddy validation failed; previous matchers restored"
    fi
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

if [ "$MATCH_CHANGED" = 1 ] && [ "$NO_RELOAD" != 1 ]; then
  if ! RELOAD_OUT="$(caddy_cmd reload --config "$CADDYFILE" --adapter caddyfile 2>&1)"; then
    printf '%s\n' "$RELOAD_OUT" >&2
    # Put the old file back, or the next run would compare equal and never
    # retry the reload: new matchers on disk, old ones live in Caddy.
    [ "$FIRST_RUN" = 1 ] || install -m 0644 "$WORK/matchers.prev" "$MATCHERS_OUT"
    die "Caddy reload failed (is the daemon running?); will retry next run"
  fi
fi
echo "Sync complete."
