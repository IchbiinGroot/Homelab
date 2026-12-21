#!/bin/bash
#
# bootstrap_nix.sh - from a machine with no Nix at all, to a working
# `sudo darwin-rebuild switch`.
#
#   1. installs Nix (official multi-user installer)
#   2. loads the Nix profile into THIS shell, so later steps work immediately
#   3. renames /etc/bashrc and /etc/zshrc out of the way for nix-darwin
#   4. copies flake.nix + services.nix into /etc/nix-darwin
#   5. bootstraps nix-darwin and runs the first switch
#   6. restores Terminal.app's shell integration that nix-darwin drops
#
# RUN AS YOUR NORMAL ADMIN USER, NOT WITH SUDO. The Nix installer refuses to
# run as root and escalates on its own; this script does the same.
#
#   ./bootstrap_nix.sh
#
# Idempotent: every step detects work already done and skips it.
#
# This script does NOT uninstall Nix. The official installer has no uninstall
# command - removing it means deleting the /nix volume, the _nixbld users, the
# two launchd daemons and restoring the /etc backups by hand.

set -euo pipefail

# Guarantee the system tool directories are reachable. /usr/sbin and /sbin are
# put on PATH by path_helper, which runs from /etc/zprofile - and only for
# LOGIN shells. Over ssh, from another script, or from a shell that never read
# it, they are simply absent, and then scutil, chown, sysadminctl, diskutil and
# umount all vanish. Appended, not prepended, so nothing already on your PATH
# changes precedence.
export PATH="${PATH:+$PATH:}/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Bump on every change. The banner prints it, so a stale copy on the target
# machine is visible in one line of output instead of an hour of confusion.
SCRIPT_VERSION="2026-10-01.01"
echo "--- $(basename "$0") $SCRIPT_VERSION ---" >&2


###############################################################################
## §0 Inventory
###############################################################################

# Where the declarative config will live. Deliberately NOT ~/Desktop: that
# folder is TCC-protected, and under OneDrive Known Folder Move it becomes a
# FileProvider mount that root cannot read at all.
DARWIN_DIR="/etc/nix-darwin"

# Files this script expects to find next to itself.
NEEDED=("flake.nix" "services.nix" "sync.sh")

NIX_BIN="/nix/var/nix/profiles/default/bin/nix"
NIX_PROFILE_SH="/nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh"
NIX_INSTALL_URL="https://nixos.org/nix/install"

EXTRA_FEATURES="nix-command flakes"

###############################################################################

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
skip() { printf '\033[0;90m   -\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

###############################################################################
## §1 Preflight
###############################################################################

say "Preflight"

[ "$(uname -s)" = "Darwin" ] || die "macOS only."

# The Nix installer refuses to run as root, and running this whole script under
# sudo would install Nix into root's profile instead of yours.
[ "$(id -u)" -ne 0 ] || die "Do NOT run this with sudo. Run it as your normal
       admin user - it will ask for your password when it needs root."

id -Gn | tr ' ' '\n' | grep -qx admin \
  || die "$(id -un) is not in the 'admin' group; this needs an admin account."
ok "running as $(id -un) (admin)"

for f in "${NEEDED[@]}"; do
  [ -f "${SRC_DIR}/${f}" ] || die "${f} not found next to this script (${SRC_DIR})."
done
ok "found ${NEEDED[*]}"

command -v scutil >/dev/null 2>&1 \
  || die "scutil not found. It lives in /usr/sbin, so your PATH is missing the
       system directories. PATH is currently:
         ${PATH}
       Start a normal login shell (open a new Terminal window) and retry."

HOSTNAME_LOCAL="$(scutil --get LocalHostName || true)"
[ -n "$HOSTNAME_LOCAL" ] \
  || die "scutil returned an empty LocalHostName. Set one in
       System Settings > General > Sharing > Local hostname, then retry."
ok "LocalHostName = ${HOSTNAME_LOCAL}"

# The flake attribute must match, or --flake .#name must name it explicitly.
if ! grep -q "darwinConfigurations\.\"\?${HOSTNAME_LOCAL}\"\?" "${SRC_DIR}/flake.nix"; then
  warn "flake.nix has no darwinConfigurations entry for '${HOSTNAME_LOCAL}'."
  warn "Found instead:"
  grep -n 'darwinConfigurations' "${SRC_DIR}/flake.nix" >&2 || true
  die  "Rename the attribute to match, or change LocalHostName."
fi
ok "flake.nix defines darwinConfigurations.${HOSTNAME_LOCAL}"

###############################################################################
## §2 Nix
###############################################################################

say "Nix"

if [ -e "$NIX_BIN" ]; then
  skip "Nix already installed"
elif [ -d /nix ]; then
  die "/nix exists but ${NIX_BIN} does not. A previous install was removed
       incompletely. Clean it up before continuing - the installer will not
       proceed over a half-removed /nix."
else
  say "Installing Nix (multi-user). It will ask for your password and for
      confirmation; answer its prompts."
  TMP_INSTALLER="$(mktemp -t nix-install)"
  curl -fsSL "$NIX_INSTALL_URL" -o "$TMP_INSTALLER" \
    || die "Could not download the Nix installer."
  sh "$TMP_INSTALLER" --daemon
  rm -f "$TMP_INSTALLER"
  [ -e "$NIX_BIN" ] || die "Install finished but ${NIX_BIN} is missing."
  ok "Nix installed"
fi

# Load Nix into THIS shell. A login shell would pick this up from /etc/zshrc,
# but we are mid-script and cannot rely on the parent shell having done it -
# and in a moment we are going to rename /etc/zshrc anyway.
if [ -e "$NIX_PROFILE_SH" ]; then
  # shellcheck disable=SC1090
  set +u; . "$NIX_PROFILE_SH"; set -u
  ok "Nix profile loaded into this shell"
fi

"$NIX_BIN" --extra-experimental-features "$EXTRA_FEATURES" --version >/dev/null \
  || die "${NIX_BIN} is present but not runnable."
ok "$("$NIX_BIN" --version)"

###############################################################################
## §2b CA bundle
###############################################################################

say "CA bundle"

# curl reports 77 - "Problem with the SSL CA cert (path? access rights?)" - for
# a dangling symlink, an empty file and a file that is not PEM, not only for
# one it cannot read. And the process that reads this file is root (the daemon,
# below), not you. `[ -r "$f" ]` tests none of that correctly, so test all of
# it, as root.
ca_usable() {
  local f="${1:-}"
  [ -n "$f" ] || return 1
  sudo /bin/test -f "$f" || return 1      # -f, so a dangling symlink fails
  sudo /bin/test -r "$f" || return 1
  sudo /bin/test -s "$f" || return 1
  sudo /usr/bin/grep -q 'BEGIN CERTIFICATE' "$f" 2>/dev/null || return 1
}

# Order matters, and it is the reverse of what it used to be.
#   * /etc/ssl/cert.pem is Apple's own bundle: a plain file outside /nix, so it
#     cannot be garbage-collected away and cannot dangle when the default
#     profile is rewritten. services.nix pins this same path for after the
#     first switch - keeping the two in step means one path to reason about.
#   * the profile bundle is a symlink chain into /nix/store, and is only a
#     fallback for a macOS that somehow lacks Apple's.
#   * $NIX_SSL_CERT_FILE is tried LAST, deliberately: a stale value inherited
#     from a half-removed earlier install is one of the ways this breaks.
CERT=""
for c in /etc/ssl/cert.pem \
         /nix/var/nix/profiles/default/etc/ssl/certs/ca-bundle.crt \
         "${NIX_SSL_CERT_FILE:-}"; do
  if ca_usable "$c"; then CERT="$c"; break; fi
done
[ -n "$CERT" ] || die "No usable CA bundle found. Looked for /etc/ssl/cert.pem,
       /nix/var/nix/profiles/default/etc/ssl/certs/ca-bundle.crt and
       \$NIX_SSL_CERT_FILE. 'Usable' means: exists after following symlinks,
       readable BY ROOT, non-empty, and holding PEM certificates."
ok "CA bundle: ${CERT} ($(sudo /usr/bin/grep -c 'BEGIN CERTIFICATE' "$CERT") certificates)"

# Everything this script runs from here on - setup.sh, install_arr.sh, any nix
# invocation not already wrapped in `sudo env` - inherits it.
export NIX_SSL_CERT_FILE="$CERT"

# The nix DAEMON does the building and the substituting, and it has its own
# launchd environment. `sudo env` cannot reach it. With no NIX_SSL_CERT_FILE it
# falls back to nix's compiled-in Linux default,
# /etc/ssl/certs/ca-certificates.crt, which does not exist on macOS, and every
# download dies with 77. The daemon's plist is the right place - nix.conf is
# not ours to edit. After the first switch, nix.settings.ssl-cert-file in
# services.nix takes over and this becomes redundant.
NIX_DAEMON_LABEL="org.nixos.nix-daemon"
NIX_DAEMON_PLIST="/Library/LaunchDaemons/${NIX_DAEMON_LABEL}.plist"

# What the RUNNING daemon actually has, as opposed to what is on disk. This is
# the only honest test, and its absence is why this section was silently
# useless before.
# The trailing `|| true` is not decoration. Two ways this pipeline exits
# non-zero on a perfectly normal run: the daemon is not loaded, so `launchctl
# print` fails; or `head -1` closes the pipe, `sed` takes SIGPIPE, and pipefail
# propagates 141 (build log bug #1). Either would kill `LIVE_CERT="$(...)"`
# under set -e, because an assignment carries its substitution's exit status.
daemon_cert() {
  sudo launchctl print "system/${NIX_DAEMON_LABEL}" 2>/dev/null \
    | sed -n 's/^[[:space:]]*NIX_SSL_CERT_FILE => //p' | head -1 || true
}

if [ ! -f "$NIX_DAEMON_PLIST" ]; then
  # Not a "skip". Without this the first switch fails on SSL, and the previous
  # version passed over it in grey text.
  warn "${NIX_DAEMON_PLIST} not found."
  warn "Daemon plists matching 'nix':"
  ls -1 /Library/LaunchDaemons/ 2>/dev/null | grep -i nix >&2 || warn "  (none)"
  warn "If the daemon is bootstrapped from another path or label, downloads"
  warn "will fail with 'Problem with the SSL CA cert (path? access rights?) (77)'."
else
  PB=/usr/libexec/PlistBuddy
  sudo "$PB" -c "Add :EnvironmentVariables dict" "$NIX_DAEMON_PLIST" >/dev/null 2>&1 || true
  sudo "$PB" -c "Delete :EnvironmentVariables:NIX_SSL_CERT_FILE" "$NIX_DAEMON_PLIST" >/dev/null 2>&1 || true
  sudo "$PB" -c "Add :EnvironmentVariables:NIX_SSL_CERT_FILE string ${CERT}" "$NIX_DAEMON_PLIST" >/dev/null 2>&1 \
    || die "could not write NIX_SSL_CERT_FILE into ${NIX_DAEMON_PLIST}."
  ok "plist on disk now sets NIX_SSL_CERT_FILE=${CERT}"

  if [ "$(daemon_cert)" = "$CERT" ]; then
    skip "running daemon already has it"
  else
    # THE BUG THIS SECTION EXISTED TO FIX AND DID NOT FIX.
    # `launchctl kickstart -k` restarts the job from the definition launchd
    # already holds IN MEMORY. It does not re-read the plist. So the edit above
    # landed on disk and changed nothing: every run looked correct and every
    # download still failed with 77. Applying a plist change means tearing the
    # job out of the domain and bootstrapping it again.
    say "Reloading the nix-daemon so it reads the edited plist"
    sudo launchctl bootout "system/${NIX_DAEMON_LABEL}" >/dev/null 2>&1 || true

    # bootout is ASYNCHRONOUS (build log bug #2): it returns before the job has
    # left the domain, and bootstrapping into a domain that still holds the
    # label fails with "Operation already in progress". Swallow that and the
    # machine is left with no nix-daemon at all.
    for _ in $(seq 1 60); do
      sudo launchctl print "system/${NIX_DAEMON_LABEL}" >/dev/null 2>&1 || break
      sleep 0.25
    done

    sudo launchctl bootstrap system "$NIX_DAEMON_PLIST" \
      || die "could not bootstrap ${NIX_DAEMON_LABEL}. There is now NO nix-daemon
       running. Recover with:
         sudo launchctl bootstrap system ${NIX_DAEMON_PLIST}"

    # The socket is created by the daemon after it starts; a nix command that
    # races it fails with "cannot connect to socket".
    for _ in $(seq 1 60); do
      [ -S /nix/var/nix/daemon-socket/socket ] && break
      sleep 0.25
    done
    ok "nix-daemon reloaded from disk"
  fi

  # Verify against the live job, not against our own hopes.
  LIVE_CERT="$(daemon_cert)"
  if [ "$LIVE_CERT" = "$CERT" ]; then
    ok "running daemon confirmed: NIX_SSL_CERT_FILE=${LIVE_CERT}"
  else
    warn "the running nix-daemon reports NIX_SSL_CERT_FILE='${LIVE_CERT:-<unset>}',"
    warn "not '${CERT}'. Downloads will likely fail with"
    warn "  Problem with the SSL CA cert (path? access rights?) (77)"
    warn "Inspect with: sudo launchctl print system/${NIX_DAEMON_LABEL}"
  fi
fi

# Prove a real fetch works before spending twenty minutes on a switch that dies
# on the first download. This covers the CLIENT's SSL path only - the client
# downloads the file itself and hands the bytes to the daemon to add to the
# store. The DAEMON's own SSL path is what `launchctl print` was checked for
# above; there is no cheap way to force a substitution here, and a slow one
# would just be the switch.
say "Verifying downloads"
if ! "$NIX_BIN" --extra-experimental-features "$EXTRA_FEATURES" \
       store prefetch-file --help >/dev/null 2>&1; then
  # Nix older than 2.13. Not worth failing the bootstrap over a missing test.
  skip "this nix has no 'store prefetch-file'; skipping the fetch test"
else
  NIX_FETCH_TEST=(sudo env NIX_SSL_CERT_FILE="$CERT" "$NIX_BIN"
                  --extra-experimental-features "$EXTRA_FEATURES"
                  --option ssl-cert-file "$CERT"
                  store prefetch-file --name nix-cache-info
                  https://cache.nixos.org/nix-cache-info)
  if "${NIX_FETCH_TEST[@]}" >/dev/null 2>&1; then
    ok "fetched https://cache.nixos.org/nix-cache-info"
  else
    warn "test fetch from cache.nixos.org FAILED. Repeating it with output:"
    "${NIX_FETCH_TEST[@]}" >&2 || true
    die "Downloads do not work yet, so the switch below would fail on SSL. If
       the error above is 'SSL CA cert (path? access rights?) (77)', the CA
       path is still not reaching the client. Check the daemon separately:
         sudo launchctl print system/${NIX_DAEMON_LABEL} | grep -i ssl"
  fi
fi

###############################################################################
## §3 Make room for nix-darwin in /etc
###############################################################################

say "/etc shell files"

# nix-darwin refuses to activate if these hold content it does not recognise -
# and it WILL have content, because the Nix installer just added its own block.
# programs.zsh.enable defaults to true, which is why this happens even for a
# configuration that never mentions zsh.
for f in /etc/bashrc /etc/zshrc; do
  if [ -e "$f" ] && [ ! -e "${f}.before-nix-darwin" ]; then
    sudo mv "$f" "${f}.before-nix-darwin"
    ok "moved $f -> ${f}.before-nix-darwin"
  elif [ -e "${f}.before-nix-darwin" ]; then
    skip "${f}.before-nix-darwin already exists"
  else
    skip "$f absent"
  fi
done

# From here until nix-darwin activates, THIS MACHINE HAS NO /etc/zshrc. If the
# script dies in between - and §5 is where it died, on SSL error 77 - the move
# above is never undone and nix-darwin never writes the replacement. You are
# left with no /etc/zshrc at all, which zsh skips in silence: no PS1, so the
# prompt loses the working directory, and no compinit, so anything sourcing a
# completion script fails with "command not found: compdef". Nothing about it
# is announced, and a reboot cannot help, because the file is simply gone.
#
# The condition is the file's actual state rather than a "did we get there"
# flag, so this is correct however the script exits: after a successful switch
# /etc/zshrc exists and the trap does nothing.
restore_etc_shell_files() {
  local f
  for f in /etc/bashrc /etc/zshrc; do
    if [ ! -e "$f" ] && [ -e "${f}.before-nix-darwin" ]; then
      sudo mv "${f}.before-nix-darwin" "$f" \
        && warn "put ${f} back - nix-darwin never activated, so nothing else would have"
    fi
  done
}
trap restore_etc_shell_files EXIT

###############################################################################
## §4 Install the configuration
###############################################################################

say "Configuration"

sudo mkdir -p "$DARWIN_DIR"
# root:wheel, not the invoking user. These files become root-executed code -
# the flake nix-darwin builds from, and the scripts sudo runs - so a
# user-writable copy is a privilege escalation waiting to be noticed.
sudo chown root:wheel "$DARWIN_DIR"
sudo chmod 755 "$DARWIN_DIR"

say "Copying the scripts next to this one into ${DARWIN_DIR}"
for f in "${NEEDED[@]}" setup.sh teardown.sh install_arr.sh diagnose.sh bootstrap_nix.sh repair_shell.sh activate_services.sh Caddyfile services.json; do
  [ -f "${SRC_DIR}/${f}" ] || { skip "${f} not present next to this script"; continue; }
  # If this script is being run FROM ${DARWIN_DIR} - a perfectly reasonable way
  # to keep everything in one place - source and destination are the same file.
  # Copying it onto itself truncates it. Normalise and skip instead.
  if [ "${SRC_DIR}/${f}" -ef "${DARWIN_DIR}/${f}" ]; then
    skip "${f} is already in place"
  else
    # `sudo tee < src` rather than `cp` or `sudo cp`, because BOTH ends are
    # awkward:
    #   * the destination may already hold root-owned files from an earlier
    #     `sudo cp`, and a plain `cp` over those fails with EACCES - which
    #     under set -e aborts the whole bootstrap;
    #   * the SOURCE is often ~/Desktop, which is TCC-protected and, under
    #     OneDrive Known Folder Move, a FileProvider mount root cannot read at
    #     all - so `sudo cp` fails from the other side.
    # The redirect is opened by THIS shell as you, and tee writes as root.
    sudo tee "${DARWIN_DIR}/${f}" < "${SRC_DIR}/${f}" >/dev/null \
      || die "could not write ${DARWIN_DIR}/${f}"
    ok "installed ${DARWIN_DIR}/${f}"
  fi
  # Email and cloud round-trips add CR and strip the executable bit.
  sudo perl -pi -e 's/\r\n/\n/' "${DARWIN_DIR}/${f}"
  sudo chown root:wheel "${DARWIN_DIR}/${f}"
  case "$f" in
    *.sh) sudo chmod 755 "${DARWIN_DIR}/${f}" ;;
    *)    sudo chmod 644 "${DARWIN_DIR}/${f}" ;;
  esac
done

# Prove the copy landed, rather than assuming it. A stale install_arr.sh in
# /etc/nix-darwin is invisible until the weekly updater runs the wrong script.
for f in "${NEEDED[@]}" install_arr.sh; do
  [ -f "${DARWIN_DIR}/${f}" ] || die "${DARWIN_DIR}/${f} is missing after the copy."
done
if [ -x "${DARWIN_DIR}/install_arr.sh" ]; then
  ok "install_arr.sh $(grep -m1 '^SCRIPT_VERSION=' "${DARWIN_DIR}/install_arr.sh" | cut -d'"' -f2)"
fi

###############################################################################
## §5 First switch
###############################################################################

say "nix-darwin"

FLAKE_REF="${DARWIN_DIR}#${HOSTNAME_LOCAL}"

if command -v darwin-rebuild >/dev/null 2>&1; then
  skip "darwin-rebuild already present - using it directly"
  sudo env NIX_SSL_CERT_FILE="$CERT" darwin-rebuild switch --flake "$FLAKE_REF"
else
  # darwin-rebuild does not exist before the first switch, which is the whole
  # chicken-and-egg. `nix run` supplies it for exactly one invocation.
  # Absolute path to nix: root's PATH does not include the Nix profile.
  say "Bootstrapping via 'nix run' (first switch)"
  sudo env NIX_SSL_CERT_FILE="$CERT" "$NIX_BIN" run nix-darwin/master#darwin-rebuild \
    --extra-experimental-features "$EXTRA_FEATURES" \
    --option ssl-cert-file "$CERT" \
    -- switch --flake "$FLAKE_REF"
fi
ok "system switched"

###############################################################################
## §6 Give Terminal.app its shell integration back
###############################################################################

say "Terminal integration"

# nix-darwin's generated /etc/zshrc does not source /etc/zshrc_Apple_Terminal,
# so Terminal loses session restore and working-directory tracking. The
# generated file does source /etc/zshrc.local, which is the supported seam.
if [ -e /etc/zshrc.local ]; then
  skip "/etc/zshrc.local already exists"
else
  sudo tee /etc/zshrc.local >/dev/null <<'EOF'
# Restore Terminal.app session and working-directory integration, which
# nix-darwin's generated /etc/zshrc does not source.
if [ "$TERM_PROGRAM" = "Apple_Terminal" ] && [ -z "${INSIDE_EMACS:-}" ]; then
  [ -r /etc/zshrc_Apple_Terminal ] && . /etc/zshrc_Apple_Terminal
fi
EOF
  ok "wrote /etc/zshrc.local"
fi

###############################################################################

say "Service account and Jellyfin"

# Carry straight on into setup.sh rather than telling you to run it. It is the
# only remaining step that needs input - the NAS password - and stopping here
# just invites forgetting it.
if [ ! -x "${DARWIN_DIR}/setup.sh" ]; then
  warn "${DARWIN_DIR}/setup.sh not found; skipping."
  warn "Copy it there and run: sudo ${DARWIN_DIR}/setup.sh"
else
  sudo "${DARWIN_DIR}/setup.sh"
fi

say "Caddy and NetBird"

# Interactive (IONOS API key, NetBird setup key), so it runs BEFORE the slow
# *Arr download: every prompt happens up front and the long step is unattended.
if [ -x "${DARWIN_DIR}/activate_services.sh" ] && [ -f "${DARWIN_DIR}/Caddyfile" ]; then
  sudo "${DARWIN_DIR}/activate_services.sh" \
    || warn "activate_services.sh reported problems - see above.
       Re-run: sudo ${DARWIN_DIR}/activate_services.sh"
else
  skip "activate_services.sh or Caddyfile not present - skipping Caddy/NetBird"
fi

say "The *Arr stack"

# Downloads four app archives and a Homebrew formula, so it is the slow step.
# Skipped silently if the script is not present, since Jellyfin alone is a
# perfectly valid installation.
if [ -x "${DARWIN_DIR}/install_arr.sh" ]; then
  # Self-test BEFORE the install. It needs no root and downloads nothing: it
  # checks the JSON parsing, the checksum machinery, the publisher-host
  # allowlist and that all four update APIs still answer in the shape expected.
  # If any of that has rotted, the install below would fail slowly and
  # confusingly instead of quickly and clearly.
  say "*Arr self-test"
  if "${DARWIN_DIR}/install_arr.sh" --selftest; then
    ok "self-test passed"
  else
    warn "install_arr.sh --selftest FAILED. Continuing anyway, but expect the"
    warn "install below to fail too - read the FAIL lines above first."
  fi

  say "Installing the *Arr apps (downloads ~300MB; the slow step)"
  sudo "${DARWIN_DIR}/install_arr.sh" || warn "install_arr.sh reported problems - see above"
  # The agents for the newly installed apps only exist after another switch.
  say "Re-applying the configuration so the new agents are installed"
  sudo env NIX_SSL_CERT_FILE="$CERT" darwin-rebuild switch --flake "$FLAKE_REF" \
    || sudo env NIX_SSL_CERT_FILE="$CERT" "$NIX_BIN" run nix-darwin/master#darwin-rebuild \
         --extra-experimental-features "$EXTRA_FEATURES" --option ssl-cert-file "$CERT" \
         -- switch --flake "$FLAKE_REF"

  # Nothing starts until the mount agent has run and found the share, and it is
  # on a 60-second timer. Checking immediately would report every app as down
  # and be worth nothing, so wait one full cycle first.
  say "Waiting 75s for the mount agent to start the apps, then checking"
  sleep 75
  sudo "${DARWIN_DIR}/install_arr.sh" --status \
    || warn "--status reported problems. If the NAS share is not mounted, the
       apps being stopped is CORRECT and everything else above should be green.
       Re-run: sudo ${DARWIN_DIR}/install_arr.sh --status"
else
  skip "install_arr.sh not present - Jellyfin only"
fi

###############################################################################

cat <<EOF

$(printf '\033[1;32m')Bootstrap finished.$(printf '\033[0m')

  config     ${DARWIN_DIR}
  flake ref  ${FLAKE_REF}
  rebuild    sudo darwin-rebuild switch --flake ${FLAKE_REF}

Everything that can be automated is done. What is left needs you:

  1. Grant Full Disk Access to /Applications/Jellyfin.app, from THIS account.
     Details in setup.sh's output above. A reinstalled app is a new bundle -
     check the existing entry points at it rather than assuming.

  2. Reboot, and validate:

         sudo shutdown -r now

     The Mac auto-logs into the service account. Switch to your own account
     with Fast User Switching - do NOT log the service account out - then:

         sudo ${DARWIN_DIR}/install_arr.sh --status
         ls -l /usr/local/services/run/nas.mounted
         curl -sI http://localhost:8096 | head -1

     --status covers the rest: every agent loaded, every port listening under
     the service account, every app answering HTTP, every bundle verifying
     against its signature, and whether the weekly updater is armed.

         jellyfin  http://localhost:8096      sonarr    http://localhost:8989
         radarr    http://localhost:7878      lidarr    http://localhost:8686
         prowlarr  http://localhost:9696      bazarr    http://localhost:6767

  3. In each *Arr: Settings > General > Updates, turn "Automatic" OFF. Their
     own updaters cannot work here - the bundles are root:wheel and the apps
     run as svc - and the weekly de.brennbach.arr-update daemon does the job.

Open a new terminal for darwin-rebuild to be on PATH; it arrives via the
freshly generated /etc/zshrc, which this shell never read.

Kept as your restore path, do not delete:
    /etc/bashrc.before-nix-darwin  /etc/zshrc.before-nix-darwin
    /etc/bashrc.backup-before-nix  /etc/zshrc.backup-before-nix

EOF
