#!/bin/bash
#
# activate_services.sh - Caddy (IONOS DNS-01) and NetBird: the parts that
# nix-darwin cannot express.
#
#   1. builds Caddy with the IONOS DNS and rate_limit modules (only if the
#      binary is missing or lacks one of them)
#   2. stores the IONOS API key (only if it is not stored yet)
#   3. stores the NetBird API token for sync.sh (only if not stored yet)
#   4. deploys services.json, generates matchers.caddy (sync.sh), validates,
#      then deploys the Caddyfile
#   5. points this machine's own Caddy hostnames at itself in /etc/hosts
#      (LOCAL_ACCESS=0 removes that again)
#   6. logs NetBird in (only if it is not logged in yet)
#   7. restarts Caddy
#
# RUN ORDER:   darwin-rebuild switch --flake .#<hostname>
#              sudo ./activate_services.sh
#
# bootstrap_nix.sh calls this for you. Re-running is safe and is how you
# deploy a changed Caddyfile:
#
#   sudo ./activate_services.sh                  deploy + restart
#   sudo REBUILD_CADDY=1 ./activate_services.sh  also rebuild the Caddy binary
#
# The Caddyfile is taken from the directory THIS SCRIPT lives in, not from the
# current directory.

set -euo pipefail

# /run/current-system/sw/bin is where nix-darwin puts go, xcaddy and netbird.
# It does not exist on PATH in a shell that started before the first switch.
export PATH="${PATH:+$PATH:}/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Bump on every change, so a stale copy on the target machine is visible.
SCRIPT_VERSION="2026-10-01.01"
echo "--- $(basename "$0") $SCRIPT_VERSION ---" >&2

###############################################################################
## §0 Inventory - MUST match services.nix §0 (caddy.dir)
###############################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ROOT="/usr/local/services"
CADDY_DIR="${ROOT}/caddy"
CADDY_BIN="${CADDY_DIR}/caddy"
CADDY_ENV="${CADDY_DIR}/.env"
CADDY_LABEL="de.brennbach.caddy"
CADDYFILE_SRC="${SCRIPT_DIR}/Caddyfile"
SERVICES_SRC="${SCRIPT_DIR}/services.json"
SERVICES_DST="${CADDY_DIR}/services.json"
NB_TOKEN_FILE="${CADDY_DIR}/netbird.token"
MATCHERS_OUT="${CADDY_DIR}/matchers.caddy"
LIBEXEC="/usr/local/libexec/brennbach"      # MUST match services.nix (libexec)
SYNC_BIN="${LIBEXEC}/sync.sh"

# Modules the Caddyfile needs. The binary is rebuilt when one is missing.
CADDY_MODULES=(github.com/caddy-dns/ionos github.com/mholt/caddy-ratelimit)
CADDY_MODULE_IDS=(dns.providers.ionos http.handlers.rate_limit)

# 1 = this Mac reaches its own services via 127.0.0.1 (/etc/hosts block).
# 0 = remove that block. Pair with LOCAL_ADDRS="" in sync.sh.
LOCAL_ACCESS="${LOCAL_ACCESS:-1}"

HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"
HOSTS_BEGIN="# BEGIN brennbach-caddy (managed by activate_services.sh, do not edit)"
HOSTS_END="# END brennbach-caddy"

###############################################################################

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
skip() { printf '\033[0;90m   -\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Caddy's own storage (certificates, account keys). Under launchd there is no
# $HOME and the working directory is read-only, so services.nix sets these same
# variables on the daemon. Anything this script runs as Caddy must agree.
caddy_env() {
  env HOME="$CADDY_DIR" \
      XDG_DATA_HOME="${CADDY_DIR}/data" \
      XDG_CONFIG_HOME="${CADDY_DIR}/config" \
      "$@"
}

# Every hostname the Caddyfile answers for, from its `@name host a.b.c` matchers.
caddy_hostnames() {
  awk '/^[[:space:]]*@[A-Za-z0-9_-]+[[:space:]]+host[[:space:]]/ {
         for (i = 3; i <= NF; i++) print $i
       }' "$CADDYFILE_SRC" | sort -u
}

# Rewrites ONE marked block in the hosts file and leaves every other line
# alone. The block is rebuilt from the Caddyfile on each run, so a hostname
# removed from the Caddyfile disappears from here too.
sync_hosts() {
  local names tmp
  if [ "$LOCAL_ACCESS" = "1" ]; then
    names="$(caddy_hostnames | tr '\n' ' ')"
    names="${names% }"
  else
    names=""
  fi

  tmp="$(mktemp)"
  awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" \
      '$0 == b { skip = 1; next } $0 == e { skip = 0; next } !skip' \
      "$HOSTS_FILE" > "$tmp"
  if [ -n "$names" ]; then
    printf '%s\n127.0.0.1 %s\n%s\n' "$HOSTS_BEGIN" "$names" "$HOSTS_END" >> "$tmp"
  fi
  # cat into the file rather than mv over it: keeps its owner, mode and inode.
  cat "$tmp" > "$HOSTS_FILE"
  rm -f "$tmp"
  HOSTS_NAMES="$names"
}

###############################################################################
## §1 Preflight
###############################################################################

say "Preflight"

[ "$(uname -s)" = "Darwin" ] || die "macOS only."
[ "$(id -u)" -eq 0 ] || die "Run with sudo."
[ -f "$CADDYFILE_SRC" ] || die "No Caddyfile next to this script (${SCRIPT_DIR})."
command -v netbird >/dev/null 2>&1 \
  || die "netbird not found on PATH. Did 'darwin-rebuild switch' run?"
launchctl print "system/${CADDY_LABEL}" >/dev/null 2>&1 \
  || die "${CADDY_LABEL} is not loaded. Run 'darwin-rebuild switch' first - it installs the daemon."
[ -x "$SYNC_BIN" ] \
  || die "${SYNC_BIN} is missing. Run 'darwin-rebuild switch' first - it installs it."
command -v jq >/dev/null 2>&1 \
  || die "jq not found on PATH (services.nix installs it). Did 'darwin-rebuild switch' run?"
[ -f "$SERVICES_SRC" ] || [ -f "$SERVICES_DST" ] \
  || die "No services.json next to this script (${SCRIPT_DIR}) and none deployed yet."
ok "preflight"

mkdir -p "$CADDY_DIR"

###############################################################################
## §2 Caddy binary
###############################################################################

say "Caddy binary"

NEED_BUILD=0
if [ ! -x "$CADDY_BIN" ] || [ "${REBUILD_CADDY:-0}" = "1" ]; then
  NEED_BUILD=1
else
  # A binary from before rate_limit was added still runs - it just rejects the
  # new Caddyfile. Look for the modules instead of waiting for that.
  MODS="$(caddy_env "$CADDY_BIN" list-modules 2>/dev/null || true)"
  for id in "${CADDY_MODULE_IDS[@]}"; do
    grep -qx "$id" <<<"$MODS" || { NEED_BUILD=1; warn "binary lacks module $id - rebuilding"; }
  done
fi

if [ "$NEED_BUILD" = "1" ]; then
  # xcaddy must not run as root: its Go cache would end up root-owned in the
  # admin's home. It also cannot use root's TMPDIR or a read-only working
  # directory, so it gets a scratch directory of its own.
  ADMIN="${SUDO_USER:-}"
  { [ -n "$ADMIN" ] && [ "$ADMIN" != "root" ]; } \
    || die "Cannot tell which admin user to build as. Run it as: sudo ./activate_services.sh (from your own account)."
  command -v xcaddy >/dev/null 2>&1 || die "xcaddy not found on PATH (services.nix installs it)."
  command -v go     >/dev/null 2>&1 || die "go not found on PATH (services.nix installs it)."

  BUILD_DIR="$(mktemp -d)"
  chown "$ADMIN" "$BUILD_DIR"
  say "Building Caddy with: ${CADDY_MODULES[*]} (a minute or two)"
  WITH_ARGS=()
  for m in "${CADDY_MODULES[@]}"; do WITH_ARGS+=(--with "$m"); done
  ( cd "$BUILD_DIR" && sudo -u "$ADMIN" -H env "PATH=$PATH" "TMPDIR=$BUILD_DIR" \
      xcaddy build "${WITH_ARGS[@]}" --output "${BUILD_DIR}/caddy-custom" ) \
    || { rm -rf "$BUILD_DIR"; die "xcaddy build failed - read the output above."; }

  install -o root -g wheel -m 755 "${BUILD_DIR}/caddy-custom" "$CADDY_BIN"
  rm -rf "$BUILD_DIR"
  ok "built $CADDY_BIN"
else
  skip "binary exists and has ${CADDY_MODULE_IDS[*]} (REBUILD_CADDY=1 to force a rebuild)"
fi

###############################################################################
## §3 IONOS API key
###############################################################################

say "IONOS API key"

if [ ! -f "$CADDY_ENV" ]; then
  [ -t 0 ] || die "Need a terminal to ask for the IONOS API key."
  IONOS_API_KEY=""
  read -rsp "Enter IONOS API Key (format: public.private): " IONOS_API_KEY || true
  echo
  [ -n "$IONOS_API_KEY" ] || die "Empty API key."
  ( umask 077; printf 'IONOS_API_KEY=%s\n' "$IONOS_API_KEY" > "$CADDY_ENV" )
  unset IONOS_API_KEY
  chown root:wheel "$CADDY_ENV"
  chmod 600 "$CADDY_ENV"
  ok "stored in $CADDY_ENV (0600)"
else
  skip "$CADDY_ENV exists"
fi

###############################################################################
## §3b NetBird API token (read by sync.sh)
###############################################################################

say "NetBird API token"

# sync.sh only READS the peer list. Create a separate service user in the
# NetBird dashboard (Team > Service Users) with the read-only role and make the
# token under that user, not under your admin account: this file sits on a
# machine that every family device can reach.
if [ ! -f "$NB_TOKEN_FILE" ]; then
  [ -t 0 ] || die "Need a terminal to ask for the NetBird API token."
  NB_API_TOKEN=""
  read -rsp "Enter NetBird API token (read-only service user): " NB_API_TOKEN || true
  echo
  [ -n "$NB_API_TOKEN" ] || die "Empty API token."
  ( umask 077; printf '%s\n' "$NB_API_TOKEN" > "$NB_TOKEN_FILE" )
  unset NB_API_TOKEN
  chown root:wheel "$NB_TOKEN_FILE"
  chmod 600 "$NB_TOKEN_FILE"
  ok "stored in $NB_TOKEN_FILE (0600)"
else
  skip "$NB_TOKEN_FILE exists"
fi

###############################################################################
## §4 Access matchers and Caddyfile: validate FIRST, then deploy
###############################################################################

say "Access matchers"

# The Caddyfile imports matchers.caddy, so it cannot even be validated until
# that file exists. sync.sh generates it from NetBird (it is root-owned and
# installed by services.nix; the daemon reruns it every 5 minutes).
if [ -f "$SERVICES_SRC" ]; then
  install -o root -g wheel -m 644 "$SERVICES_SRC" "$SERVICES_DST"
  ok "deployed $SERVICES_DST"
fi

# NO_RELOAD: Caddy is restarted at the end of this script anyway.
if NO_RELOAD=1 "$SYNC_BIN"; then
  ok "matchers generated: $MATCHERS_OUT"
elif [ -f "$MATCHERS_OUT" ]; then
  warn "sync.sh failed - continuing with the existing $MATCHERS_OUT"
else
  die "sync.sh failed and there is no $MATCHERS_OUT. Check the NetBird token,
       the group names in services.json and the output above."
fi

say "Caddyfile"

# A broken Caddyfile must never replace a working one: Caddy would fail to
# start and every hostname behind it would go down.
if ! VALIDATE_OUT="$(caddy_env "$CADDY_BIN" validate --config "$CADDYFILE_SRC" \
      --adapter caddyfile --envfile "$CADDY_ENV" 2>&1)"; then
  printf '%s\n' "$VALIDATE_OUT" >&2
  die "Caddyfile is invalid. Nothing was deployed and Caddy was not restarted."
fi
ok "Caddyfile validates"

install -o root -g wheel -m 644 "$CADDYFILE_SRC" "${CADDY_DIR}/Caddyfile"
ok "deployed ${CADDY_DIR}/Caddyfile"

###############################################################################
## §5 Hostnames resolve locally on this machine
###############################################################################

say "Local hostnames"

# This machine cannot reach its OWN NetBird address: the route for it points
# at the tunnel interface, so packets to the public DNS answer (100.x.y.z) go
# into the tunnel and vanish. Answering its hostnames with 127.0.0.1 here is
# correct, and every OTHER device still gets the real record from public DNS.
# Those requests arrive from loopback, which sync.sh admits through
# LOCAL_ADDRS (group Family) - and which the pf rule from services.nix leaves
# alone (lo0 is skipped). Standalone later: LOCAL_ACCESS=0 here, and
# LOCAL_ADDRS="" in sync.sh.
sync_hosts
if [ -n "$HOSTS_NAMES" ]; then
  ok "$HOSTS_FILE: 127.0.0.1 -> $HOSTS_NAMES"
else
  warn "no 'host' matchers found in the Caddyfile; hosts block removed"
fi
dscacheutil -flushcache 2>/dev/null || true
killall -HUP mDNSResponder 2>/dev/null || true

###############################################################################
## §6 NetBird
###############################################################################

say "NetBird"

# The daemon is a LaunchDaemon from services.nix. `netbird up` talks to it
# over a local socket, so wait for that socket instead of failing on a race.
NB_READY=0
for _ in $(seq 1 30); do
  if netbird status >/dev/null 2>&1; then NB_READY=1; break; fi
  sleep 1
done
[ "$NB_READY" -eq 1 ] || die "The NetBird daemon does not answer after 30s.
       Read /usr/local/services/log/netbird.err.log and check that
       /var/run/netbird exists (services.nix creates it when the daemon starts)."

# Captured first: piping `netbird status` into `grep -q` can die of SIGPIPE
# under pipefail and report 'not connected' for a connected peer.
NB_STATUS="$(netbird status 2>/dev/null || true)"
if grep -qi "Management: Connected" <<<"$NB_STATUS"; then
  skip "already logged in to NetBird"
else
  [ -t 0 ] || die "Need a terminal to log NetBird in."
  NB_SETUP_KEY=""
  read -rp "Enter NetBird Setup Key (leave blank to use SSO URL in browser): " NB_SETUP_KEY || true
  if [ -n "$NB_SETUP_KEY" ]; then
    netbird up --setup-key "$NB_SETUP_KEY"
  else
    netbird up
  fi
  unset NB_SETUP_KEY
  ok "netbird up"
fi

###############################################################################
## §7 Restart Caddy
###############################################################################

say "Caddy daemon"

launchctl kickstart -k "system/${CADDY_LABEL}"

LISTENING=0
for _ in $(seq 1 20); do
  if lsof -nP -iTCP:443 -sTCP:LISTEN >/dev/null 2>&1; then LISTENING=1; break; fi
  sleep 1
done
if [ "$LISTENING" -eq 1 ]; then
  ok "Caddy is listening on 443"
else
  warn "Nothing is listening on 443 after 20s. Read:"
  warn "  tail -n 40 ${ROOT}/log/caddy.err.log"
fi

###############################################################################

NB_IP="$(netbird status 2>/dev/null | sed -n 's/^NetBird IP: *//p' | head -1 || true)"

echo
printf '\033[1;32mDone.\033[0m\n'
echo "NetBird IP: ${NB_IP:-<not connected yet - run: sudo netbird status>}"
echo
echo "Every hostname in the Caddyfile needs an A record at IONOS with that IP"
echo "(bare address, no /16). After a wipe the machine usually gets a NEW IP."
[ -z "${HOSTS_NAMES:-}" ] || echo "Hostnames: ${HOSTS_NAMES}"
echo "Certificates: tail -f ${ROOT}/log/caddy.err.log"