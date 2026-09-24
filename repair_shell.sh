#!/bin/bash
#
# repair_shell.sh - puts /etc back into a state where zsh can start properly.
#
# Symptoms this fixes:
#   * the prompt no longer shows the working directory
#   * "command not found: compdef" from something your ~/.zshrc sources
#   * /usr/sbin and /sbin missing from PATH in login shells
#   * a reboot changes none of it
#
# Cause, in order of how often it actually happens:
#
#   1. bootstrap_nix.sh §3 moves /etc/zshrc to /etc/zshrc.before-nix-darwin so
#      that nix-darwin can activate, and nix-darwin writes the replacement
#      during the first switch. If the switch FAILS - error 77 being the
#      classic - the move is never undone and no replacement is ever written,
#      so /etc/zshrc is simply ABSENT. Both backups are still there, untouched.
#      (bootstrap_nix.sh 2026-09-05.21 puts them back on failure; this script
#      is for machines already left in that state.)
#   2. nix-darwin writes these as SYMLINKS to /etc/static/<name>, which points
#      into /nix/store. Remove /etc/static - teardown.sh does - without
#      restoring a backup over the top, and they dangle.
#
# Either way zsh SKIPS a missing or unreadable /etc/zshrc in SILENCE. No error,
# no PS1, no compinit. Nothing announces it, and a reboot cannot help, because
# the problem is a file that is not there.
#
#   sudo ./repair_shell.sh
#
# Safe to run at any time. If nix-darwin is currently installed and healthy,
# its symlinks resolve and this script touches nothing.
#
# It does NOT touch ~/.zshrc, ~/.zprofile or any other file in your home
# directory.

set -euo pipefail

export PATH="${PATH:+$PATH:}/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

SCRIPT_VERSION="2026-09-05.02"
echo "--- $(basename "$0") $SCRIPT_VERSION ---" >&2

say()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
skip() { printf '\033[0;90m   -\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Run with sudo."
[ "$(uname -s)" = "Darwin" ] || die "macOS only."

###############################################################################

say "Inspecting /etc"

# Every file nix-darwin takes over. /etc/zprofile matters more than it looks:
# it is where path_helper runs, so a dangling one costs you /usr/sbin and /sbin
# in every login shell.
ETC_FILES=(/etc/zshrc /etc/zshenv /etc/zprofile /etc/bashrc /etc/bash.bashrc /etc/profile)

for f in "${ETC_FILES[@]}"; do
  if [ -L "$f" ] && [ ! -e "$f" ]; then
    printf '  %-20s DANGLING SYMLINK -> %s\n' "$f" "$(readlink "$f")"
  elif [ -L "$f" ]; then
    printf '  %-20s symlink -> %s (resolves)\n' "$f" "$(readlink "$f")"
  elif [ -f "$f" ]; then
    printf '  %-20s regular file\n' "$f"
  else
    printf '  %-20s absent\n' "$f"
  fi
done

###############################################################################

say "Restoring"

REPAIRED=0

for f in "${ETC_FILES[@]}"; do
  # Nothing to do for a readable regular file, or a symlink that still
  # resolves - that is a healthy nix-darwin install.
  if [ -f "$f" ] && [ -r "$f" ]; then
    skip "$f is fine"
    continue
  fi

  # -L true and -e false: a symlink whose target is gone. Apple ships these as
  # regular files, so a symlink here is always nix-darwin's.
  if [ -L "$f" ] && [ ! -e "$f" ]; then
    rm -f "$f"
    warn "removed dangling symlink $f"
    REPAIRED=1
  fi

  # Two generations of backup can exist:
  #   .backup-before-nix  - Apple's original, saved by the Nix installer
  #   .before-nix-darwin  - Apple's original + Nix's block, saved by nix-darwin
  # Prefer the pristine one.
  if [ -f "${f}.backup-before-nix" ]; then
    cp -p "${f}.backup-before-nix" "$f"
    ok "restored $f from ${f}.backup-before-nix (pristine)"
    REPAIRED=1
  elif [ -f "${f}.before-nix-darwin" ]; then
    cp -p "${f}.before-nix-darwin" "$f"
    ok "restored $f from ${f}.before-nix-darwin (pre-nix-darwin)"
    REPAIRED=1
  fi
done

###############################################################################

say "Backstops"

# Copied, not moved, above - so a second run of this script still has a backup
# to work from, and a later teardown.sh still finds one.

# /etc/zprofile is three lines and completely standard. Regenerating it is
# safe; without it, login shells lose /usr/sbin and /sbin.
if [ ! -f /etc/zprofile ]; then
  cat > /etc/zprofile <<'ZPROFILE_EOF'
# system-wide environment settings for zsh(1)
if [ -x /usr/libexec/path_helper ]; then
	eval `/usr/libexec/path_helper -s`
fi
ZPROFILE_EOF
  chown root:wheel /etc/zprofile
  chmod 644 /etc/zprofile
  ok "wrote /etc/zprofile (path_helper; this one is standard and complete)"
  REPAIRED=1
fi

# /etc/zshrc is the one you actually notice. This replacement is NOT Apple's
# original - there is no pristine copy left on the machine to recover from -
# but it covers what Apple's provides that you would miss.
if [ ! -f /etc/zshrc ]; then
  cat > /etc/zshrc <<'ZSHRC_EOF'
# Minimal /etc/zshrc written by repair_shell.sh.
#
# This is NOT Apple's original. It was written because neither
# /etc/zshrc.backup-before-nix nor /etc/zshrc.before-nix-darwin existed to
# restore from, and no /etc/zshrc at all costs you the prompt and completion.
# To get the real thing back, copy /etc/zshrc from another Mac on the same
# macOS version.

if [[ "$(locale LC_CTYPE)" == "UTF-8" ]]; then
	setopt COMBINING_CHARS
fi

# zsh's `log` builtin shadows /usr/bin/log.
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

# Session restore and working-directory tracking. Shipped by macOS and never
# touched by Nix, so it should still be present.
if [ "$TERM_PROGRAM" = "Apple_Terminal" ] && [ -z "${INSIDE_EMACS:-}" ]; then
  [ -r /etc/zshrc_Apple_Terminal ] && . /etc/zshrc_Apple_Terminal
fi
ZSHRC_EOF
  chown root:wheel /etc/zshrc
  chmod 644 /etc/zshrc
  warn "no /etc/zshrc backup existed; wrote a minimal replacement."
  warn "It is not Apple's original - see the comment at the top of the file."
  REPAIRED=1
fi

[ "$REPAIRED" -eq 1 ] || skip "nothing needed repairing"

###############################################################################

say "Verifying"

FAIL=0
for f in /etc/zshrc /etc/zprofile; do
  if [ -f "$f" ] && [ -r "$f" ]; then
    ok "$f is a readable regular file"
  else
    warn "$f is still not a readable regular file"
    FAIL=1
  fi
done

# Prove zsh can actually start, rather than assuming. -i so the interactive
# startup files run, -c so it exits immediately.
#
# This script runs under sudo, so a bare `zsh -i` here would start ROOT's
# shell and read /var/root/.zshrc - reporting on a shell you never use. And
# `sudo -u you` alone is not enough either: it keeps the CALLER's $HOME, so
# HOME has to be set explicitly. Both halves of that are build log bug #5.
RUN_AS="${SUDO_USER:-}"
RUN_HOME=""
if [ -n "$RUN_AS" ]; then
  RUN_HOME="$(dscl . -read "/Users/${RUN_AS}" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
fi

zsh_probe() {
  if [ -n "$RUN_AS" ] && [ -n "$RUN_HOME" ]; then
    sudo -u "$RUN_AS" env HOME="$RUN_HOME" zsh -i -c "$1" 2>/dev/null || true
  else
    zsh -i -c "$1" 2>/dev/null || true
  fi
}

if [ -n "$RUN_AS" ] && [ -n "$RUN_HOME" ]; then
  ok "probing as ${RUN_AS} (HOME=${RUN_HOME})"
else
  warn "\$SUDO_USER is unset, so the checks below describe ROOT's shell, not"
  warn "yours. Run this as 'sudo ./repair_shell.sh' from your own account."
fi

if [ -n "$(zsh_probe 'whence -w compdef')" ]; then
  ok "compdef is defined in a fresh interactive zsh"
else
  warn "compdef is still missing in a fresh interactive zsh."
  if [ -f /etc/zshrc ] && ! grep -q 'compinit' /etc/zshrc; then
    warn "and /etc/zshrc does not call compinit. Apple's stock file never did;"
    warn "nix-darwin's generated one does, so ~/.zshrc may have been relying on"
    warn "nix-darwin for it without either of us noticing. The fix belongs in"
    warn "your ~/.zshrc, ABOVE the first line that sources a completion script:"
    warn "    autoload -Uz compinit && compinit"
  fi
  FAIL=1
fi

PROMPT_TEST="$(zsh_probe 'print -r -- $PS1')"
if [ -n "$PROMPT_TEST" ]; then
  ok "PS1 in a fresh interactive zsh: ${PROMPT_TEST}"
else
  warn "PS1 is empty in a fresh interactive zsh - the prompt will show nothing."
  FAIL=1
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32mShell repaired.\033[0m Open a NEW terminal window - this one\n'
  printf 'already read the broken files and will not pick up the change.\n'
else
  printf '\033[1;33mSome checks still fail.\033[0m See the warnings above.\n'
fi
echo
