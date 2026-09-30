#!/bin/bash
#
# install_arr.sh - installs Sonarr, Radarr, Lidarr, Prowlarr and Bazarr.
#
#   sudo /etc/nix-darwin/install_arr.sh            install or update all
#   sudo /etc/nix-darwin/install_arr.sh --resign   re-sign only, no download
#   sudo /etc/nix-darwin/install_arr.sh sonarr     just one app
#   sudo /etc/nix-darwin/install_arr.sh --status   read-only: is the unattended
#                                                  path healthy, and what would
#                                                  the next weekly run do?
#        /etc/nix-darwin/install_arr.sh --selftest read-only, no root: parsing,
#                                                  checksums, the live APIs
#
# WHY THIS EXISTS RATHER THAN `brew install --cask`:
# the sonarr, radarr, lidarr and prowlarr casks are all DISABLED. Homebrew's
# policy is not to ship casks that work around macOS security features, and
# these four require ad-hoc signing to launch at all. Bazarr is unaffected -
# it is a Python formula, not a signed .app - so it does come from Homebrew.
#
# THE SIGNING IS NOT OPTIONAL, AND IT IS NOT ONE-OFF:
#   codesign --force --deep -s - /Applications/<App>.app
#   xattr -rd com.apple.quarantine /Applications/<App>.app
# Without it the app will not start. The Servarr documentation also warns that
# the app's own updater must be signed, so re-run this script (or --resign)
# after any in-app update, or updates will silently stop working.
#
# Run AFTER setup.sh. Running as root is required to write /Applications;
# Homebrew is invoked as $SUDO_USER because it refuses to run as root.

set -euo pipefail

# /opt/homebrew/bin is NOT on the PATH launchd hands a daemon, and sudo does
# not add it either. Without it the weekly unattended run cannot find brew, and
# Bazarr is skipped for ever behind one warning in a log nobody reads. Both
# prefixes are listed so this stays arch-independent.
export PATH="${PATH:+$PATH:}/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# SCRIPT_VERSION is <date>.<serial> and is printed by every run. Two log blocks
# carrying different versions are two runs of two different scripts, in
# chronological order - not one run repeating itself.
SCRIPT_VERSION="2026-09-05.19"

# The SAME marker on BOTH streams. launchd sends stdout and stderr to two
# different files and appends to each for ever, and `warn` writes to stderr -
# so a marker on stdout alone left every warning in arr-update.err.log with no
# run boundary at all. Four runs' worth of SIGKILL warnings then read as one
# run misbehaving, which cost a whole round of debugging.
ME="$(basename "$0")"
mark() {
  printf '\n===== %s %s | pid %s | %s | %s =====\n' \
    "$ME" "$SCRIPT_VERSION" "$$" "$1" "$(date '+%Y-%m-%d %H:%M:%S')"
}
mark "started, args: ${*:-(none)}"
mark "started, args: ${*:-(none)}" >&2

###############################################################################
## §0 Inventory - MUST match services.nix §0b
###############################################################################

SVC_USER="svc"
SVC_UID="470"
SVC_HOME="/Users/svc"
ROOT="/usr/local/services"

# root:wheel 755, created by the nix-darwin activation. Anything that has to be
# trustworthy lives here rather than under ${ROOT}, which is owned by the
# service account.
LIBEXEC="/usr/local/libexec/brennbach"

# TWO endpoints per app, because neither one does both jobs. Verified 2026-09.
#
#   `changes`  - JSON, includes {"version","filename","url","hash"}. Its
#                artifact is the osx-core tarball: a plain directory of .NET
#                binaries, NO .app bundle. Unusable for /Applications, and its
#                hash describes that tarball, not the bundle. Used for the
#                VERSION only.
#
#   `updatefile?...&installer=true` - redirects to the app bundle zip, e.g.
#                Radarr.master.6.3.0.10514.osx-app-core-arm64.zip
#                containing Radarr.app/. No published checksum, but the
#                version is in the resolved filename, so the download can at
#                least be tied to the release the API named.
#
# An earlier version used `changes` for both, extracted a tarball with no .app
# in it, and then fell back to "is the bundle already in /Applications?" -
# which reported success for an install that did nothing whenever an old
# bundle happened to be lying around.
#
# name|Bundle|version API|download URL   ({ARCH} substituted)
NET_APPS=(
  "sonarr|Sonarr|https://services.sonarr.tv/v1/update/main/changes?version=4&os=osx&arch={ARCH}|https://services.sonarr.tv/v1/download/main/latest?version=4&os=macos&installer=true&arch={ARCH}"
  "radarr|Radarr|https://radarr.servarr.com/v1/update/master/changes?os=osx&runtime=netcore&arch={ARCH}|https://radarr.servarr.com/v1/update/master/updatefile?os=osx&runtime=netcore&arch={ARCH}&installer=true"
  "lidarr|Lidarr|https://lidarr.servarr.com/v1/update/master/changes?os=osx&runtime=netcore&arch={ARCH}|https://lidarr.servarr.com/v1/update/master/updatefile?os=osx&runtime=netcore&arch={ARCH}&installer=true"
  "prowlarr|Prowlarr|https://prowlarr.servarr.com/v1/update/master/changes?os=osx&runtime=netcore&arch={ARCH}|https://prowlarr.servarr.com/v1/update/master/updatefile?os=osx&runtime=netcore&arch={ARCH}&installer=true"
)

# name|port - MUST match services.nix §0b. One source of truth, because three
# separate things need it now: the stray-port reaping in §1c, the free-port
# check in §4, and the "is it actually serving" check in --status. A port that
# is right in one list and wrong in another is a bug nobody finds for months.
ARR_PORTS=(
  "sonarr|8989"
  "radarr|7878"
  "lidarr|8686"
  "prowlarr|9696"
  "bazarr|6767"
  "seerr|5055"
)
PORTS="$(printf '%s\n' "${ARR_PORTS[@]}" | cut -d'|' -f2 | tr '\n' ' ')"

# Installed versions, so a re-run is a no-op instead of a re-download.
#
# Deliberately NOT under ${ROOT}: that directory is chowned to ${SVC_USER} by
# the activation script, so the apps themselves could rewrite it. A version and
# hash record that the thing being recorded can edit is not a record. Moved
# 2026-09; the old path is migrated on first run.
STATE="${LIBEXEC}/arr_versions"
STATE_OLD="${ROOT}/.arr_versions"

# Held for the whole run. The mount agent kickstarts every *Arr once a minute;
# without this it restarts an app in the middle of its own reinstall, i.e.
# `rm -rf` and `ditto` against a live bundle. Read by the mount script in
# services.nix §1 - if you move it, move it there too.
LOCK="${LIBEXEC}/arr-update.lock"

# Where a download is allowed to end up after curl has followed the redirects.
# The update endpoints hand out a 302 and curl chases it anywhere; this is the
# only thing standing between a poisoned redirect and ditto into /Applications.
# Checked by --selftest, so a change of publisher shows up there first.
ALLOWED_HOSTS="github.com objects.githubusercontent.com release-assets.githubusercontent.com servarr.com sonarr.tv"

###############################################################################

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
skip() { printf '\033[0;90m   -\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Host of a URL, lowercased, userinfo and port stripped. Written out rather
# than pulled from a library because this runs before anything is on PATH.
url_host() {
  printf '%s' "$1" | perl -ne '
    if (m{^https://(?:[^/@]*@)?([^/:]+)}i) { print lc($1) } '
}

# Is that host one we are willing to install from? Exact match or a subdomain -
# "evilservarr.com" must not pass because it ends in "servarr.com".
host_allowed() {
  local h="$1" a
  [ -n "$h" ] || return 1
  for a in $ALLOWED_HOSTS; do
    [ "$h" = "$a" ] && return 0
    case "$h" in *".$a") return 0 ;; esac
  done
  return 1
}

# Who is on a port, and who are they. Split out because both the reaping in
# §1c and the reporting in --status need exactly this, and `|| true` on every
# one of them is load-bearing: pipefail is on, and lsof/ps exit non-zero for
# the ordinary "nothing there" case.
port_pids() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null | sort -u || true; }
proc_uid()  { ps -o uid=  -p "$1" 2>/dev/null | tr -d ' ' || true; }
proc_cmd()  { ps -o comm= -p "$1" 2>/dev/null | sed 's|.*/||' || true; }

# `sudo -u x command -v brew` cannot work: `command` is a shell builtin, and
# sudo needs a real executable, so that test failed whether or not brew existed.
# Look for the binary instead.
find_brew() {
  local c
  for c in "${BREW_PREFIX:-/opt/homebrew}/bin/brew" /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  return 1
}

LOCK_HELD=0
release_lock() {
  [ "$LOCK_HELD" -eq 1 ] || return 0
  rm -rf "$LOCK"
  LOCK_HELD=0
}

# Closes the run marker opened at the top, on EVERY exit path including die()
# and a signal - so the log always has a matching pair and you can see at a
# glance where one run ends and the next begins.
finish() {
  _rc=$?
  release_lock
  mark "finished, exit ${_rc}"
  mark "finished, exit ${_rc}" >&2
}
trap finish EXIT INT TERM
acquire_lock() {
  mkdir -p "$LIBEXEC" 2>/dev/null || true
  if ! mkdir "$LOCK" 2>/dev/null; then
    # A run killed before it could release would otherwise block every future
    # run for ever, which is worse than a rare overlap. Two hours is far longer
    # than four full downloads take.
    if [ -d "$LOCK" ] && [ -z "$(find "$LOCK" -maxdepth 0 -mmin -120 2>/dev/null)" ]; then
      warn "breaking a stale lock at ${LOCK}"
      rm -rf "$LOCK"
      mkdir "$LOCK" 2>/dev/null || die "cannot create ${LOCK}"
    else
      die "another *Arr update is already running (${LOCK}).
       Wait for it, or remove that directory if you know it is dead."
    fi
  fi
  printf 'pid %s started %s\n' "$$" "$(date)" > "${LOCK}/owner" 2>/dev/null || true
  LOCK_HELD=1
  # No trap here: `finish` above already owns EXIT/INT/TERM and calls
  # release_lock, which is a no-op while LOCK_HELD is 0.
}

MISSING=0
RESIGN_ONLY=0
FORCE=0
SELFTEST=0
STATUS_ONLY=0
ONLY_APP=""
for arg in "$@"; do
  case "$arg" in
    --resign) RESIGN_ONLY=1 ;;
    --force)  FORCE=1 ;;
    --selftest) SELFTEST=1 ;;
    --status) STATUS_ONLY=1 ;;
    sonarr|radarr|lidarr|prowlarr|bazarr|recyclarr) ONLY_APP="$arg" ;;
    *) die "unknown argument: $arg" ;;
  esac
done

###############################################################################
## §0c Self-test
###############################################################################
#
# Exercises the two things that are otherwise only testable by waiting for a
# real update or a real corrupted download: JSON extraction and checksum
# verification. Touches nothing outside /tmp, needs no root, and hits each
# update API read-only. Run it before trusting an unattended weekly job.

if [ "$SELFTEST" -eq 1 ]; then
  FAILS=0
  pass() { printf '\033[1;32m  PASS\033[0m %s\n' "$*"; }
  fail() { printf '\033[1;31m  FAIL\033[0m %s\n' "$*"; FAILS=$((FAILS + 1)); }

  say "1. JSON extraction against a captured API response"
  # Two entries on purpose: the parser must take the FIRST, and must not be
  # confused by the nested "changes" object in between.
  FIX='[{"version":"6.3.0.10514","releaseDate":"2026-07-12T16:54:55","filename":"Radarr.master.6.3.0.10514.osx-core-arm64.tar.gz","url":"https://github.com/Radarr/Radarr/releases/download/v6.3.0.10514/Radarr.master.6.3.0.10514.osx-core-arm64.tar.gz","changes":{"new":[],"fixed":["Importing new items"]},"hash":"41d173bc298d9588fa83d70388b87f35452f42b792033a5303cbb65da6fc0568","branch":"master"},{"version":"6.2.0.9999","url":"https://example/old","hash":"0000000000000000000000000000000000000000000000000000000000000000"}]'
  v="$(printf '%s' "$FIX" | perl -ne 'if (/"version":"([^"]+)"/) { print $1; exit }')"
  u="$(printf '%s' "$FIX" | perl -ne 'if (/"url":"([^"]+)"/) { print $1; exit }')"
  h="$(printf '%s' "$FIX" | perl -ne 'if (/"hash":"([0-9a-f]{64})"/) { print $1; exit }')"
  [ "$v" = "6.3.0.10514" ] && pass "version = $v" || fail "version was '$v'"
  case "$u" in */v6.3.0.10514/*) pass "url is the newest release" ;;
                *) fail "url was '$u'" ;; esac
  [ "$h" = "41d173bc298d9588fa83d70388b87f35452f42b792033a5303cbb65da6fc0568" ] \
    && pass "hash = ${h:0:16}..." || fail "hash was '$h'"

  say "2. Checksum verification"
  T="$(mktemp -d "${TMPDIR:-/tmp}/arr-selftest.XXXXXX")"
  printf 'known content\n' > "${T}/f"
  GOOD="$(shasum -a 256 "${T}/f" | cut -d' ' -f1)"
  BAD="0000000000000000000000000000000000000000000000000000000000000000"
  if printf '%s  %s\n' "$GOOD" "${T}/f" | shasum -a 256 -c - >/dev/null 2>&1; then
    pass "correct hash accepted"
  else
    fail "correct hash REJECTED - verification is broken"
  fi
  if printf '%s  %s\n' "$BAD" "${T}/f" | shasum -a 256 -c - >/dev/null 2>&1; then
    fail "WRONG HASH ACCEPTED - a corrupted download would be installed"
  else
    pass "wrong hash rejected"
  fi
  # And the case that actually matters: content changed under a good hash.
  printf 'tampered\n' > "${T}/f"
  if printf '%s  %s\n' "$GOOD" "${T}/f" | shasum -a 256 -c - >/dev/null 2>&1; then
    fail "TAMPERED FILE ACCEPTED"
  else
    pass "tampered content rejected"
  fi

  say "3. Version state file round-trip"
  ST="${T}/state"; : > "$ST"
  for pair in "sonarr=4.0.1" "radarr=6.3.0" "sonarr=4.0.2"; do
    n="${pair%%=*}"; vv="${pair#*=}"
    grep -v "^${n}=" "$ST" > "${ST}.tmp" 2>/dev/null || true
    printf '%s=%s\n' "$n" "$vv" >> "${ST}.tmp"
    mv "${ST}.tmp" "$ST"
  done
  got="$(grep '^sonarr=' "$ST" | cut -d= -f2)"
  cnt="$(grep -c '^sonarr=' "$ST")"
  [ "$got" = "4.0.2" ] && [ "$cnt" -eq 1 ] \
    && pass "version updates in place (sonarr=$got, $cnt entry)" \
    || fail "state file kept $cnt sonarr entries, value '$got'"
  rm -rf "$T"

  say "3b. Download host allowlist"
  # The interesting cases are the near-misses. A naive substring or a bare
  # *servarr.com glob accepts all three of the rejects below.
  for good in "https://github.com/Radarr/Radarr/releases/download/v1/x.zip" \
              "https://objects.githubusercontent.com/x" \
              "https://radarr.servarr.com/v1/update/master/updatefile?os=osx"; do
    h="$(url_host "$good")"
    host_allowed "$h" && pass "accepted ${h}" || fail "REJECTED a legitimate host: ${h}"
  done
  for bad in "https://evilservarr.com/x.zip" \
             "https://github.com.attacker.net/x.zip" \
             "https://github.com@attacker.net/x.zip" \
             "http://github.com/x.zip"; do
    h="$(url_host "$bad")"
    if host_allowed "$h"; then
      fail "ACCEPTED a hostile URL: ${bad} (parsed host '${h}')"
    else
      pass "rejected ${bad}"
    fi
  done

  say "4. Live update APIs (read-only, no download)"
  case "$(uname -m)" in arm64) A="arm64" ;; x86_64) A="x64" ;; *) A="arm64" ;; esac
  for entry in "${NET_APPS[@]}"; do
    IFS="|" read -r n b u d <<< "$entry"
    u="${u//\{ARCH\}/$A}"
    if m="$(curl -fsSL --max-time 20 "$u" 2>/dev/null)"; then
      vv="$(printf '%s' "$m" | perl -ne 'if (/"version":"([^"]+)"/) { print $1; exit }')"
      hh="$(printf '%s' "$m" | perl -ne 'if (/"hash":"([0-9a-f]{64})"/) { print $1; exit }')"
      if [ -n "$vv" ] && [ -n "$hh" ]; then
        pass "${b}: latest ${vv}"
        # And that the DOWNLOAD url resolves to that same version - the check
        # that stands in for a checksum on the app-bundle artifact.
        dd="${d//\{ARCH\}/$A}"
        # -r 0-0: follow the redirects to learn the artifact name without pulling
        # 70MB of it. The self-test must stay fast enough to actually be run.
        eff="$(curl -fsSL --proto '=https' --proto-redir '=https' \
                 --max-time 60 -r 0-0 -o /dev/null -w "%{url_effective}" "$dd" 2>/dev/null || true)"
        case "$eff" in
          *"$vv"*) pass "${b}: download artifact matches ${vv}" ;;
          "")      fail "${b}: download URL unreachable" ;;
          *)       fail "${b}: download resolved to something else - $eff" ;;
        esac
        # The install path REFUSES a host outside ALLOWED_HOSTS. That list is
        # the one thing here that goes stale silently if a project changes
        # where it publishes, so prove it against the live redirect - a failure
        # below means a real update would be rejected, not that anything is
        # compromised.
        eh="$(url_host "$eff")"
        if host_allowed "$eh"; then
          pass "${b}: publisher host ${eh} is on the allowlist"
        else
          fail "${b}: publisher host '${eh}' is NOT on ALLOWED_HOSTS - installs will be refused"
        fi
      else
        fail "${b}: response did not parse - the API shape may have changed"
      fi
    else
      fail "${b}: API unreachable ($u)"
    fi
  done

  printf '\n'
  if [ "$FAILS" -eq 0 ]; then
    printf '\033[1;32mAll self-tests passed.\033[0m\n'
    exit 0
  fi
  printf '\033[1;31m%s self-test(s) failed.\033[0m\n' "$FAILS"
  exit 1
fi

###############################################################################
## §1 Preflight
###############################################################################

say "Preflight"

[ "$(uname -s)" = "Darwin" ] || die "macOS only."
[ "$(id -u)" -eq 0 ] || die "Run with sudo - /Applications needs root."

ADMIN="${SUDO_USER:-}"
[ -n "$ADMIN" ] || die "SUDO_USER is empty. Run this via sudo from your own
       account, not from a root shell - Homebrew must not run as root."

# The weekly daemon has no sudo, so services.nix injects SUDO_USER from
# `adminUser`. If that name is wrong the ONLY symptom is Bazarr quietly never
# updating again, so check it here and say so out loud. Not fatal: a wrong
# admin name must not stop the other four from updating.
ADMIN_OK=1
if ! id -u "$ADMIN" >/dev/null 2>&1; then
  warn "SUDO_USER='${ADMIN}' is not an account on this machine."
  warn "  Bazarr will be skipped. Fix 'adminUser' in services.nix §0."
  ADMIN_OK=0
fi

id -u "$SVC_USER" >/dev/null 2>&1 \
  || die "User '$SVC_USER' does not exist. Run darwin-rebuild switch and setup.sh first."

case "$(uname -m)" in
  arm64) ARCH="arm64"; BREW_PREFIX="/opt/homebrew" ;;
  x86_64) ARCH="x64";  BREW_PREFIX="/usr/local" ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac
ok "architecture $(uname -m) -> arch=${ARCH}"

# One-time move out of the service account's own directory - see §0.
if [ -f "$STATE_OLD" ] && [ ! -f "$STATE" ]; then
  mkdir -p "$LIBEXEC"
  mv "$STATE_OLD" "$STATE" && chown root:wheel "$STATE" && chmod 600 "$STATE"
  ok "moved the version record to ${STATE}"
fi

###############################################################################
## §1b --status: what the unattended machinery would do right now
###############################################################################
#
# Everything about the weekly job is invisible until it either works or does
# not, a week from now. This prints the whole chain in one go: is the daemon
# loaded, is it running the script you think it is, what does it believe is
# installed, and what would it do on the next tick.

if [ "$STATUS_ONLY" -eq 1 ]; then
  say "Weekly update daemon"
  if launchctl print system/de.brennbach.arr-update >/dev/null 2>&1; then
    ok "de.brennbach.arr-update is loaded"
    launchctl print system/de.brennbach.arr-update \
      | grep -E 'state =|program =|last exit|runs =|path =' \
      | sed 's/^[[:space:]]*/     /' || true
  else
    warn "de.brennbach.arr-update is NOT loaded - nothing will ever update."
    warn "  sudo launchctl bootstrap system /Library/LaunchDaemons/de.brennbach.arr-update.plist"
    MISSING=1
  fi

  say "The copy the daemon actually runs"
  # The daemon runs ${LIBEXEC}/install_arr.sh, which the activation script
  # copies out of the flake. Editing /etc/nix-darwin/install_arr.sh changes
  # nothing until darwin-rebuild has run, and that is an easy hour to lose.
  if [ -f "${LIBEXEC}/install_arr.sh" ]; then
    ls -l "${LIBEXEC}/install_arr.sh" | sed 's/^/     /'
    LV="$(grep -m1 '^SCRIPT_VERSION=' "${LIBEXEC}/install_arr.sh" | cut -d'"' -f2 || true)"
    if [ "$LV" = "$SCRIPT_VERSION" ]; then
      ok "libexec copy is ${LV} - identical version to this file"
    else
      warn "libexec copy is ${LV}; this file is ${SCRIPT_VERSION}"
      warn "  run darwin-rebuild switch - the daemon runs the libexec copy"
      MISSING=1
    fi
  else
    warn "${LIBEXEC}/install_arr.sh is missing - run darwin-rebuild switch"
    MISSING=1
  fi

  say "Recorded state"
  if [ -f "$STATE" ]; then
    ls -l "$STATE" | sed 's/^/     /'
    sed 's/^/     /' "$STATE"
  else
    warn "${STATE} does not exist - nothing has been recorded yet"
  fi
  if [ -d "$LOCK" ]; then
    warn "a run is in progress, or a stale lock is present:"
    sed 's/^/     /' "${LOCK}/owner" 2>/dev/null || true
  else
    ok "no update in progress"
  fi

  say "The mount gate"
  # Nothing else in this section can be healthy if this is not: the mount agent
  # is the only thing that ever starts an *Arr, and it only does so while the
  # share is genuinely readable.
  if launchctl print "gui/${SVC_UID}/de.brennbach.nas-mount" >/dev/null 2>&1; then
    ok "de.brennbach.nas-mount is loaded"
  else
    warn "de.brennbach.nas-mount is NOT loaded - nothing will ever be started."
    MISSING=1
  fi
  if [ -f "${ROOT}/run/nas.mounted" ]; then
    ok "sentinel present - the share was readable at the last 60s check"
  else
    warn "no sentinel at ${ROOT}/run/nas.mounted - the apps are SUPPOSED to be"
    warn "  stopped, and every 'not running' below follows from this."
    MISSING=1
  fi

  say "Agents, processes and ports"
  # "The bundle is installed and signed" was never the same claim as "the app
  # is running and answering on the port we think it uses". Check the claim
  # that actually matters.
  for entry in "${ARR_PORTS[@]}"; do
    IFS="|" read -r n p <<< "$entry"
    label="de.brennbach.${n}"
    jpid=""; jstate=""; jexit=""   # reset, or one app inherits the last one's
    if pinfo="$(launchctl print "gui/${SVC_UID}/${label}" 2>/dev/null)"; then
      jpid="$(printf '%s\n' "$pinfo" | awk -F'=' '/^[[:space:]]*pid[[:space:]]*=/ {gsub(/ /,"",$2); print $2; exit}')"
      jstate="$(printf '%s\n' "$pinfo" | awk -F'=' '/^[[:space:]]*state[[:space:]]*=/ {sub(/^ /,"",$2); print $2; exit}')"
      jexit="$(printf '%s\n' "$pinfo" | awk -F'=' '/last exit code/ {gsub(/ /,"",$2); print $2; exit}')"
      if [ -n "$jpid" ]; then
        ok "${n}: agent loaded, pid ${jpid}, state ${jstate:-?}"
      else
        warn "${n}: agent loaded but NOT running (state ${jstate:-?}, last exit ${jexit:-none})"
        MISSING=1
      fi
    else
      warn "${n}: ${label} is not loaded in gui/${SVC_UID}"
      MISSING=1
    fi

    pids="$(port_pids "$p")"
    if [ -z "$pids" ]; then
      warn "  port ${p} is not listening"
      MISSING=1
    else
      for pid in $pids; do
        puid="$(proc_uid "$pid")"
        pcmd="$(proc_cmd "$pid")"
        if [ "$puid" != "$SVC_UID" ]; then
          warn "  port ${p} held by ${pcmd} pid ${pid}, uid ${puid:-unknown} - NOT ${SVC_USER}"
          MISSING=1
        elif [ -n "$jpid" ] && [ "$pid" = "$jpid" ]; then
          ok "  port ${p} served by the agent itself (${pcmd} pid ${pid})"
        else
          # Not a fault. Bazarr's launchd process forks the worker that binds,
          # so the listening pid is legitimately not the job's pid there.
          ok "  port ${p} served by ${pcmd} pid ${pid}, uid ${SVC_USER}"
        fi
      done
    fi

    # The only end-to-end check there is. 401 counts: an *Arr with
    # authentication on is alive and refusing you, which is the point.
    code="$(curl -o /dev/null -s -m 8 -w '%{http_code}' "http://127.0.0.1:${p}/" || true)"
    case "$code" in
      2*|3*|4*) ok "  http://127.0.0.1:${p}/ answers (HTTP ${code})" ;;
      5*)       warn "  http://127.0.0.1:${p}/ answered HTTP ${code} - it is up but broken"; MISSING=1 ;;
      *)        warn "  http://127.0.0.1:${p}/ did not answer"; MISSING=1 ;;
    esac
  done

  say "Installed vs published"
  for entry in "${NET_APPS[@]}"; do
    IFS="|" read -r n b u d <<< "$entry"
    u="${u//\{ARCH\}/$ARCH}"
    have="$(grep "^${n}=" "$STATE" 2>/dev/null | cut -d= -f2 || true)"
    want="$(curl -fsSL --max-time 20 "$u" 2>/dev/null \
            | perl -ne 'if (/"version":"([^"]+)"/) { print $1; exit }' || true)"
    if [ -z "$want" ]; then
      warn "${b}: update API unreachable or unparseable"; MISSING=1
    elif [ "$have" = "$want" ]; then
      ok "${b}: ${want} - up to date"
    else
      say "${b}: ${have:-nothing} recorded, ${want} published -> next run updates it"
    fi
    if [ ! -d "/Applications/${b}.app" ]; then
      warn "  /Applications/${b}.app is missing"; MISSING=1
    elif codesign --verify --deep --strict "/Applications/${b}.app" >/dev/null 2>&1; then
      ok "  ${b}.app verifies against its own signature"
    else
      warn "  ${b}.app FAILS verification - the bundle changed after signing"; MISSING=1
    fi
  done

  say "Bazarr"
  if BREW="$(find_brew)"; then
    ok "brew binary: ${BREW}"
    if [ "$ADMIN_OK" -eq 1 ]; then
      sudo -u "$ADMIN" -H "$BREW" list --versions bazarr 2>&1 | sed 's/^/     /' \
        || warn "bazarr is not installed via brew"
    fi
  else
    warn "no brew binary found - Bazarr cannot be updated automatically"; MISSING=1
  fi

  say "Recyclarr"
  if [ -n "${BREW:-}" ] && [ "$ADMIN_OK" -eq 1 ]; then
    sudo -u "$ADMIN" -H "$BREW" list --versions recyclarr 2>&1 | sed 's/^/     /' \
      || warn "recyclarr is not installed via brew"
  fi

  printf '\n'
  [ "$MISSING" -eq 0 ] && ok "the unattended path looks healthy" \
    || warn "problems above - see each line"
  exit "$MISSING"
fi

###############################################################################
## §1c Take the lock, then stop the agents
###############################################################################

# The mount agent (services.nix §1) supervises every *Arr on a 60-second timer.
# It bootstraps and kickstarts anything that is not running - including, with
# no lock, an app whose bundle this script is halfway through replacing. The
# lock is a directory because mkdir is atomic; the mount script only has to
# test for it.
acquire_lock

# `launchctl kill` was not enough. These agents carry
# KeepAlive={SuccessfulExit=false}, so a job that dies on a signal is exactly
# the case launchd restarts - within ThrottleInterval, i.e. 10 seconds, long
# before a 70MB download finishes. bootout removes the job from the domain
# instead; §5 hands them back to the mount agent at the end.
say "Stopping the *Arr agents"
STOPPED=""
for n in sonarr radarr lidarr prowlarr bazarr seerr; do
  label="de.brennbach.${n}"
  launchctl print "gui/${SVC_UID}/${label}" >/dev/null 2>&1 || continue
  launchctl bootout "gui/${SVC_UID}/${label}" 2>/dev/null || true
  i=0
  while launchctl print "gui/${SVC_UID}/${label}" >/dev/null 2>&1; do
    [ "$i" -ge 15 ] && break
    sleep 1
    i=$((i + 1))
  done
  if launchctl print "gui/${SVC_UID}/${label}" >/dev/null 2>&1; then
    warn "${label} would not boot out - a reinstall may land on a live app"
  else
    STOPPED="${STOPPED} ${label}"
    skip "booted out ${label}"
  fi
done
sleep 2

# Something still on a port after the bootout is one of two very different
# things, and the previous version called both of them "started by hand":
#
#   uid ${SVC_UID}  - our own orphan. bootout removes the launchd JOB, it does
#                     not reap the process tree. Bazarr is the reliable case:
#                     the launchd process is a python parent that forks the
#                     worker which actually binds 6767, and the worker outlives
#                     the bootout. Left alone it makes the restarted agent fail
#                     to bind. Ours, so terminate it.
#   any other uid   - a copy someone started from their own account. NOT ours
#                     to kill; warn and let the operator deal with it.
say "Ports"
KILLED=""
for entry in "${ARR_PORTS[@]}"; do
  IFS="|" read -r n p <<< "$entry"
  for pid in $(port_pids "$p"); do
    puid="$(proc_uid "$pid")"
    pcmd="$(proc_cmd "$pid")"
    if [ "$puid" = "$SVC_UID" ]; then
      skip "port ${p} (${n}) still held by our own orphan: ${pcmd} pid ${pid} - terminating"
      kill -TERM "$pid" 2>/dev/null || true
      KILLED="${KILLED} ${pid}"
    else
      warn "port ${p} (${n}) is held by ${pcmd} pid ${pid}, uid ${puid:-unknown}."
      warn "  That is not the service account, so it was started from another"
      warn "  login and this script will not touch it. Quit it first: two copies"
      warn "  of one *Arr on one data directory corrupt the database."
    fi
  done
done

# Second pass. SIGTERM is a request; a .NET or python worker mid-write can take
# a few seconds, and anything still holding the port after that would simply
# make the restart fail silently at the end of the run.
if [ -n "$KILLED" ]; then
  sleep 5
  for entry in "${ARR_PORTS[@]}"; do
    IFS="|" read -r n p <<< "$entry"
    for pid in $(port_pids "$p"); do
      [ "$(proc_uid "$pid")" = "$SVC_UID" ] || continue
      warn "port ${p} (${n}): pid ${pid} ignored SIGTERM - sending SIGKILL"
      kill -KILL "$pid" 2>/dev/null || true
    done
  done
  sleep 2
fi

###############################################################################
## §2 The four .NET apps
###############################################################################

# Factored out because it must also run when nothing was downloaded: an in-app
# update replaces the bundle and leaves it unsigned, which is the documented
# way these apps stop launching.
sign_app() {
  local bundle="$1" app="$2"
  codesign --force --deep -s - "$app" 2>/dev/null \
    || { warn "codesign failed for ${bundle} - it will not launch"; return 1; }
  xattr -rd com.apple.quarantine "$app" 2>/dev/null || true
  chown -R root:wheel "$app"
  ok "signed and de-quarantined ${bundle}.app"
}

install_net_app() {
  local name="$1" bundle="$2" api="$3" dl="$4"
  local app="/Applications/${bundle}.app"

  if [ "$RESIGN_ONLY" -eq 1 ]; then
    [ -d "$app" ] || { skip "${bundle}.app not installed"; return 0; }
  else
    say "${bundle}"
    api="${api//\{ARCH\}/$ARCH}"
    dl="${dl//\{ARCH\}/$ARCH}"

    # The `changes` API is used ONLY to learn the published version. Its own
    # artifact is the plain osx-core tarball - a directory of .NET binaries
    # with no .app bundle - so it cannot be installed to /Applications, and
    # its hash does not describe the bundle we actually want.
    local meta version
    if ! meta="$(curl -fsSL "$api")"; then
      warn "could not reach the update API for ${bundle} - skipping"
      warn "  $api"
      return 0
    fi
    version="$(printf '%s' "$meta" | perl -ne 'if (/"version":"([^"]+)"/) { print $1; exit }')"
    if [ -z "$version" ]; then
      warn "could not read a version for ${bundle} - skipping."
      warn "The API shape may have changed; check $api by hand."
      return 0
    fi

    local installed=""
    [ -f "$STATE" ] && installed="$(grep "^${name}=" "$STATE" 2>/dev/null | cut -d= -f2 || true)"
    if [ "$installed" = "$version" ] && [ -d "$app" ] && [ "$FORCE" -eq 0 ]; then
      skip "${bundle} ${version} already installed (--force to reinstall)"
      # This is the integrity check that actually runs every week, and it has
      # to happen BEFORE the re-sign: signing rewrites the seal, so the same
      # check afterwards passes no matter what was done to the bundle. An
      # ad-hoc signature still seals every file inside it, so this catches any
      # modification since the last install - a half-applied in-app update,
      # a swapped binary, a corrupted file.
      #
      # It is not a check against a publisher checksum. There is no such thing
      # for the .app artifact; see the note above the download below.
      if codesign --verify --deep --strict "$app" >/dev/null 2>&1; then
        ok "${bundle}.app verifies - unchanged since it was signed"
      else
        warn "${bundle}.app has CHANGED since it was signed."
        warn "  Re-signing would paper over this, so look before you do:"
        warn "    codesign --verify --deep --strict --verbose=2 ${app}"
        warn "  To discard whatever is there and reinstall from the publisher:"
        warn "    sudo $0 --force ${name}"
        MISSING=1
      fi
      sign_app "$bundle" "$app"
      return 0
    fi
    ok "${bundle} ${version}${installed:+ (installed: ${installed})}"

    local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/arr-${name}.XXXXXX")"

    # The app-bundle artifact has NO published checksum - only the tarball
    # does. What we can verify is that the asset the redirect resolves to is
    # the one belonging to the version the API just told us about: the
    # filename carries it, e.g.
    #   Radarr.master.6.3.0.10514.osx-app-core-arm64.zip
    #
    # --proto/--proto-redir '=https': curl will otherwise happily follow a 302
    # into plain http, which would throw away the only transport guarantee
    # there is here.
    local eff
    if ! eff="$(curl -fsSL --proto '=https' --proto-redir '=https' \
                  --max-time 300 "$dl" -o "${tmp}/download" -w '%{url_effective}')"; then
      warn "download failed for ${bundle} - skipping"
      warn "  $dl"
      rm -rf "$tmp"; return 0
    fi
    case "$eff" in
      *"$version"*) ok "artifact matches published version ${version}" ;;
      *) warn "VERSION MISMATCH for ${bundle} - refusing to install."
         warn "  API says ${version}, but the download resolved to:"
         warn "  ${eff}"
         rm -rf "$tmp"; MISSING=1; return 0 ;;
    esac

    # Where the redirect chain ended up. Without this, "the filename contains
    # the right version" is satisfied by anyone who can influence the redirect
    # and name their file accordingly. --selftest checks this list against the
    # live redirects, so a publisher moving hosts shows up there rather than as
    # a mystery failure at 04:30 on a Wednesday.
    local ehost; ehost="$(url_host "$eff")"
    if host_allowed "$ehost"; then
      ok "publisher host ${ehost}"
    else
      warn "UNEXPECTED HOST for ${bundle} - refusing to install."
      warn "  resolved to: ${eff}"
      warn "  host '${ehost}' is not in ALLOWED_HOSTS (§0)."
      warn "  Run --selftest: if the project has genuinely moved, add it there."
      rm -rf "$tmp"; MISSING=1; return 0
    fi

    # No published hash to check against, so record what we installed. A later
    # run that sees the same version with a different hash is worth knowing
    # about, and it makes the installed artifact auditable.
    local sha; sha="$(shasum -a 256 "${tmp}/download" | cut -d' ' -f1)"
    local prior; prior="$(grep "^${name}.sha=" "$STATE" 2>/dev/null | cut -d= -f2 || true)"
    if [ -n "$prior" ] && [ "$installed" = "$version" ] && [ "$prior" != "$sha" ]; then
      warn "${bundle} ${version} downloaded with a DIFFERENT hash than last time."
      warn "  was $prior"
      warn "  now $sha"
      warn "The publisher should not change an artifact in place. Investigate"
      warn "before trusting this; --force to install anyway."
      [ "$FORCE" -eq 1 ] || { rm -rf "$tmp"; MISSING=1; return 0; }
    fi
    ok "sha256 ${sha:0:16}..."

    local kind; kind="$(file -b "${tmp}/download")"
    case "$kind" in
      *Zip*)   ( cd "$tmp" && unzip -q download ) ;;
      *gzip*)  ( cd "$tmp" && tar xzf download ) ;;
      *xar*|*"Package"*)
        installer -pkg "${tmp}/download" -target / >/dev/null \
          || { warn "pkg install failed for ${bundle}"; rm -rf "$tmp"; return 0; }
        ;;
      *) warn "unrecognised download for ${bundle}: ${kind}"; rm -rf "$tmp"; return 0 ;;
    esac

    # REQUIRE the archive to have produced a bundle. The previous version fell
    # back to "is /Applications/<Bundle>.app there?" - which passes when an
    # OLD bundle is sitting there from an earlier attempt, and reports success
    # for an install that did nothing. That is exactly how Sonarr looked fine
    # while the other three had silently failed.
    local extracted
    # `|| true`: head closes the pipe, find takes SIGPIPE, and with pipefail on
    # that is a non-zero pipeline in the middle of set -e.
    extracted="$(find "$tmp" -maxdepth 3 -name "${bundle}.app" -type d | head -1 || true)"
    if [ -z "$extracted" ]; then
      warn "no ${bundle}.app inside the archive - NOT installed."
      warn "  archive type: ${kind}"
      warn "  top level:    $(ls "$tmp" | tr '\n' ' ')"
      rm -rf "$tmp"; MISSING=1; return 0
    fi
    rm -rf "$app"
    ditto "$extracted" "$app" || { warn "could not install ${bundle}"; rm -rf "$tmp"; MISSING=1; return 0; }
    rm -rf "$tmp"
    ok "installed $app"
  fi

  # THE MANDATORY BIT - without this the app will not launch at all.
  sign_app "$bundle" "$app" || return 0

  # Record what is installed, so the next run is a no-op rather than a
  # re-download. Mode 600: it is not secret, but nothing else should edit it.
  if [ -n "${version:-}" ]; then
    touch "$STATE"; chmod 600 "$STATE"
    grep -vE "^${name}(\.sha)?=" "$STATE" > "${STATE}.tmp" 2>/dev/null || true
    printf '%s=%s\n' "$name" "$version" >> "${STATE}.tmp"
    [ -n "${sha:-}" ] && printf '%s.sha=%s\n' "$name" "$sha" >> "${STATE}.tmp"
    mv "${STATE}.tmp" "$STATE"
  fi
}

if [ -z "$ONLY_APP" ] || [ "$ONLY_APP" != "bazarr" ]; then
  for entry in "${NET_APPS[@]}"; do
    IFS="|" read -r n b u d <<< "$entry"
    [ -z "$ONLY_APP" ] || [ "$ONLY_APP" = "$n" ] || continue
    install_net_app "$n" "$b" "$u" "$d"
  done
fi

###############################################################################
## §3 Bazarr
###############################################################################

if [ -z "$ONLY_APP" ] || [ "$ONLY_APP" = "bazarr" ]; then
  if [ "$RESIGN_ONLY" -eq 1 ]; then
    skip "bazarr needs no signing - it is a Python formula, not an .app"
  else
    say "Bazarr"
    # The old test here was `sudo -u "$ADMIN" -H command -v brew`, which cannot
    # ever succeed: `command` is a shell builtin and sudo needs an executable.
    # It therefore reported "brew not found" whether or not brew was installed,
    # and Bazarr was never touched by this script. find_brew looks for the
    # binary instead, which also survives the daemon's bare PATH.
    BREW="$(find_brew || true)"
    if [ -z "$BREW" ]; then
      warn "no brew binary in ${BREW_PREFIX}/bin, /opt/homebrew/bin or /usr/local/bin."
      warn "Install Homebrew, or install Bazarr by hand."
    elif [ "$ADMIN_OK" -eq 0 ]; then
      warn "skipping Bazarr: SUDO_USER='${ADMIN}' is not a real account."
    else
      # Formula, not cask: Bazarr is Python, so Homebrew's no-workarounds
      # policy does not apply to it and it is still shipped.
      #
      # Output is NOT sent to /dev/null. This runs unattended once a week; a
      # silently swallowed brew error is how Bazarr stops being updated without
      # anyone finding out.
      ok "brew: ${BREW} (as ${ADMIN})"
      if sudo -u "$ADMIN" -H "$BREW" list --versions bazarr >/dev/null 2>&1; then
        sudo -u "$ADMIN" -H "$BREW" upgrade bazarr 2>&1 | sed 's/^/     /' \
          || warn "brew upgrade bazarr failed - see above"
      else
        sudo -u "$ADMIN" -H "$BREW" install bazarr 2>&1 | sed 's/^/     /' \
          || warn "brew install bazarr failed - see above"
      fi
    fi
    if [ -x "${BREW_PREFIX}/opt/bazarr/bin/bazarr" ]; then
      ok "bazarr at ${BREW_PREFIX}/opt/bazarr/bin/bazarr"
    else
      warn "bazarr not at ${BREW_PREFIX}/opt/bazarr/bin/bazarr"
      warn "If your Homebrew prefix differs, correct 'exec' for bazarr in services.nix §0b."
    fi
  fi
fi

###############################################################################
## §3b Recyclarr
###############################################################################

if [ -z "$ONLY_APP" ] || [ "$ONLY_APP" = "recyclarr" ]; then
  if [ "$RESIGN_ONLY" -eq 1 ]; then
    skip "recyclarr needs no signing"
  else
    say "Recyclarr"
    BREW="$(find_brew || true)"
    if [ -z "$BREW" ]; then
      warn "no brew binary found - Recyclarr cannot be installed"
    elif [ "$ADMIN_OK" -eq 0 ]; then
      warn "skipping Recyclarr: SUDO_USER='${ADMIN}' is not a real account."
    else
      ok "brew: ${BREW} (as ${ADMIN})"
      
      ADMIN_TEMP="/Users/$ADMIN/Library/Caches/Homebrew/Temp"
      sudo -u "$ADMIN" mkdir -p "$ADMIN_TEMP"

      sudo -u "$ADMIN" -H env HOMEBREW_TEMP="$ADMIN_TEMP" "$BREW" tap recyclarr/recyclarr >/dev/null 2>&1 || true
      sudo -u "$ADMIN" -H env HOMEBREW_TEMP="$ADMIN_TEMP" "$BREW" trust recyclarr/recyclarr >/dev/null 2>&1 || true
      
      if sudo -u "$ADMIN" -H env HOMEBREW_TEMP="$ADMIN_TEMP" "$BREW" list --versions recyclarr >/dev/null 2>&1; then
        sudo -u "$ADMIN" -H env HOMEBREW_TEMP="$ADMIN_TEMP" "$BREW" upgrade recyclarr 2>&1 | sed 's/^/     /' \
          || warn "brew upgrade recyclarr failed - see above"
      else
        sudo -u "$ADMIN" -H env HOMEBREW_TEMP="$ADMIN_TEMP" "$BREW" install recyclarr 2>&1 | sed 's/^/     /' \
          || warn "brew install recyclarr failed - see above"
      fi
    fi
    if [ -x "${BREW_PREFIX}/bin/recyclarr" ]; then
      ok "recyclarr at ${BREW_PREFIX}/bin/recyclarr"
    else
      warn "recyclarr not at ${BREW_PREFIX}/bin/recyclarr"
    fi
  fi
fi

###############################################################################
## §3c Seerr
###############################################################################

if [ -z "$ONLY_APP" ] || [ "$ONLY_APP" = "seerr" ]; then
  if [ "$RESIGN_ONLY" -eq 1 ]; then
    skip "seerr needs no signing"
  else
    say "Seerr (Build from source)"
    BREW="$(find_brew || true)"
    if [ -z "$BREW" ]; then
      warn "no brew binary found - Seerr cannot be installed"
    elif [ "$ADMIN_OK" -eq 0 ]; then
      warn "skipping Seerr: SUDO_USER='${ADMIN}' is not a real account."
    else
      ok "brew: ${BREW} (as ${ADMIN})"

      for pkg in git node pnpm; do
        if ! sudo -u "$ADMIN" -H "$BREW" list --versions "$pkg" >/dev/null 2>&1; then
          sudo -u "$ADMIN" -H "$BREW" install "$pkg" 2>&1 | sed 's/^/     /' \
            || warn "brew install $pkg failed"
        fi
      done

      SEERR_DIR="${ROOT}/seerr"
      PNPM_BIN="${BREW_PREFIX}/bin/pnpm"
      GIT_BIN="${BREW_PREFIX}/bin/git"


# Change the host script's working directory to a path the svc user can read.
      # This prevents getcwd permission denials in the subshells.
      cd "$ROOT"

      if [ ! -d "$SEERR_DIR/.git" ]; then
        sudo -u "$SVC_USER" -H "$GIT_BIN" clone https://github.com/seerr-team/seerr.git "$SEERR_DIR" 2>&1 | sed 's/^/     /'
      else
        sudo -u "$SVC_USER" -H sh -c "cd '$SEERR_DIR' && '$GIT_BIN' pull" 2>&1 | sed 's/^/     /'
      fi

      # 1. Bruteforce-disable engine management by stripping the field.
      sed -i '' '/"packageManager":/d' "$SEERR_DIR/package.json"

      # 2. Aggressive cleanup of any root-owned leftovers from previous script attempts.
      rm -rf "$SEERR_DIR/pnpm-store-operation-locks" "$SEERR_DIR/.pnpm-store" "$SEERR_DIR/.pnpm" "$SEERR_DIR/.mock-home"

      # 3. Create a dedicated, nested directory for the pnpm store and a mocked HOME.
      mkdir -p "$SEERR_DIR/.pnpm/store" "$SEERR_DIR/.mock-home"

      # 4. Clear macOS extended attributes and immutable flags that override POSIX permissions.
      xattr -rc "$SEERR_DIR" 2>/dev/null || true
      chflags -R nouchg "$SEERR_DIR" 2>/dev/null || true

      # 5. Guarantee the service account owns the entire directory.
      chown -R "$SVC_UID:$SVC_UID" "$SEERR_DIR"

      say "Building Seerr..."
      
      # 6. Omit the -H flag to prevent sudo from forcing HOME=/Users/svc.
      # 7. Mock HOME and use NPM_CONFIG_ variables for complete internal path isolation.
      SUDO_CMD=(sudo -u "$SVC_USER" env -u SUDO_USER -u SUDO_UID -u SUDO_GID -u SUDO_HOME 
                HOME="$SEERR_DIR/.mock-home"
                TMPDIR="/tmp"
                NPM_CONFIG_STORE_DIR="$SEERR_DIR/.pnpm/store"
                NPM_CONFIG_CACHE_DIR="$SEERR_DIR/.mock-home/cache"
                NPM_CONFIG_STATE_DIR="$SEERR_DIR/.mock-home/state")

      "${SUDO_CMD[@]}" sh -c "cd '$SEERR_DIR' && '$PNPM_BIN' install" 2>&1 | sed 's/^/     /'
      "${SUDO_CMD[@]}" sh -c "cd '$SEERR_DIR' && '$PNPM_BIN' build" 2>&1 | sed 's/^/     /'
    fi
  fi
fi


###############################################################################
## §4 Verify
###############################################################################

say "Verify"

for entry in "${NET_APPS[@]}"; do
  IFS="|" read -r n b u d <<< "$entry"
  bin="/Applications/${b}.app/Contents/MacOS/${b}"
  if [ -x "$bin" ]; then
    if codesign -dv "/Applications/${b}.app" >/dev/null 2>&1; then
      ok "${b}: binary present and signed"
    else
      warn "${b}: binary present but NOT signed - it will not launch"; MISSING=1
    fi
  else
    warn "${b}: ${bin} missing"; MISSING=1
  fi
done

say "Ports that must be free before the agents start"
# One line per holder, from the same helpers §1c uses. The old version shelled
# out to lsof twice and pasted its raw multi-line table into the log, which
# read like the check had run twice.
for entry in "${ARR_PORTS[@]}"; do
  IFS="|" read -r n p <<< "$entry"
  held=0
  for pid in $(port_pids "$p"); do
    held=1
    warn "port ${p} (${n}) occupied by $(proc_cmd "$pid") pid ${pid}, uid $(proc_uid "$pid")"
  done
  if [ "$held" -eq 0 ]; then
    ok "port ${p} (${n}) free"
  fi
done

# Data directories are created and chowned by the nix-darwin activation. If
# they are missing the rebuild has not run since services.nix gained §0b.
for n in sonarr radarr lidarr prowlarr bazarr seerr; do
  [ -d "${ROOT}/${n}" ] || { warn "${ROOT}/${n} missing - run darwin-rebuild switch"; MISSING=1; }
done

###############################################################################
## §5 Hand the agents back
###############################################################################

# Deliberately NOT bootstrapping the apps here. The mount agent is the single
# thing allowed to decide whether an *Arr may run - that is what enforces
# "nothing starts before the NAS share is real", and duplicating the decision
# here is how the two would eventually disagree. Drop the lock, then kick the
# mount agent so it happens now rather than at the top of the next minute.
say "Restarting"
release_lock
if [ -n "${STOPPED:-}" ]; then
  if launchctl print "gui/${SVC_UID}/de.brennbach.nas-mount" >/dev/null 2>&1; then
    launchctl kickstart "gui/${SVC_UID}/de.brennbach.nas-mount" >/dev/null 2>&1 || true
    sleep 5
    for label in $STOPPED; do
      if launchctl print "gui/${SVC_UID}/${label}" >/dev/null 2>&1; then
        ok "${label} is back"
      else
        warn "${label} did not come back. Usually that means the NAS share is"
        warn "  not mounted, which is the intended behaviour - check:"
        warn "    ls -l ${ROOT}/run/nas.mounted"
      fi
    done
  else
    warn "the mount agent is not loaded, so nothing will restart:${STOPPED}"
    warn "  sudo launchctl bootstrap gui/${SVC_UID} \\"
    warn "    ${SVC_HOME}/Library/LaunchAgents/de.brennbach.nas-mount.plist"
    MISSING=1
  fi
else
  skip "no agents were running, so none to restart"
fi

###############################################################################

# Only worth printing to a human. This also runs weekly from launchd, where
# 30 lines of manual setup advice per run is just noise in the log.
if [ ! -t 1 ]; then
  printf '\nUnattended run finished; MISSING=%s\n' "$MISSING"
  [ "$MISSING" -eq 0 ] || exit 1
  exit 0
fi

cat <<EOF

$(printf '\033[1;32m')Install pass complete.$(printf '\033[0m')

Next:

    sudo darwin-rebuild switch --flake /etc/nix-darwin#\$(scutil --get LocalHostName)

That installs the LaunchAgents. The mount agent starts each app within 60
seconds of the NAS share being mounted; nothing starts before that, by design.

    sonarr    http://localhost:8989
    radarr    http://localhost:7878
    lidarr    http://localhost:8686
    prowlarr  http://localhost:9696
    bazarr    http://localhost:6767

STILL MANUAL, and not scriptable in any honest way:

  * REMOTE PATH MAPPING. qBittorrent runs on the NAS and reports native paths
    like /volume1/docker/mediathek/... The *Arr apps see the same files through
    the SMB mount at ${ROOT}/mnt/nas/mediathek/...
    Without a remote path mapping in each *Arr, imports fail with "file not
    found" on files that plainly exist. Set it in each app under
    Settings > Download Clients > Remote Path Mappings.
  * Indexers in Prowlarr, then sync to the others.
  * API keys between apps, and Bazarr pointed at Sonarr and Radarr.
  * Hardlinks across an SMB mount are unreliable. If imports are slow or
    duplicate files appear, turn off "Use Hardlinks instead of Copy".

UPDATES. Two things, and only the first is automatic:

  * de.brennbach.arr-update runs this script every Wednesday at 04:30. It asks
    each project's API for the current version, downloads only what changed,
    and re-signs every bundle whether or not anything was downloaded.
        sudo /etc/nix-darwin/install_arr.sh --status
    shows whether that daemon is loaded and what the next run would do.
  * The apps' OWN updaters cannot work here, by construction: sign_app leaves
    /Applications/<App>.app owned root:wheel and the apps run as ${SVC_USER}, so
    they cannot overwrite themselves. Turn "Automatic" off under
    Settings > General > Updates in each app, or they will retry and log an
    error for ever. Leave the branch alone.

If an update ever does land from somewhere else, the bundle stops verifying
and the next run says so. Re-sign by hand with:

    sudo /etc/nix-darwin/install_arr.sh --resign

EOF
[ "$MISSING" -eq 0 ] || exit 1
