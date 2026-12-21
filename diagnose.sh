#!/bin/bash
#
# diagnose.sh - read-only. Collects everything needed to explain why the
# LaunchAgents do or do not come up at login, and writes it to a file you can
# paste in full.
#
#   sudo /etc/nix-darwin/diagnose.sh
#
# Nothing here changes system state. Secrets are never printed - credential
# files are reported by existence and mode only.

set -uo pipefail
export PATH="${PATH:+$PATH:}/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

SCRIPT_VERSION="2026-10-01.01"

###############################################################################
## Inventory - MUST match services.nix §0
###############################################################################

SVC_USER="svc"
SVC_UID="470"
SVC_HOME="/Users/svc"
ROOT="/usr/local/services"
LIBEXEC="/usr/local/libexec/brennbach"
STATE="${LIBEXEC}/arr_versions"        # MUST match install_arr.sh §0
LOCK="${LIBEXEC}/arr-update.lock"
MOUNT_PT="${ROOT}/mnt/nas"
LOG_DIR="${ROOT}/log"
SENTINEL="${ROOT}/run/nas.mounted"
AGENTS=("de.brennbach.nas-mount" "de.brennbach.jellyfin" "de.brennbach.seerr" "de.brennbach.sonarr" "de.brennbach.radarr" "de.brennbach.lidarr" "de.brennbach.prowlarr" "de.brennbach.bazarr" "de.brennbach.recyclarr")
JELLYFIN_APP="/Applications/Jellyfin.app"

OUT="/tmp/jellyfin-diag-$(date +%Y%m%d-%H%M%S).txt"

###############################################################################

sec() { printf '\n\n========== %s ==========\n' "$*"; }
cmd() { printf '\n$ %s\n' "$1"; eval "$1" 2>&1 | sed 's/^/  /'; }
note(){ printf '\n  NOTE: %s\n' "$*"; }

# Only the MOST RECENT run out of a marker-delimited log. launchd appends to
# these for ever, so a plain `tail` spans several runs - and when those runs
# were different script versions it reads like one run repeating itself.
# install_arr.sh writes a "===== ... started ..." line to both its streams.
lastrun() {
  [ -f "$1" ] || { printf '(no such file: %s)\n' "$1"; return 0; }
  awk '/^===== install_arr\.sh .* started/ {b=""} {b = b $0 "\n"} END {printf "%s", b}' "$1"
}

exec > >(tee "$OUT") 2>&1

printf 'diagnose.sh %s   %s\n' "$SCRIPT_VERSION" "$(date)"
printf 'writing to %s\n' "$OUT"

[ "$(id -u)" -eq 0 ] || { echo "Run with sudo - most of this needs root."; exit 1; }

###############################################################################
sec "1. System"
cmd 'sw_vers'
cmd 'scutil --get LocalHostName'
cmd 'uptime'
cmd 'fdesetup status'

###############################################################################
sec "2. nix-darwin state"
cmd 'ls -l /run/current-system'
cmd 'darwin-rebuild --list-generations 2>/dev/null | tail -5'
cmd 'cat /etc/nix/nix.conf 2>/dev/null | grep -vE "^\s*#" | grep -v "^$"'

###############################################################################
sec "3. Service account"
cmd "id ${SVC_USER}"
cmd "dscl . -read /Users/${SVC_USER} NFSHomeDirectory UniqueID PrimaryGroupID UserShell IsHidden 2>&1"
cmd 'defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>&1'
cmd 'defaults read /Library/Preferences/com.apple.loginwindow Hide500Users 2>&1'
cmd 'ls -l /etc/kcpassword'
note "kcpassword content is deliberately not printed."

###############################################################################
sec "4. Sessions - is svc's GUI session actually alive?"
cmd 'who'
cmd "ps -U ${SVC_USER} -o pid,ppid,user,start,command 2>&1 | head -40"
printf '\n$ launchctl print gui/%s   (existence test)\n' "$SVC_UID"
if launchctl print "gui/${SVC_UID}" >/dev/null 2>&1; then
  printf '  DOMAIN EXISTS\n'
  DOMAIN_OK=1
else
  printf '  DOMAIN MISSING - no GUI session for uid %s.\n' "$SVC_UID"
  printf '  Nothing can be loaded into it. This alone explains everything below.\n'
  DOMAIN_OK=0
fi

if [ "$DOMAIN_OK" -eq 1 ]; then
  # The full service list, NOT grepped - a grep cannot tell "absent" from
  # "the print itself failed", which is how the last round got ambiguous.
  cmd "launchctl print gui/${SVC_UID} | sed -n '/services = {/,/^\t}/p' | head -60"
fi

###############################################################################
sec "5. Agent plists on disk"
cmd "ls -la@ ${SVC_HOME}/Library/LaunchAgents/ 2>&1"
cmd "ls -ld ${SVC_HOME} ${SVC_HOME}/Library ${SVC_HOME}/Library/LaunchAgents"
note "launchd ignores plists that are group- or world-writable, or not owned by the user."
for label in "${AGENTS[@]}"; do
  p="${SVC_HOME}/Library/LaunchAgents/${label}.plist"
  sec "5.x $label"
  cmd "ls -l '$p' 2>&1"
  cmd "plutil -lint '$p' 2>&1"
  cmd "plutil -p '$p' 2>&1"
done
cmd 'ls -la /Library/LaunchAgents/ 2>&1'
cmd 'ls -la /Library/LaunchDaemons/ 2>&1 | grep -iE "brennbach|jellyfin|nixos"'

###############################################################################
sec "6. Per-agent launchd state"
for label in "${AGENTS[@]}"; do
  printf '\n----- %s -----\n' "$label"
  if [ "$DOMAIN_OK" -eq 1 ] && launchctl print "gui/${SVC_UID}/${label}" >/dev/null 2>&1; then
    printf '  LOADED\n'
    cmd "launchctl print gui/${SVC_UID}/${label} | grep -E 'state|pid|last exit|program|runs|path|event' | head -25"
  else
    printf '  NOT LOADED in gui/%s\n' "$SVC_UID"
  fi
done
cmd "launchctl print-disabled gui/${SVC_UID} 2>&1 | grep -i brennbach || echo 'no brennbach entries in the disabled list'"
cmd 'sfltool dumpbtm 2>/dev/null | grep -i -B3 -A10 brennbach || echo "no Background Task Management entry for brennbach"'

###############################################################################
sec "6b. The session-bootstrap LaunchDaemon"
cmd "ls -l /Library/LaunchDaemons/de.brennbach.session-bootstrap.plist 2>&1"
cmd "plutil -p /Library/LaunchDaemons/de.brennbach.session-bootstrap.plist 2>&1"
cmd "ls -l /usr/local/libexec/brennbach/ 2>&1"
cmd "launchctl print system/de.brennbach.session-bootstrap 2>&1 | grep -E 'state|pid|last exit|program|runs|path' | head -20"
cmd "ls -l ${LOG_DIR}/session-bootstrap.err.log ${LOG_DIR}/session-bootstrap.out.log 2>&1"
cmd "tail -20 ${LOG_DIR}/session-bootstrap.err.log 2>&1"
cmd "log show --last 30m --predicate 'process == \"launchd\"' 2>/dev/null | grep -i session-bootstrap | head -20 || echo 'launchd said nothing about session-bootstrap'"
note "A daemon whose program lives under /nix can be asked to spawn before the /nix volume is mounted."

###############################################################################
sec "6c. The weekly *Arr update daemon"
note "This is the whole of the automatic-update machinery. If it is not loaded, nothing updates - and there is no other symptom until an app is a year out of date."
cmd "ls -l /Library/LaunchDaemons/de.brennbach.arr-update.plist 2>&1"
cmd "plutil -p /Library/LaunchDaemons/de.brennbach.arr-update.plist 2>&1"
cmd "launchctl print system/de.brennbach.arr-update 2>&1 | head -40"
cmd "ls -l ${LIBEXEC}/install_arr.sh 2>&1"
cmd "grep -m1 '^SCRIPT_VERSION=' ${LIBEXEC}/install_arr.sh 2>&1"
cmd "grep -m1 '^SCRIPT_VERSION=' /etc/nix-darwin/install_arr.sh 2>&1"
note "Those two versions must match. The daemon runs the libexec copy, which is only refreshed by darwin-rebuild switch."
cmd "ls -l ${STATE} 2>&1"
cmd "cat ${STATE} 2>&1"
cmd "ls -ld ${LOCK} 2>&1"
cmd "cat ${LOCK}/owner 2>/dev/null || echo 'no lock held'"
note "A lock older than two hours is stale; the mount agent ignores it and the next update run breaks it."
cmd "ls -l ${LOG_DIR}/arr-update.out.log ${LOG_DIR}/arr-update.err.log 2>&1"
note "Only the LAST run of each log is shown below - these files hold months of history and mixing two runs together is misleading."
cmd "lastrun ${LOG_DIR}/arr-update.out.log"
cmd "lastrun ${LOG_DIR}/arr-update.err.log"
cmd "grep -c '^===== install_arr.sh .* started' ${LOG_DIR}/arr-update.out.log 2>/dev/null | sed 's/^/runs recorded in the out log: /'"
cmd "ls -l /etc/newsyslog.d/de.brennbach.conf 2>&1"
cmd "cat /etc/newsyslog.d/de.brennbach.conf 2>&1"
cmd "newsyslog -nvv -f /etc/newsyslog.d/de.brennbach.conf 2>&1 | head -30"
note "newsyslog -n is a dry run: it prints what it WOULD rotate and why, without touching anything."
cmd 'pmset -g sched 2>&1'
cmd 'pmset -g custom 2>&1 | grep -iE "sleep|womp|autorestart" | head -12'
note "StartCalendarInterval fires on wake if the Mac was asleep, but a run is missed outright if it was powered off."

###############################################################################
sec "6d. Access control: packet filter, matcher sync, power"
note "pf-lockdown must show a block rule for 80/443 on the physical ports. caddy-sync should log 'Sync complete.' or nothing; repeated errors mean the matchers are frozen at their last good state."
cmd "pfctl -s info 2>&1 | head -3"
cmd "pfctl -sr 2>&1 | grep -E 'block drop in quick on' || echo 'NO lockdown rule is loaded'"
cmd "ls -l /etc/pf.brennbach.conf 2>&1"
cmd "ifconfig utun100 2>&1 | head -3"
for d in pf-lockdown caddy-sync; do
  cmd "ls -l /Library/LaunchDaemons/de.brennbach.${d}.plist 2>&1"
  cmd "launchctl print system/de.brennbach.${d} 2>&1 | grep -E 'state|last exit|runs|run interval' | head -8"
  cmd "tail -8 ${LOG_DIR}/${d}.out.log 2>&1"
  cmd "tail -8 ${LOG_DIR}/${d}.err.log 2>&1"
done
cmd "ls -l ${ROOT}/caddy/netbird.token ${ROOT}/caddy/services.json ${ROOT}/caddy/matchers.caddy 2>&1"
note "The token itself is never printed."
cmd "cat ${ROOT}/caddy/matchers.caddy 2>&1"
cmd "sed -n '/BEGIN brennbach-caddy/,/END brennbach-caddy/p' /etc/hosts"
cmd "${ROOT}/caddy/caddy list-modules 2>/dev/null | grep -E '^(dns\.providers\.ionos|http\.handlers\.rate_limit)$' || echo 'Caddy binary is missing ionos or rate_limit'"
cmd "pmset -g custom 2>&1 | grep -iE ' sleep|autorestart|womp'"
note "Expect: sleep 0 on both AC and battery, autorestart 1."

###############################################################################
sec "7. The mount - and WHO made it"
cmd 'mount'
note "The 'mounted by <user>' field says whether an agent did it or a human did."
cmd "ls -ld ${MOUNT_PT} 2>&1"
cmd "ls -l ${SENTINEL} 2>&1"
cmd "sudo -u ${SVC_USER} ls '${MOUNT_PT}' 2>&1 | head -20"
cmd 'pgrep -fl mount_smbfs || echo "no mount_smbfs process running"'
cmd "ls -l ${SVC_HOME}/Library/Preferences/nsmb.conf 2>&1"
cmd "grep -c . ${SVC_HOME}/Library/Preferences/nsmb.conf 2>/dev/null | sed 's/^/nsmb.conf non-empty lines: /'"
cmd "ls -l ${ROOT}/.nas_credentials 2>&1"
note "Credential file contents are deliberately not printed."

###############################################################################
sec "8. Jellyfin application and port"
cmd "ls -l ${JELLYFIN_APP}/Contents/MacOS/jellyfin ${JELLYFIN_APP}/Contents/MacOS/ffmpeg 2>&1"
cmd "ls -d ${JELLYFIN_APP}/Contents/Resources/jellyfin-web 2>&1"
cmd 'lsof -nP -iTCP:8096 -sTCP:LISTEN 2>&1 || echo "nothing listening on 8096"'
cmd 'pgrep -fl jellyfin || echo "no jellyfin process"'
cmd "ls -la ${ROOT} ${ROOT}/run ${LOG_DIR} 2>&1"

###############################################################################
sec "8b. The *Arr stack"
note "The four .NET apps MUST be ad-hoc signed or they will not launch at all."
for b in Sonarr Radarr Lidarr Prowlarr; do
  printf '\n----- %s -----\n' "$b"
  cmd "ls -l '/Applications/${b}.app/Contents/MacOS/${b}' 2>&1"
  cmd "codesign -dv '/Applications/${b}.app' 2>&1 | head -3"
  # -dv only says a signature exists. --verify --deep --strict says the sealed
  # contents still hash to what was signed, i.e. nothing has modified the
  # bundle since install_arr.sh last touched it.
  cmd "codesign --verify --deep --strict --verbose=2 '/Applications/${b}.app' 2>&1 | head -6"
  cmd "xattr -l '/Applications/${b}.app' 2>&1 | head -3"
  cmd "ls -ld '/Applications/${b}.app' 2>&1"
done
cmd 'ls -l /opt/homebrew/opt/bazarr/bin/bazarr /usr/local/opt/bazarr/bin/bazarr /opt/homebrew/bin/recyclarr /usr/local/bin/recyclarr 2>&1'
cmd 'lsof -nP -iTCP:8989 -iTCP:7878 -iTCP:8686 -iTCP:9696 -iTCP:6767 -sTCP:LISTEN 2>&1 || echo "no *Arr ports listening"'
cmd "ls -ld ${ROOT}/sonarr ${ROOT}/radarr ${ROOT}/lidarr ${ROOT}/prowlarr ${ROOT}/bazarr ${ROOT}/recyclarr 2>&1"

###############################################################################
sec "9. Logs"
for f in nas-mount.err.log nas-mount.out.log jellyfin.err.log jellyfin.out.log \
         sonarr.err.log radarr.err.log lidarr.err.log prowlarr.err.log bazarr.err.log seerr.err.log seerr.out.log\
         recyclarr.err.log recyclarr.out.log; do
  printf '\n----- %s -----\n' "$f"
  if [ -f "${LOG_DIR}/${f}" ]; then
    printf '  modified: %s   size: %s\n' \
      "$(stat -f '%Sm' "${LOG_DIR}/${f}" 2>/dev/null)" \
      "$(stat -f '%z' "${LOG_DIR}/${f}" 2>/dev/null)"
    tail -30 "${LOG_DIR}/${f}" 2>&1 | sed 's/^/  /'
  else
    printf '  (does not exist)\n'
  fi
done
cmd "ls -lt ${ROOT}/jellyfin/log/ 2>&1 | head -5"
cmd "grep -i -m3 videotoolbox ${ROOT}/jellyfin/log/*.log 2>/dev/null || echo 'no videotoolbox mention in the jellyfin logs'"

###############################################################################
sec "10. What the system log says about the agents at boot"
cmd "log show --last 30m --predicate 'process == \"launchd\"' 2>/dev/null | grep -i brennbach | head -30 || echo 'nothing from launchd about brennbach in the last 30m'"

###############################################################################
sec "DONE"
printf '\nFull output saved to: %s\n' "$OUT"
printf 'Paste that file. It contains no passwords.\n\n'
