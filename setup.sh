#!/bin/bash
#
# setup.sh - completes what nix-darwin cannot express.
#
#   1. sets the service account's password
#   2. writes /etc/kcpassword so auto-login actually fires
#   3. writes the service account's nsmb.conf (NAS password, mode 0600)
#   4. verifies Jellyfin.app is present
#   5. prints the one remaining manual step (Full Disk Access)
#
# RUN ORDER:   darwin-rebuild switch --flake .#<hostname>
#              sudo ./setup.sh
#
# Everything here is idempotent. Re-running is safe and is how you re-apply
# after changing the inventory below.

set -euo pipefail

# See bootstrap_nix.sh for the reasoning: /usr/sbin and /sbin are only added to
# PATH by path_helper in login shells, and this script needs chown,
# sysadminctl and lsof from there.
export PATH="${PATH:+$PATH:}/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Bump on every change. The banner prints it, so a stale copy on the target
# machine is visible in one line of output instead of an hour of confusion.
SCRIPT_VERSION="2026-09-30.02"
echo "--- $(basename "$0") $SCRIPT_VERSION ---" >&2


###############################################################################
## §0 Inventory - MUST match services.nix §0
###############################################################################

SVC_USER="svc"
SVC_UID="470"
SVC_HOME="/Users/svc"

ROOT="/usr/local/services"
MOUNT_PT="${ROOT}/mnt/nas"
LOG_DIR="${ROOT}/log"

NAS_HOST="192.168.0.37"
NAS_SHARE="mediathek"
NAS_USER="mediathekUser"

JELLYFIN_APP="/Applications/Jellyfin.app"
JELLYFIN_BIN="${JELLYFIN_APP}/Contents/MacOS/jellyfin"
JELLYFIN_FFMPEG="${JELLYFIN_APP}/Contents/MacOS/ffmpeg"
JELLYFIN_WEB="${JELLYFIN_APP}/Contents/Resources/jellyfin-web"

###############################################################################

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

###############################################################################
## §1 Preflight - refuse to do half a job
###############################################################################

say "Preflight"

[ "$(uname -s)" = "Darwin" ] || die "macOS only."
[ "$(id -u)" -eq 0 ] || die "Run with sudo."

case "$NAS_USER" in CHANGEME*) die "Edit the §0 inventory first (NAS_USER).";; esac

# 1a. FileVault. This is a hard stop, not a warning: macOS refuses to
#     auto-login while FileVault is on, and there is no way around it.
if fdesetup status 2>/dev/null | grep -q "FileVault is On"; then
  die "FileVault is ON. macOS disables auto-login entirely while FileVault is
       enabled, so the whole design cannot work. Turn it off in
       System Settings > Privacy & Security > FileVault, then re-run.
       (Decision to record: this trades disk encryption for an unattended boot.)"
fi
ok "FileVault is off"

# 1b. The account itself is nix-darwin's job. If it is missing, the rebuild
#     did not run or did not take - fix that rather than papering over it here.
if ! id -u "$SVC_USER" >/dev/null 2>&1; then
  die "User '$SVC_USER' does not exist. Run 'darwin-rebuild switch' first."
fi
[ "$(id -u "$SVC_USER")" = "$SVC_UID" ] \
  || die "User '$SVC_USER' has uid $(id -u "$SVC_USER"), expected $SVC_UID. Inventory mismatch."
ok "service account $SVC_USER (uid $SVC_UID) exists"

# 1c. Jellyfin.app. teardown.sh removes it, and nothing else puts it back, so
#     install it here rather than sending you away to do it by hand.
if [ ! -x "$JELLYFIN_BIN" ]; then
  warn "$JELLYFIN_BIN not found - installing the cask."
  ADMIN="${SUDO_USER:-}"
  if [ -n "$ADMIN" ] && sudo -u "$ADMIN" -H command -v brew >/dev/null 2>&1; then
    # Homebrew must not run as root. /Applications is group-writable by admin,
    # so the cask lands without a second privilege prompt.
    sudo -u "$ADMIN" -H brew install --cask jellyfin || true
  fi
fi
[ -x "$JELLYFIN_BIN" ] || die "$JELLYFIN_BIN still missing.
       Install it yourself as your normal user (NOT under sudo):
           brew install --cask jellyfin
       then re-run this script."
ok "Jellyfin.app present"

# 1c-ii. The agent passes --webdir and --ffmpeg as absolute paths. Jellyfin
#     exits immediately on a bad --webdir, with the reason only in its log.
#     The bundle layout has moved between releases, so verify rather than hope.
[ -x "$JELLYFIN_FFMPEG" ] \
  || die "ffmpeg not at $JELLYFIN_FFMPEG. Correct 'jellyfin.ffmpeg' in services.nix §0."
if [ ! -d "$JELLYFIN_WEB" ]; then
  warn "jellyfin-web not at $JELLYFIN_WEB. Looking for it:"
  find /Applications/Jellyfin.app -maxdepth 3 -type d -name jellyfin-web >&2 || true
  die "Set 'jellyfin.web' in services.nix §0 to the path printed above, then
       darwin-rebuild switch and re-run."
fi
ok "webdir and ffmpeg paths verified"

# 1d. Port 8096 must not be held by a STRAY Jellyfin. The menu-bar Jellyfin.app
#     starts its own server in whatever GUI session you launch it from -
#     including yours, e.g. after opening it once to make it appear in the Full
#     Disk Access list. Our agent then starts, fails to bind, and exits.
#
#     What holds the port decides what happens, so nobody has to stop anything
#     by hand before a re-run:
#       * a process owned by the service account -> that IS the managed service
#                                                   (a re-run): left running
#       * anything else called Jellyfin          -> a stray: stopped here
#       * anything else at all                   -> not ours to kill: abort
JF_PORT=8096

# "pid uid command", one line per LISTENing process. The braces and `|| true`
# are load-bearing: lsof exits 1 when nothing listens, and under pipefail that
# would kill the assignment that calls this, silently.
port_listeners() {
  { lsof -nP -iTCP:"$1" -sTCP:LISTEN -Fpcu 2>/dev/null || true; } | awk '
    /^p/ { if (pid != "") print pid, uid, cmd; pid = substr($0, 2); uid = ""; cmd = "" }
    /^u/ { uid = substr($0, 2) }
    /^c/ { cmd = substr($0, 2) }
    END  { if (pid != "") print pid, uid, cmd }'
}

stop_stray_jellyfin() {
  local pids="$1" app_pids all alive p i

  # The first-attempt LaunchDaemon respawns whatever you kill, so it goes first.
  if launchctl print system/com.jellyfin.server >/dev/null 2>&1; then
    launchctl bootout system/com.jellyfin.server >/dev/null 2>&1 || true
    ok "stopped the old LaunchDaemon com.jellyfin.server"
  fi

  # Stop the whole app, not only the listener: a menu-bar wrapper left running
  # would start another server. That means every process whose EXECUTABLE is
  # inside the bundle and that is not the service account's. The executable
  # (third ps field), not the whole command line - a shell or editor that merely
  # has the bundle path among its arguments must not be caught.
  app_pids="$(ps -axo pid=,uid=,command= \
    | awk -v svc="$SVC_UID" -v app="${JELLYFIN_APP}/" \
        '$2 != svc && index($3, app) == 1 { print $1 }' || true)"
  all="$(printf '%s\n' $pids $app_pids | sort -u | grep -vx -e '' -e "$$" || true)"
  [ -n "$all" ] || return 0

  warn "stopping stray Jellyfin, pid(s): $(echo $all)"
  for p in $all; do kill -TERM "$p" 2>/dev/null || true; done

  alive=""
  for i in $(seq 1 20); do
    alive=""
    for p in $all; do
      if kill -0 "$p" 2>/dev/null; then alive="$alive $p"; fi
    done
    [ -n "$alive" ] || break
    sleep 0.5
  done
  if [ -n "$alive" ]; then
    warn "still running after 10s, sending SIGKILL:$alive"
    for p in $alive; do kill -KILL "$p" 2>/dev/null || true; done
    sleep 1
  fi
}

LISTENERS="$(port_listeners "$JF_PORT")"
if [ -z "$LISTENERS" ]; then
  ok "port $JF_PORT is free"
else
  STOP_PIDS=""
  UNKNOWN=""
  while read -r pid uid cmd; do
    [ -n "$pid" ] || continue
    full="$(ps -o command= -p "$pid" 2>/dev/null || true)"
    if [ "$uid" = "$SVC_UID" ]; then
      ok "port $JF_PORT is held by ${cmd} (pid $pid) running as $SVC_USER - the managed service, leaving it alone"
    elif grep -qi 'jellyfin' <<<"$cmd $full"; then
      warn "port $JF_PORT is held by a stray Jellyfin: pid $pid, uid $uid, ${full:-$cmd}"
      STOP_PIDS="$STOP_PIDS $pid"
    else
      UNKNOWN="${UNKNOWN}    pid $pid  uid $uid  ${full:-$cmd}
"
    fi
  done <<<"$LISTENERS"

  if [ -n "$UNKNOWN" ]; then
    warn "Port $JF_PORT is held by something that is neither Jellyfin nor $SVC_USER:"
    printf '%s' "$UNKNOWN" >&2
    die  "Port $JF_PORT is occupied by an unrelated process. Stop it, then re-run."
  fi

  if [ -n "$STOP_PIDS" ]; then
    stop_stray_jellyfin "$STOP_PIDS"

    # Give the port a moment to be released, then insist: a stray that came
    # straight back (something respawning it) must not be papered over.
    REMAIN=""
    for _ in $(seq 1 30); do
      REMAIN="$(port_listeners "$JF_PORT" | awk -v svc="$SVC_UID" '$2 != svc' || true)"
      [ -z "$REMAIN" ] && break
      sleep 0.5
    done
    if [ -n "$REMAIN" ]; then
      warn "Port $JF_PORT is still held after stopping Jellyfin:"
      printf '    %s\n' "$REMAIN" >&2
      die  "Something keeps restarting it. Look for a login item or LaunchDaemon that starts Jellyfin."
    fi
    ok "stray Jellyfin stopped, port $JF_PORT is free"
  fi
fi

###############################################################################
## §2 Service account password + auto-login
###############################################################################

say "Auto-login"

# The password is not a security boundary here: /etc/kcpassword is only
# obfuscated (XOR against a fixed key), so anyone with root can recover it.
# Anyone with root already owns the machine. What it must NOT be is a
# password you reuse anywhere else - hence a fresh random one.
#
# NOTE: the obvious `tr -dc ... < /dev/urandom | head -c 20` is a trap. head
# exits after 20 bytes, tr dies of SIGPIPE (141), and under `set -o pipefail`
# plus `set -e` the script exits silently with no message at all. Feed tr a
# FINITE amount instead so nothing ever gets SIGPIPE'd.
SVC_PASS="$(LC_ALL=C od -An -tx1 -N16 /dev/urandom | LC_ALL=C tr -d ' \n')"
[ ${#SVC_PASS} -ge 24 ] || die "Could not generate a password."

# dscl works for most accounts; sysadminctl is the fallback for accounts that
# have no existing ShadowHash yet, which is how nix-darwin leaves them.
if dscl . -passwd "/Users/${SVC_USER}" "$SVC_PASS" 2>/dev/null; then
  ok "password set (dscl)"
elif sysadminctl -resetPasswordFor "$SVC_USER" -newPassword "$SVC_PASS" 2>/dev/null; then
  ok "password set (sysadminctl)"
else
  die "Could not set the password for $SVC_USER."
fi

# Prove it took. Writing kcpassword from a password that was never actually
# set produces an auto-login that silently does nothing - and that failure
# looks identical to a dozen other things.
dscl . -authonly "$SVC_USER" "$SVC_PASS" 2>/dev/null \
  || die "Password was written but $SVC_USER cannot authenticate with it.
       Auto-login would fail silently, so stopping here."
ok "password verified"

# kcpassword: the password XOR'd against Apple's fixed 11-byte key, zero
# padded to a multiple of 12.
printf '%s' "$SVC_PASS" | perl -e '
  my @key = (0x7D,0x89,0x52,0x23,0xD2,0xBC,0xDD,0xEA,0xA3,0xB9,0x1F);
  local $/; my $pw = <STDIN>;
  my @b = unpack("C*", $pw);
  push @b, 0 while (scalar(@b) % 12);
  print pack("C*", map { $b[$_] ^ $key[$_ % 11] } (0 .. $#b));
' > /etc/kcpassword
chown root:wheel /etc/kcpassword
chmod 600 /etc/kcpassword
ok "/etc/kcpassword written (0600 root:wheel)"

# nix-darwin sets autoLoginUser, but assert it rather than assume it.
CURRENT_AUTO="$(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true)"
if [ "$CURRENT_AUTO" != "$SVC_USER" ]; then
  warn "autoLoginUser is '${CURRENT_AUTO:-unset}', expected '$SVC_USER'. Setting it directly."
  defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser -string "$SVC_USER"
fi
defaults write /Library/Preferences/com.apple.loginwindow Hide500Users -bool YES
ok "auto-login target = $SVC_USER, sub-500 accounts hidden"

# Keep the home directory out of Finder as well.
chflags hidden "$SVC_HOME" 2>/dev/null || true
dscacheutil -flushcache 2>/dev/null || true

###############################################################################
## §3 NAS credentials
###############################################################################

say "NAS credentials"

NSMB="${SVC_HOME}/Library/Preferences/nsmb.conf"
CRED_FILE="${ROOT}/.nas_credentials"

# Always prompt and always rewrite. The previous "leave it alone if it already
# has a password" shortcut meant a corrected script could not repair a file
# written by a broken one - it silently kept the broken credential.
printf 'Password for SMB user %s@%s: ' "$NAS_USER" "$NAS_HOST" >&2
# `|| true`: read returns non-zero on EOF, which under set -e would exit the
# script with no message. The emptiness check below is the real guard.
read -rs NAS_PASS || true
printf '\n' >&2
[ -n "$NAS_PASS" ] || die "Empty password."

install -d -o "$SVC_UID" -g "$SVC_UID" -m 700 "${SVC_HOME}/Library/Preferences"

# nsmb.conf carries the mount OPTIONS only. It no longer carries the password:
# mount_smbfs -N is documented to read one from here, but on current macOS it
# demonstrably does not - an interactive mount succeeds with the same
# credentials that -N rejects. Both a [SERVER:USER] and a [default] section
# were tried. The mount agent still attempts -N first, in case a future macOS
# honours it, and only then falls back to the credentials file.
umask 077
cat > "$NSMB" <<EOF
[default]
soft=yes
notify_off=yes
EOF
chown "$SVC_UID:$SVC_UID" "$NSMB"
chmod 600 "$NSMB"
ok "$NSMB written (mount options)"

# The credentials file. Same exposure as a password in nsmb.conf would have
# been - a 0600 plaintext file readable by svc and root - plus a brief
# appearance in `ps` while mount_smbfs runs, because it accepts a password
# only in the URL, never on stdin.
printf '%s' "$NAS_PASS" > "$CRED_FILE"
unset NAS_PASS
chown "$SVC_UID:$SVC_UID" "$CRED_FILE"
chmod 600 "$CRED_FILE"
ok "$CRED_FILE written (0600, owned by $SVC_USER)"

###############################################################################
## §4 Sanity check the tree nix-darwin built
###############################################################################

say "Directory tree"

for d in "$ROOT" "$LOG_DIR" "$MOUNT_PT" "${ROOT}/run" \
         "${ROOT}/jellyfin/config" "${ROOT}/jellyfin/data" \
         "${ROOT}/jellyfin/cache"  "${ROOT}/jellyfin/log"; do
  [ -d "$d" ] || die "$d missing - did 'darwin-rebuild switch' actually run?"
done
ok "all directories present"

sudo -u "$SVC_USER" test -w "${ROOT}/jellyfin/cache" \
  || die "$SVC_USER cannot write ${ROOT}/jellyfin/cache - ownership is wrong."
ok "$SVC_USER can write the Jellyfin data tree"

###############################################################################
## §5 What is left for a human
###############################################################################

cat <<EOF

$(printf '\033[1;32m')Automated part complete.$(printf '\033[0m')

Service account password (store it; you will need it only if you ever want to
switch into the session by hand):

    ${SVC_USER} / ${SVC_PASS}

TWO MANUAL STEPS REMAIN.

1. Full Disk Access - grant it from YOUR OWN account, right now.

   System Settings > Privacy & Security > Full Disk Access > [+]
   Add:  ${JELLYFIN_APP}

   Full Disk Access lives in the system-wide TCC database, so granting it once
   from your admin account covers the hidden ${SVC_USER} session too. That is
   what makes this design work at all - the hidden user has no way to answer a
   privacy prompt of its own. Without it Jellyfin sees the SMB share as empty,
   which is exactly the symptom you started with.

2. Reboot.

   On boot the Mac auto-logs into '${SVC_USER}'. You will see its (empty)
   desktop. Switch to your own account through the Fast User Switching menu -
   the ${SVC_USER} session keeps running in the background, mounts included.

VERIFY, in this order. Run these as root, NOT 'sudo -u ${SVC_USER}' - launchctl
resolves an explicit domain target reliably only when the caller has rights to
that domain.

   sudo ls -la ${SVC_HOME}/Library/LaunchAgents/   # are the agents installed?
   sudo launchctl print gui/${SVC_UID} | grep brennbach   # are they LOADED?
   sudo launchctl print gui/${SVC_UID}/de.brennbach.nas-mount
   ls -l ${ROOT}/run/nas.mounted          # exists only if the mount is real
   sudo launchctl print gui/${SVC_UID}/de.brennbach.jellyfin
   tail -f ${LOG_DIR}/jellyfin.err.log
   open http://localhost:8096

   If the plists are present but 'print gui/${SVC_UID}' does not list them,
   macOS did not auto-load them at login. Load one by hand and read the error -
   'bootstrap' reports real failures, unlike the deprecated 'load':

   sudo launchctl bootstrap gui/${SVC_UID} \\
        ${SVC_HOME}/Library/LaunchAgents/de.brennbach.nas-mount.plist

   Two things block agents silently on macOS 13+:
     sudo launchctl print-disabled gui/${SVC_UID} | grep brennbach
     sudo sfltool dumpbtm | grep -i -A8 brennbach
   The second is Background Task Management. Newly added background items can
   land disabled; they are toggled in System Settings > General >
   Login Items & Extensions, INSIDE the ${SVC_USER} session.

   Jellyfin is bound to the sentinel file: it starts only once the mount is
   proven readable, and launchd stops it if the share disappears. If
   nas.mounted never appears, the problem is the mount, not Jellyfin - read
   ${LOG_DIR}/nas-mount.err.log.

   Point Jellyfin's libraries at ${MOUNT_PT}/... - not at any path under
   /usr/local/jellyfin, which the old setup owned.

EOF