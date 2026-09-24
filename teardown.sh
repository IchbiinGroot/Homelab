#!/bin/bash
#
# teardown.sh - returns the machine to a clean slate so setup can be retested.
#
# Undoes setup.sh AND the nix-darwin module's side effects, AND the remains of
# the earlier /usr/local/jellyfin attempt.
#
# Usage:
#   sudo ./teardown.sh              FULL reset - services, accounts, app,
#                                   nix-darwin AND Nix itself. Reboot after.
#   sudo ./teardown.sh --keep-nix   everything except Nix/nix-darwin. This is
#                                   the fast loop while iterating on
#                                   services.nix; no Nix reinstall, no reboot.
#   sudo ./teardown.sh --old-only   ONLY the first attempt (jellyfin user +
#                                   daemon + /usr/local/jellyfin). svc, Nix and
#                                   Jellyfin.app all survive.
#   sudo ./teardown.sh --keep-app   leave Jellyfin.app installed
#   sudo ./teardown.sh --yes        no confirmation prompt
#
# /etc/nix-darwin is never removed - it holds these scripts.
#
# NOTE: this does not touch your flake. After running it, either
# `darwin-rebuild switch` again to rebuild everything, or remove ./services.nix
# from the flake's module list first if you want it gone for good.

set -uo pipefail

# See bootstrap_nix.sh for the reasoning. This script needs umount and mount
# from /sbin, and diskutil, sysadminctl and chown from /usr/sbin - losing any
# of them mid-teardown would leave the machine half-dismantled.
export PATH="${PATH:+$PATH:}/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Bump on every change. The banner prints it, so a stale copy on the target
# machine is visible in one line of output instead of an hour of confusion.
SCRIPT_VERSION="2026-09-05.20"
echo "--- $(basename "$0") $SCRIPT_VERSION ---" >&2


###############################################################################
## §0 Inventory - MUST match services.nix §0
###############################################################################

SVC_USER="svc"
SVC_UID="470"
SVC_HOME="/Users/svc"

ROOT="/usr/local/services"
MOUNT_PT="${ROOT}/mnt/nas"
LIBEXEC="/usr/local/libexec/brennbach"   # boot-critical scripts, outside /nix

AGENTS=("de.brennbach.jellyfin" "de.brennbach.sonarr" "de.brennbach.radarr" "de.brennbach.seerr" "de.brennbach.lidarr" "de.brennbach.prowlarr" "de.brennbach.bazarr" "de.brennbach.recyclarr" "de.brennbach.nas-mount")

# Remnants of the first attempt, cleaned up too.
OLD_USER="jellyfin"
OLD_DIR="/usr/local/jellyfin"
OLD_MOUNT="/usr/local/jellyfin/nas"
OLD_PLIST="/Library/LaunchDaemons/com.jellyfin.server.plist"

KEEP_APP=0
ASSUME_YES=0
OLD_ONLY=0
KEEP_NIX=0
for arg in "$@"; do
  case "$arg" in
    --yes|-y)   ASSUME_YES=1 ;;
    --keep-app) KEEP_APP=1 ;;
    # Keep Nix and nix-darwin. Reinstalling Nix costs several minutes and a
    # reboot, so use this while iterating on services.nix - it is the fast loop.
    --keep-nix) KEEP_NIX=1 ;;
    # Remove ONLY the first attempt (the jellyfin user, its LaunchDaemon and
    # /usr/local/jellyfin). Leaves svc, /usr/local/services, auto-login, the
    # agents and Jellyfin.app completely alone. This is what you want when the
    # old daemon is squatting on port 8096 and the new setup is otherwise fine.
    --old-only) OLD_ONLY=1; KEEP_APP=1; KEEP_NIX=1 ;;
    *) printf 'unknown flag: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

###############################################################################

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
skip() { printf '\033[0;90m   -\033[0m %s\n' "$*"; }
# warn() was MISSING while §8 called it five times - every one of those was a
# "command not found" and the message was lost. Those five are the only
# warnings in the whole teardown, and they are the ones about a Nix volume that
# could not be deleted: exactly what you must not silently miss.
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

# Same fix as install_arr.sh: `sudo -u x command -v brew` can never succeed,
# because `command` is a shell builtin and sudo needs an executable. Every brew
# uninstall below was therefore skipped, always.
find_brew() {
  local c
  for c in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -x "$c" ]; then printf '%s' "$c"; return 0; fi
  done
  return 1
}

[ "$(uname -s)" = "Darwin" ] || die "macOS only."
[ "$(id -u)" -eq 0 ] || die "Run with sudo."

###############################################################################
## §1 Show what will be destroyed, then confirm
###############################################################################

if [ "$OLD_ONLY" -eq 1 ]; then
  TARGET_USERS=("$OLD_USER")
  TARGET_DIRS=("$OLD_DIR")
  TARGET_MOUNTS=("$OLD_MOUNT")
else
  TARGET_USERS=("$SVC_USER" "$OLD_USER")
  TARGET_DIRS=("$ROOT" "$SVC_HOME" "$OLD_DIR" "$LIBEXEC")
  TARGET_MOUNTS=("$MOUNT_PT" "$OLD_MOUNT")
fi

say "The following will be removed if present"
printf '\n'
if [ "$OLD_ONLY" -eq 1 ]; then
  printf '  MODE              --old-only (first attempt only)\n\n'
  printf '  user              %s\n' "$OLD_USER"
  printf '  launch daemon     %s\n' "$OLD_PLIST"
  printf '  directory         %s\n' "$OLD_DIR"
  printf '  credentials       /etc/smb_credentials\n'
  printf '\n'
  printf '  NOT touched:      %s and its home, %s, auto-login,\n' "$SVC_USER" "$ROOT"
  printf '                    the launch agents, Jellyfin.app, your own account\n'
else
  printf '  user + group      %s (uid %s)\n' "$SVC_USER" "$SVC_UID"
  printf '  home              %s\n' "$SVC_HOME"
  printf '  service tree      %s\n' "$ROOT"
  printf '  auto-login        /etc/kcpassword, loginwindow autoLoginUser\n'
  printf '  launch agents     %s\n' "${AGENTS[*]}"
  printf '  old attempt       user %s, %s, %s\n' "$OLD_USER" "$OLD_DIR" "$OLD_PLIST"
  [ "$KEEP_APP" -eq 0 ] && printf '  application       /Applications/Jellyfin.app (brew cask)\n'
  if [ "$KEEP_NIX" -eq 0 ]; then
    printf '  nix-darwin        /run/current-system, /etc/static, org.nixos.* daemons\n'
    printf '  NIX ITSELF        the /nix APFS volume, _nixbld users, /etc/nix,\n'
    printf '                    synthetic.conf + fstab entries, /etc shell files restored\n'
  else
    printf '  (keeping nix and nix-darwin: --keep-nix)\n'
  fi
  printf '\n'
  printf '  NOT touched:      your own account, FileVault, Homebrew itself,\n'
  printf '                    anything on the NAS, and /etc/nix-darwin - that\n'
  printf '                    holds these scripts, so removing it would leave\n'
  printf '                    you with no way to rebuild\n'
fi
printf '\n'

if [ "$ASSUME_YES" -ne 1 ]; then
  printf 'Type DESTROY to continue: '
  read -r reply
  [ "$reply" = "DESTROY" ] || die "Aborted; nothing changed."
fi

###############################################################################
## §2 Stop the agents
###############################################################################

# Both LaunchDaemons go BEFORE the agents are booted out: session-bootstrap
# would helpfully re-bootstrap them 30 seconds later, and arr-update could fire
# mid-teardown and start reinstalling the apps being removed.
#
# Each daemon handled INDEPENDENTLY. The old code removed arr-update only
# inside the branch that found the session-bootstrap plist, so if one existed
# without the other the weekly updater survived a full teardown - and then ran
# against a machine that no longer had the user, the directories or the apps.
if [ "$OLD_ONLY" -eq 1 ]; then
  skip "keeping the brennbach LaunchDaemons (--old-only)"
else
  for label in de.brennbach.session-bootstrap de.brennbach.arr-update; do
    plist="/Library/LaunchDaemons/${label}.plist"
    launchctl bootout "system/${label}" 2>/dev/null || true
    if [ -f "$plist" ]; then
      rm -f "$plist" && ok "removed $plist"
    else
      skip "$plist absent"
    fi
  done
  # Rotation config for logs that are about to stop existing.
  if [ -f /etc/newsyslog.d/de.brennbach.conf ]; then
    rm -f /etc/newsyslog.d/de.brennbach.conf && ok "removed /etc/newsyslog.d/de.brennbach.conf"
  else
    skip "/etc/newsyslog.d/de.brennbach.conf absent"
  fi
fi

say "Stopping LaunchAgents"
if [ "$OLD_ONLY" -eq 1 ]; then
  skip "keeping ${AGENTS[*]} (--old-only)"
else
for label in "${AGENTS[@]}"; do
  if launchctl print "gui/${SVC_UID}/${label}" >/dev/null 2>&1; then
    launchctl bootout "gui/${SVC_UID}/${label}" 2>/dev/null && ok "booted out $label" \
      || skip "could not boot out $label"
  else
    skip "$label not loaded"
  fi
  rm -f "${SVC_HOME}/Library/LaunchAgents/${label}.plist"
done

# Everything the service account still has running, not just Jellyfin. booting
# a job out removes the launchd JOB and does not reap its process tree - Bazarr
# forks a python worker that outlives it, and a surviving process both holds a
# port and can keep sysadminctl from deleting the account underneath it.
if pgrep -u "$SVC_UID" >/dev/null 2>&1; then
  pkill -u "$SVC_UID" 2>/dev/null || true
  sleep 3
  if pgrep -u "$SVC_UID" >/dev/null 2>&1; then
    pkill -9 -u "$SVC_UID" 2>/dev/null || true
    sleep 2
  fi
  if pgrep -u "$SVC_UID" >/dev/null 2>&1; then
    warn "processes owned by uid ${SVC_UID} survived SIGKILL:"
    ps -U "$SVC_UID" -o pid,command >&2 2>/dev/null || true
  else
    ok "all processes owned by ${SVC_USER} stopped"
  fi
else
  skip "no processes owned by ${SVC_USER}"
fi
fi

# The old LaunchDaemon from the first attempt.
if [ -f "$OLD_PLIST" ]; then
  launchctl bootout system "$OLD_PLIST" 2>/dev/null || launchctl unload "$OLD_PLIST" 2>/dev/null || true
  rm -f "$OLD_PLIST" && ok "removed $OLD_PLIST"
else
  skip "$OLD_PLIST absent"
fi

# The old daemon ran as the jellyfin user, not svc - kill anything left of it.
pkill -u "$OLD_USER" 2>/dev/null || true

###############################################################################
## §3 Unmount - before deleting anything, so rm never walks the NAS
###############################################################################

say "Unmounting"
for mp in "${TARGET_MOUNTS[@]}"; do
  if mount | grep -q " on ${mp} "; then
    umount "$mp" 2>/dev/null || umount -f "$mp" 2>/dev/null || diskutil unmount force "$mp" >/dev/null 2>&1
    if mount | grep -q " on ${mp} "; then
      die "$mp is STILL mounted. Refusing to continue - deleting a directory
       tree with a live network mount inside it would recurse onto the NAS.
       Find the holder with:  lsof +D $mp"
    fi
    ok "unmounted $mp"
  else
    skip "$mp not mounted"
  fi
done

###############################################################################
## §4 Auto-login
###############################################################################

say "Auto-login"
if [ "$OLD_ONLY" -eq 1 ]; then
  skip "leaving auto-login intact (--old-only)"
else
  rm -f /etc/kcpassword && ok "removed /etc/kcpassword"
  defaults delete /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null \
    && ok "cleared autoLoginUser" || skip "autoLoginUser was not set"
  defaults delete /Library/Preferences/com.apple.loginwindow Hide500Users 2>/dev/null \
    && ok "cleared Hide500Users" || skip "Hide500Users was not set"
fi

###############################################################################
## §5 Users
###############################################################################

say "Deleting accounts"
# nix-darwin refuses to delete users with uid <= 501, so it is done here.
for u in "${TARGET_USERS[@]}"; do
  if id -u "$u" >/dev/null 2>&1; then
    sysadminctl -deleteUser "$u" >/dev/null 2>&1 || dscl . -delete "/Users/$u" 2>/dev/null
    if id -u "$u" >/dev/null 2>&1; then
      skip "could not delete user $u"
    else
      ok "deleted user $u"
    fi
  else
    skip "user $u absent"
  fi
done

if [ "$OLD_ONLY" -eq 0 ] && dscl . -read "/Groups/${SVC_USER}" >/dev/null 2>&1; then
  dscl . -delete "/Groups/${SVC_USER}" 2>/dev/null && ok "deleted group ${SVC_USER}"
fi
dscacheutil -flushcache 2>/dev/null || true

###############################################################################
## §6 Directories
###############################################################################

say "Removing directories"
for d in "${TARGET_DIRS[@]}"; do
  if [ -d "$d" ]; then
    # Paranoia: never rm -rf a path that still has something mounted under it.
    if mount | grep -q " on ${d}"; then
      skip "$d has a live mount under it - skipped"
      continue
    fi
    rm -rf "$d" && ok "removed $d" || skip "could not remove $d"
  else
    skip "$d absent"
  fi
done

# Old credentials file from the first attempt.
[ -f /etc/smb_credentials ] && rm -f /etc/smb_credentials && ok "removed /etc/smb_credentials"

###############################################################################
## §7 Application
###############################################################################

if [ "$KEEP_APP" -eq 0 ]; then
  say "Removing Jellyfin.app"
  ADMIN="${SUDO_USER:-}"
  BREW="$(find_brew || true)"
  if [ -n "$ADMIN" ] && [ -n "$BREW" ]; then
    sudo -u "$ADMIN" -H "$BREW" uninstall --cask jellyfin >/dev/null 2>&1 \
      && ok "brew uninstalled jellyfin cask" || skip "cask not installed via brew"
  else
    skip "no brew binary or no SUDO_USER - removing Jellyfin.app by path only"
  fi
  [ -d /Applications/Jellyfin.app ] && rm -rf /Applications/Jellyfin.app && ok "removed /Applications/Jellyfin.app"

  # The four .NET *Arrs come from install_arr.sh, not from brew - their casks
  # are disabled - so they have to be removed by path.
  for b in Sonarr Radarr Lidarr Prowlarr; do
    if [ -d "/Applications/$b.app" ]; then
      rm -rf "/Applications/$b.app" && ok "removed /Applications/$b.app"
    else
      skip "/Applications/$b.app absent"
    fi
  done
  # Bazarr and Recyclarr are formulas, so brew can take them back.
  if [ -n "$ADMIN" ] && [ -n "$BREW" ]; then
    sudo -u "$ADMIN" -H "$BREW" uninstall bazarr >/dev/null 2>&1 \
      && ok "brew uninstalled bazarr" || skip "bazarr not installed via brew"
    sudo -u "$ADMIN" -H "$BREW" uninstall recyclarr >/dev/null 2>&1 \
      && ok "brew uninstalled recyclarr" || skip "recyclarr not installed via brew"
    sudo -u "$ADMIN" -H "$BREW" untap recyclarr/recyclarr >/dev/null 2>&1 || true
  fi
else
  skip "keeping /Applications/Jellyfin.app"
fi

###############################################################################
## §8 nix-darwin and Nix
###############################################################################

NIX_VOLUME_GONE=1

if [ "$KEEP_NIX" -eq 1 ]; then
  say "Nix"
  skip "keeping nix and nix-darwin (--keep-nix / --old-only)"
else
  say "Removing nix-darwin"

  # Every org.nixos.* daemon: nix-daemon, darwin-store, activate-system.
  for p in /Library/LaunchDaemons/org.nixos.*.plist; do
    [ -e "$p" ] || continue
    label="$(basename "$p" .plist)"
    launchctl bootout "system/${label}" 2>/dev/null || true
    rm -f "$p" && ok "removed $p"
  done

  rm -rf /run/current-system 2>/dev/null || true
  rm -f  /etc/static 2>/dev/null || true
  rm -rf /nix/var/nix/profiles/system* 2>/dev/null || true
  ok "nix-darwin system artifacts removed"

  say "Removing Nix"

  # Determinate's installer can uninstall itself properly; prefer it.
  if [ -x /nix/nix-installer ]; then
    /nix/nix-installer uninstall --no-confirm 2>/dev/null \
      && ok "nix-installer uninstalled Nix" || warn "nix-installer uninstall failed"
  fi

  # Build users and group.
  for u in $(dscl . -list /Users 2>/dev/null | grep '^_nixbld'); do
    dscl . -delete "/Users/$u" 2>/dev/null || true
  done
  dscl . -delete /Groups/nixbld 2>/dev/null || true
  ok "_nixbld users and group removed"

  # Restore Apple's shell files. Two generations of backup can exist:
  #   .backup-before-nix  - Apple's original, saved by the Nix installer
  #   .before-nix-darwin  - Apple's original + Nix's block, saved by nix-darwin
  # With Nix going away we want the pristine one.
  #
  # This is the step that leaves you with a BROKEN LOGIN SHELL when it does
  # nothing, and it used to be able to do nothing silently. nix-darwin does not
  # write /etc/zshrc as a file: it writes a SYMLINK to /etc/static/zshrc, which
  # points into /nix/store. `rm -f /etc/static` above therefore turns
  # /etc/zshrc and /etc/bashrc into dangling symlinks - and zsh SKIPS an
  # unreadable /etc/zshrc without a word. No PS1 (so the prompt loses the
  # working directory), no compinit (so anything sourcing a completion script
  # dies with "command not found: compdef"), and rebooting cannot help.
  # So: restore if we can, and if we cannot, never leave a dangling symlink
  # behind.
  for f in /etc/bashrc /etc/zshrc /etc/zshenv /etc/bash.bashrc /etc/profile; do
    if [ -e "${f}.backup-before-nix" ]; then
      mv -f "${f}.backup-before-nix" "$f" && ok "restored $f (pristine)"
      rm -f "${f}.before-nix-darwin"
    elif [ -e "${f}.before-nix-darwin" ]; then
      mv -f "${f}.before-nix-darwin" "$f" && ok "restored $f (pre-nix-darwin)"
    elif [ -L "$f" ] && [ ! -e "$f" ]; then
      # -L true, -e false: a symlink whose target is gone. Always nix-darwin's,
      # because Apple ships these as regular files.
      rm -f "$f"
      warn "removed dangling symlink $f (no backup existed to restore)"
    fi
  done
  rm -f /etc/zshrc.local && ok "removed /etc/zshrc.local"

  # /etc/zshrc specifically: an absent one is survivable but unpleasant - you
  # get zsh's built-in prompt with no directory in it and no completion. If
  # neither backup existed, put back the essentials Apple's file provides.
  # Clearly NOT a copy of Apple's original, and it says so in its own header so
  # that whoever finds it later knows to replace it.
  if [ ! -f /etc/zshrc ]; then
    cat > /etc/zshrc <<'ZSHRC_EOF'
# Minimal /etc/zshrc written by teardown.sh.
#
# This is NOT Apple's original. It was written because neither
# /etc/zshrc.backup-before-nix nor /etc/zshrc.before-nix-darwin existed to
# restore, and leaving no /etc/zshrc at all costs you the prompt and
# completion. It covers what Apple's file provides that you actually notice.
# To get the real thing back, copy /etc/zshrc from another Mac on the same
# macOS version, or reinstall macOS over the top.

if [[ "$(locale LC_CTYPE)" == "UTF-8" ]]; then
	setopt COMBINING_CHARS
fi

# Not Apple's, but zsh's `log` builtin shadows /usr/bin/log, which is worse.
disable log

HISTFILE=${ZDOTDIR:-$HOME}/.zsh_history
HISTSIZE=2000
SAVEHIST=1000

setopt BEEP

# The working directory in the prompt.
PS1="%n@%m %1~ %# "

# Without this, every completion script sourced from ~/.zshrc fails with
# "command not found: compdef".
autoload -Uz compinit && compinit

# Session restore and working-directory tracking. Shipped by macOS; untouched
# by Nix, so it should still be here.
if [ "$TERM_PROGRAM" = "Apple_Terminal" ] && [ -z "${INSIDE_EMACS:-}" ]; then
  [ -r /etc/zshrc_Apple_Terminal ] && . /etc/zshrc_Apple_Terminal
fi
ZSHRC_EOF
    chown root:wheel /etc/zshrc
    chmod 644 /etc/zshrc
    warn "no /etc/zshrc backup existed; wrote a minimal replacement."
    warn "It is not Apple's original - see the comment at the top of the file."
  fi

  # Say plainly whether the login shell survived. A teardown that leaves a
  # broken shell should not be reported as a success.
  for f in /etc/zshrc /etc/bashrc; do
    if [ -f "$f" ] && [ -r "$f" ]; then
      ok "$f is a readable regular file"
    elif [ -e "$f" ] || [ -L "$f" ]; then
      warn "$f exists but is not a readable regular file - your shell will"
      warn "start without it. Inspect with: ls -la $f"
    else
      skip "$f absent (bash is not the login shell on modern macOS)"
    fi
  done

  rm -rf /etc/nix /var/root/.nix-profile /var/root/.nix-defexpr /var/root/.nix-channels
  if [ -n "${SUDO_USER:-}" ]; then
    HOME_DIR="$(dscl . -read "/Users/${SUDO_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
    [ -n "$HOME_DIR" ] && rm -rf "${HOME_DIR}/.nix-profile" "${HOME_DIR}/.nix-defexpr" \
                                "${HOME_DIR}/.nix-channels" "${HOME_DIR}/.cache/nix"
  fi
  ok "profiles and channels removed"

  # The mount point comes from synthetic.conf, the mount from fstab.
  if [ -e /etc/synthetic.conf ]; then
    grep -vE '^(nix|run)([[:space:]]|$)' /etc/synthetic.conf > /tmp/synthetic.$$ || true
    if [ -s /tmp/synthetic.$$ ]; then mv /tmp/synthetic.$$ /etc/synthetic.conf
    else rm -f /tmp/synthetic.$$ /etc/synthetic.conf; fi
    ok "cleaned /etc/synthetic.conf"
  fi
  if [ -e /etc/fstab ] && grep -q 'Nix Store' /etc/fstab 2>/dev/null; then
    grep -v 'Nix Store' /etc/fstab > /tmp/fstab.$$ || true
    if [ -s /tmp/fstab.$$ ]; then mv /tmp/fstab.$$ /etc/fstab; else rm -f /tmp/fstab.$$ /etc/fstab; fi
    ok "cleaned /etc/fstab"
  fi

  # The APFS volume. Matched by name so we can never delete the wrong one.
  NIX_VOL="$(diskutil list 2>/dev/null | awk '/APFS Volume Nix Store/ {print $NF}')"
  VOL_COUNT="$(printf '%s\n' "$NIX_VOL" | grep -c '[a-z0-9]' || true)"
  if [ "$VOL_COUNT" -eq 1 ]; then
    umount -f /nix 2>/dev/null || diskutil unmount force /nix >/dev/null 2>&1 || true
    if diskutil apfs deleteVolume "$NIX_VOL" >/dev/null 2>&1; then
      ok "deleted APFS volume $NIX_VOL (Nix Store)"
    else
      NIX_VOLUME_GONE=0
      warn "could not delete APFS volume $NIX_VOL - something still holds /nix."
      warn "Reboot, then run:  sudo diskutil apfs deleteVolume $NIX_VOL"
    fi
  elif [ "$VOL_COUNT" -eq 0 ]; then
    # No named volume found. That normally means a single-user install where
    # /nix is a plain directory - but it could also mean detection failed while
    # a volume is still mounted there. Never rm -rf a live mount point.
    if mount | grep -q ' on /nix '; then
      NIX_VOLUME_GONE=0
      warn "/nix is still a MOUNT POINT but no 'Nix Store' volume was matched."
      warn "Refusing to delete it. Inspect with:  diskutil list"
    else
      skip "no 'Nix Store' APFS volume (single-user install, or already gone)"
      rm -rf /nix 2>/dev/null || true
    fi
  else
    NIX_VOLUME_GONE=0
    warn "found $VOL_COUNT volumes named 'Nix Store'; refusing to guess. Delete by hand."
  fi
fi

###############################################################################

cat <<EOF

$(printf '\033[1;32m')Teardown complete.$(printf '\033[0m')

Left behind deliberately:

  * /etc/nix-darwin - it holds these scripts. Removing it would leave you with
    nothing to rebuild from.
  * The Full Disk Access entry for Jellyfin, in System Settings > Privacy &
    Security. macOS has no supported CLI to revoke a single TCC grant. It is
    now a dangling entry; reinstalling the app reuses it, but VERIFY it points
    at the new bundle before trusting it.
  * Homebrew itself, and your own account.

To rebuild from scratch, run bootstrap_nix.sh from WHEREVER YOUR CURRENT COPY
of the scripts lives - it copies everything next to it into /etc/nix-darwin
before it builds anything, so the working directory is the source of truth:

    cd ~/Desktop/Homelab && ./bootstrap_nix.sh      # NOT with sudo

/etc/nix-darwin still holds the previous copy. If that is the newest one you
have, run it from there instead:

    /etc/nix-darwin/bootstrap_nix.sh               # NOT with sudo

EOF

if [ "$KEEP_NIX" -eq 0 ]; then
  if [ "$NIX_VOLUME_GONE" -eq 1 ]; then
    printf 'REBOOT FIRST. The /nix mount point is created at boot from\n'
    printf 'synthetic.conf; until you reboot, a reinstall will trip over the\n'
    printf 'remains of the old one.\n\n    sudo shutdown -r now\n\n'
  else
    printf 'REBOOT, then finish removing the volume as printed above, THEN\n'
    printf 'run bootstrap_nix.sh.\n\n    sudo shutdown -r now\n\n'
  fi
fi
