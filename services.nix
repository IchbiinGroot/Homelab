# nix-darwin module: hidden auto-login service account + Jellyfin.
#
# This file owns everything that can be expressed declaratively.
# Four things it deliberately does NOT own (macOS makes them impossible):
#   1. the service account's password        -> setup.sh
#   2. /etc/kcpassword (auto-login secret)   -> setup.sh
#   3. the NAS password in nsmb.conf         -> setup.sh
#   4. the Full Disk Access TCC grant        -> manual, one click, see setup.sh output
#
# Order of operations:  darwin-rebuild switch   THEN   sudo ./setup.sh
{ config, pkgs, lib, ... }:

let
  ##########################################################################
  ## §0 Inventory - the only block you should need to edit
  ##########################################################################

  adminUser = "user";   # your real, everyday login

  svc = {
    name = "svc";
    uid  = 470;          # < 500 => hidden from the login window. Must be free:
    gid  = 470;          #   dscl . -list /Users UniqueID | sort -k2 -n
    home = "/Users/svc"; # a real home is required for a GUI session
    description = "Background Services";
  };

  root     = "/usr/local/services";
  mountPt  = "${root}/mnt/nas";           # deliberately OUTSIDE the data root
  sentinel = "${root}/run/nas.mounted";   # LOCAL marker; launchd never stats the NAS
  logDir   = "${root}/log";

  # Boot-critical executables are copied OUT of the Nix store at activation.
  # /nix is a separate APFS volume mounted by another LaunchDaemon
  # (org.nixos.darwin-store), and launchd has no dependency ordering: a daemon
  # whose program lives under /nix can be asked to spawn before /nix exists.
  # This directory is root:wheel all the way down, which launchd also requires
  # for a LaunchDaemon executable.
  libexec  = "/usr/local/libexec/brennbach";
  credFile = "${root}/.nas_credentials";  # 0600, svc-owned, written by setup.sh

  # install_arr.sh holds this while it is replacing app bundles. It lives under
  # ${libexec} - root:wheel - on purpose: the service account must not be able
  # to create one and so switch off its own supervision. Must match LOCK in
  # install_arr.sh §0.
  arrLock  = "${libexec}/arr-update.lock";

  nas = {
    host  = "192.168.0.37";
    share = "mediathek";
    user  = "mediathekUser";
    # Probe path relative to the mount point. Its presence is what proves the
    # mount is real rather than an empty directory. Pick something that always
    # exists on the share.
    probe = "torrenting";
  };

  jellyfin = {
    dir = "${root}/jellyfin";
    # The official macOS app bundle. Kept out of Nix on purpose - see the
    # feasibility notes in home_jellyfin_macos.md. Swap for
    # "${pkgs.jellyfin}/bin/jellyfin" only after `nix build nixpkgs#jellyfin`
    # succeeds on this machine AND VideoToolbox transcoding is re-verified.
    bin    = "/Applications/Jellyfin.app/Contents/MacOS/jellyfin";
    web    = "/Applications/Jellyfin.app/Contents/Resources/jellyfin-web";
    ffmpeg = "/Applications/Jellyfin.app/Contents/MacOS/ffmpeg";
  };

  seerr = {
    dir = "${root}/seerr";
    port = 5055;
  };

  caddy = {
    dir = "${root}/caddy";
    bin = "${root}/caddy/caddy"; # Compiled imperatively by deploy_homelab.sh
  };

  ##########################################################################
  ## §0b The *Arr stack
  ##########################################################################
  #
  # Homebrew is NOT an option for the four .NET apps: the sonarr, radarr,
  # lidarr and prowlarr casks are all DISABLED, because Homebrew will not ship
  # a cask that has to work around macOS security. They are installed from the
  # official app archives by install_arr.sh, which also ad-hoc signs them -
  # without that they will not launch, and their own updater breaks too.
  #
  # Bazarr is the exception: a Homebrew formula, because it is Python rather
  # than a signed .app.
  #
  # Adding a sixth app is one entry here plus one line in install_arr.sh.
  #
  # `-nobrowser` is documented for Sonarr and Radarr. Lidarr and Prowlarr share
  # the codebase so it should hold, but that is inference, not verification -
  # IF ONE OF THOSE TWO FAILS TO START, DROP THE FLAG HERE FIRST. Its only job
  # is to stop the app opening Safari inside the service session on every
  # launch, so losing it costs nothing but noise.
  arrApps = [
    { name = "sonarr";   port = 8989;
      exec = "/Applications/Sonarr.app/Contents/MacOS/Sonarr";
      args = [ "-nobrowser" "-data=${root}/sonarr" ]; }
    { name = "radarr";   port = 7878;
      exec = "/Applications/Radarr.app/Contents/MacOS/Radarr";
      args = [ "-nobrowser" "-data=${root}/radarr" ]; }
    { name = "lidarr";   port = 8686;
      exec = "/Applications/Lidarr.app/Contents/MacOS/Lidarr";
      args = [ "-nobrowser" "-data=${root}/lidarr" ]; }
    { name = "prowlarr"; port = 9696;
      exec = "/Applications/Prowlarr.app/Contents/MacOS/Prowlarr";
      args = [ "-nobrowser" "-data=${root}/prowlarr" ]; }
    # Homebrew on Apple Silicon; the path is /usr/local on Intel.
    { name = "bazarr";   port = 6767;
      exec = "/opt/homebrew/opt/bazarr/bin/bazarr";
      args = [ "--no-update" "--config" "${root}/bazarr" ]; }
  ];

  # Everything that needs the NAS mounted before it starts. The mount agent
  # supervises this list; the bootstrap daemon loads it.
  mediaLabels = [ "de.brennbach.jellyfin" "de.brennbach.seerr" ]
    ++ (map (a: "de.brennbach.${a.name}") arrApps);
  mediaLabelsSh = lib.concatStringsSep " " mediaLabels;

  ##########################################################################
  ## §1 Mount helper
  ##########################################################################

  # Absolute system paths only: this runs at login, before any nix profile is
  # on PATH. No secret is ever written into the Nix store, which is
  # world-readable.
  #
  # Two attempts, in order of decreasing hygiene:
  #   1. -N alone, which is documented to read the password from
  #      ~/Library/Preferences/nsmb.conf. Nothing sensitive reaches argv.
  #      In practice this is unreliable on current macOS.
  #   2. the credentials file, injected into the URL. mount_smbfs cannot take
  #      a password on stdin, so it has to go in argv, where `ps` can see it
  #      for the second or so the mount takes. Accepted deliberately: the file
  #      itself is 0600, and this box has exactly one human user.
  mountScript = pkgs.writeShellScript "nas-mount" ''
    set -u
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin

    /bin/mkdir -p "${mountPt}" "${builtins.dirOf sentinel}"

    mounted() { /sbin/mount | /usr/bin/grep -q " on ${mountPt} "; }

    if ! mounted; then
      /sbin/mount_smbfs -N -o soft,nobrowse \
        "//${nas.user}@${nas.host}/${nas.share}" "${mountPt}" 2>/dev/null || true
    fi

    if ! mounted && [ -r "${credFile}" ]; then
      pw=$(/bin/cat "${credFile}")
      pw=$(/usr/bin/printf '%s' "$pw" \
           | /usr/bin/perl -pe 's/([^A-Za-z0-9._~-])/sprintf("%%%02X", ord($1))/ge')
      /sbin/mount_smbfs -N -o soft,nobrowse \
        "//${nas.user}:$pw@${nas.host}/${nas.share}" "${mountPt}" || true
      unset pw
    fi

    # The sentinel is the contract with launchd: it exists only while the
    # share is genuinely readable. Jellyfin is bound to it, so Jellyfin can
    # never start against an empty directory - which was the original bug.
    if [ -d "${mountPt}/${nas.probe}" ]; then
      : > "${sentinel}"

      # This script supervises every app that needs the share. It runs every
      # 60s, so it both loads a job (if the bootstrap daemon has not got to it)
      # and starts it. `kickstart` without -k is a no-op on a running service,
      # so this is safe to repeat.
      #
      # Unless an update is in flight. install_arr.sh boots the *Arr agents out
      # and then spends minutes downloading and dittoing new bundles into
      # /Applications; this loop, on its 60-second timer, would put them
      # straight back and start an app whose bundle is being replaced under it.
      # The updater drops the lock and kickstarts THIS agent when it is done,
      # so nothing waits for the next tick.
      #
      # The -mmin test matters as much as the -e one. A lock left behind by a
      # run that was killed would otherwise switch off supervision for ever,
      # silently, which is a far worse failure than the one it prevents. Two
      # hours is well past the longest possible four-app download.
      if [ -e "${arrLock}" ] \
         && [ -n "$(/usr/bin/find "${arrLock}" -maxdepth 0 -mmin -120 2>/dev/null)" ]; then
        /bin/echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') *Arr update in progress - leaving the agents alone"
      else
      for label in ${mediaLabelsSh}; do
        if ! /bin/launchctl print "gui/${uidStr}/$label" >/dev/null 2>&1; then
          /bin/launchctl bootstrap "gui/${uidStr}" \
            "${svc.home}/Library/LaunchAgents/$label.plist" >/dev/null 2>&1 || true
        fi
        /bin/launchctl kickstart "gui/${uidStr}/$label" >/dev/null 2>&1 || true
      done
      fi
    else
      # The sentinel is on local disk, so a stale one survives a reboot and
      # would claim a mount that is not there. Clearing it here is what keeps
      # it honest.
      /bin/rm -f "${sentinel}"
      for label in ${mediaLabelsSh}; do
        /bin/launchctl kill SIGTERM "gui/${uidStr}/$label" >/dev/null 2>&1 || true
      done
    fi
  '';

  ##########################################################################
  ## §1b Login bootstrap daemon
  ##########################################################################

  # macOS 26 does not load these agents from ~/Library/LaunchAgents at login.
  # Proven, not guessed: the plists are valid, correctly owned, 0644, not in
  # the disabled list and have NO Background Task Management entry at all, and
  # `log show --predicate 'process == "launchd"'` contains not one line about
  # them after boot. launchd never saw them. A manual `bootstrap` works every
  # time.
  #
  # So stop depending on the login scan. A LaunchDaemon is loaded at boot by
  # launchd itself - the mechanism that demonstrably works on this machine,
  # since org.nixos.nix-daemon comes up fine - and root can bootstrap into
  # gui/<uid> once the session exists.
  bootstrapScript = pkgs.writeShellScript "session-bootstrap" ''
    set -u
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin

    # No GUI session yet: nothing to bootstrap into. Try again on the next tick.
    /bin/launchctl print gui/${uidStr} >/dev/null 2>&1 || exit 0

    # Same reasoning as the mount agent: keep out of the way while bundles are
    # being replaced. These jobs are RunAtLoad=false so a bootstrap alone would
    # not start anything, but there is no reason to be poking at the domain.
    if [ -e "${arrLock}" ] \
       && [ -n "$(/usr/bin/find "${arrLock}" -maxdepth 0 -mmin -120 2>/dev/null)" ]; then
      exit 0
    fi

    for label in de.brennbach.nas-mount de.brennbach.recyclarr ${mediaLabelsSh}; do
      /bin/launchctl print "gui/${uidStr}/$label" >/dev/null 2>&1 && continue
      [ -f "${svc.home}/Library/LaunchAgents/$label.plist" ] || continue
      /bin/launchctl bootstrap "gui/${uidStr}" \
        "${svc.home}/Library/LaunchAgents/$label.plist" || true
    done
  '';

  # Weekly update run. install_arr.sh is version-aware - it queries each app's
  # update API, compares against the recorded version and downloads only what
  # changed - so this is cheap, and it re-signs every bundle whether or not it
  # downloaded anything. That second part is the point: an app that updates
  # itself in place ends up unsigned and stops launching, and this catches it
  # within a week without anyone noticing the breakage.
  #
  # SUDO_USER is set explicitly because a daemon has none, and the script needs
  # it to invoke Homebrew as a non-root user for Bazarr.
  arrUpdateDaemon = {
    Label = "de.brennbach.arr-update";
    ProgramArguments = [ "${libexec}/install_arr.sh" ];
    StartCalendarInterval = [ { Weekday = 3; Hour = 4; Minute = 30; } ];
    StandardOutPath = "${logDir}/arr-update.out.log";
    StandardErrorPath = "${logDir}/arr-update.err.log";
    EnvironmentVariables = {
      SUDO_USER = adminUser;
      # launchd hands a daemon a bare PATH. Homebrew is on neither half of it
      # on Apple Silicon, and Bazarr is a Homebrew formula - so without this
      # the weekly run updates four apps out of five and says nothing useful
      # about the fifth. The script sets its own PATH too; this is the belt.
      PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    };
  };

  bootstrapDaemon = {
    Label = "de.brennbach.session-bootstrap";
    ProgramArguments = [ "${libexec}/session-bootstrap" ];
    RunAtLoad = true;
    StartInterval = 30;          # idempotent; exits immediately once loaded
    StandardOutPath = "${logDir}/session-bootstrap.out.log";
    StandardErrorPath = "${logDir}/session-bootstrap.err.log";
  };

  ##########################################################################
  ## §2 LaunchAgents
  ##########################################################################

  mountAgent = {
    Label = "de.brennbach.nas-mount";
    ProgramArguments = [ "${libexec}/nas-mount" ];
    RunAtLoad = true;
    StartInterval = 60;          # re-mounts by itself if the share drops
    StandardOutPath = "${logDir}/nas-mount.out.log";
    StandardErrorPath = "${logDir}/nas-mount.err.log";
    EnvironmentVariables = { HOME = svc.home; };
  };

  jellyfinAgent = {
    Label = "de.brennbach.jellyfin";
    # ProgramArguments points straight at the signed binary, with no shell
    # wrapper. That matters: a wrapper would make TCC attribute the file
    # access to /bin/sh instead of Jellyfin, and the Full Disk Access grant
    # would silently not apply.
    ProgramArguments = [
      jellyfin.bin
      "--configdir" "${jellyfin.dir}/config"
      "--datadir"   "${jellyfin.dir}/data"
      "--cachedir"  "${jellyfin.dir}/cache"
      "--logdir"    "${jellyfin.dir}/log"
      "--webdir"    jellyfin.web
      "--ffmpeg"    jellyfin.ffmpeg
    ];
    # Started by the mount agent, never by launchd on its own. RunAtLoad would
    # race the mount; KeepAlive.PathState was supposed to gate that but a job
    # that has exited is not reliably restarted when the path appears.
    RunAtLoad = false;
    KeepAlive = { SuccessfulExit = false; };   # restart on crash, not on clean exit
    ThrottleInterval = 10;
    StandardOutPath = "${logDir}/jellyfin.out.log";
    StandardErrorPath = "${logDir}/jellyfin.err.log";
    EnvironmentVariables = {
      HOME = svc.home;
      JELLYFIN_DATA_DIR = "${jellyfin.dir}/data";   # belt and braces
    };
  };

  "de.brennbach.seerr" = mkPlist "de.brennbach.seerr" {
    Label = "de.brennbach.seerr";
    ProgramArguments = [
      (if pkgs.stdenv.hostPlatform.isAarch64 then "/opt/homebrew/bin/pnpm" else "/usr/local/bin/pnpm")
      "start"
    ];
    WorkingDirectory = seerr.dir;
    RunAtLoad = false;
    KeepAlive = { SuccessfulExit = false; };
    ThrottleInterval = 10;
    StandardOutPath = "${logDir}/seerr.out.log";
    StandardErrorPath = "${logDir}/seerr.err.log";
    EnvironmentVariables = {
      HOME = svc.home;
      PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    };
  };

  mkPlist = name: attrs:
    pkgs.writeText "${name}.plist" (lib.generators.toPlist { } attrs);

  # One agent per *Arr, built from §0b. Same contract as Jellyfin:
  # RunAtLoad = false, started only by the mount agent once the share is real,
  # restarted on crash but not on a clean exit.
  mkArrAgent = a: {
    Label = "de.brennbach.${a.name}";
    ProgramArguments = [ a.exec ] ++ a.args;
    RunAtLoad = false;
    KeepAlive = { SuccessfulExit = false; };
    ThrottleInterval = 10;
    StandardOutPath = "${logDir}/${a.name}.out.log";
    StandardErrorPath = "${logDir}/${a.name}.err.log";
    EnvironmentVariables = { HOME = svc.home; };
  };

  caddyDaemon = {
    Label = "de.brennbach.caddy";
    ProgramArguments = [
      caddy.bin
      "run"
      "--config" "${caddy.dir}/Caddyfile"
      "--envfile" "${caddy.dir}/.env"
    ];
    WorkingDirectory = caddy.dir;
    EnvironmentVariables = {
      HOME = caddy.dir;
      XDG_DATA_HOME = "${caddy.dir}/data";
      XDG_CONFIG_HOME = "${caddy.dir}/config";
    };
    RunAtLoad = true;
    KeepAlive = { SuccessfulExit = false; };
    StandardOutPath = "${logDir}/caddy.out.log";
    StandardErrorPath = "${logDir}/caddy.err.log";
  };

  netbirdDaemon = {
    Label = "de.brennbach.netbird";
    ProgramArguments = [
      "/bin/sh" "-c"
      ''
        /bin/mkdir -p /var/run/netbird
        nb="${pkgs.netbird}/bin/netbird"
        i=0
        until [ -x "$nb" ] || [ "$i" -ge 120 ]; do /bin/sleep 1; i=$((i+1)); done
        exec "$nb" service run
      ''
    ];
    RunAtLoad = true;
    KeepAlive = { SuccessfulExit = false; };
    StandardOutPath = "${logDir}/netbird.out.log";
    StandardErrorPath = "${logDir}/netbird.err.log";
  };

  arrAgents = builtins.listToAttrs (map (a: {
    name = "de.brennbach.${a.name}";
    value = mkPlist "de.brennbach.${a.name}" (mkArrAgent a);
  }) arrApps);

  agents = {
    "de.brennbach.nas-mount" = mkPlist "de.brennbach.nas-mount" mountAgent;
    "de.brennbach.jellyfin"  = mkPlist "de.brennbach.jellyfin"  jellyfinAgent;
    "de.brennbach.recyclarr" = mkPlist "de.brennbach.recyclarr" {
      Label = "de.brennbach.recyclarr";
      ProgramArguments = [
        (if pkgs.stdenv.hostPlatform.isAarch64 then "/opt/homebrew/bin/recyclarr" else "/usr/local/bin/recyclarr")
        "sync"
      ];
      StandardOutPath = "${logDir}/recyclarr.out.log";
      StandardErrorPath = "${logDir}/recyclarr.err.log";
      EnvironmentVariables = {
        HOME = svc.home;
        PATH = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        RECYCLARR_CONFIG_DIR = "${root}/recyclarr";
      };
    };
  } // arrAgents;

  ##########################################################################
  ## §1c Access control: sync daemon and packet filter
  ##########################################################################

  # Rebuilds matchers.caddy from NetBird group membership every 5 minutes.
  # Fails static: any error leaves the current matchers in place (T-08).
  # Runs as root because the Caddy directory is root-owned.
  syncDaemon = {
    Label = "de.brennbach.caddy-sync";
    ProgramArguments = [ "${libexec}/sync.sh" ];
    RunAtLoad = true;
    StartInterval = 300;
    StandardOutPath = "${logDir}/caddy-sync.out.log";
    StandardErrorPath = "${logDir}/caddy-sync.err.log";
    EnvironmentVariables = {
      QUIET = "1";
      PATH = "/usr/bin:/bin:/usr/sbin:/sbin:/run/current-system/sw/bin";
    };
  };

  # T-03: only loopback and the NetBird tunnel may reach ports 80/443.
  #
  # Blocks those ports on every PHYSICAL interface (en0, en1, bridge0, USB
  # adapters ... from networksetup) instead of allowing utun100 by name: a rule
  # naming an interface that does not exist yet fails to load, and utun100 does
  # not exist until NetBird is up. Tunnel traffic arrives on utun100, so it is
  # never matched. UDP is included because Caddy serves HTTP/3 on UDP 443.
  #
  # It loads Apple's /etc/pf.conf plus one extra rule rather than replacing it
  # (`pfctl -f` on a file of just our rules would drop Apple's). Re-run every
  # 2 minutes: a macOS update or a new USB network adapter would otherwise
  # leave a gap.
  pfScript = pkgs.writeShellScript "pf-lockdown" ''
    set -u
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin

    conf=/etc/pf.brennbach.conf
    phys="$(/usr/sbin/networksetup -listallhardwareports \
            | /usr/bin/awk '/^Device:/ { print $2 }' | /usr/bin/sort -u | /usr/bin/tr '\n' ' ')"
    if [ -z "$phys" ]; then
      /bin/echo "$(/bin/date '+%F %T') no hardware ports found; leaving pf alone" >&2
      exit 1
    fi

    tmp="$(/usr/bin/mktemp)"
    {
      /bin/echo "# generated by de.brennbach.pf-lockdown - do not edit"
      /bin/echo "set skip on lo0"
      /bin/cat /etc/pf.conf
      /bin/echo ""
      /bin/echo "block drop in quick on { $phys} proto { tcp udp } to any port { 80 443 }"
    } > "$tmp"

    if ! out="$(/sbin/pfctl -n -f "$tmp" 2>&1)"; then
      /bin/echo "$(/bin/date '+%F %T') generated ruleset is invalid:" >&2
      /bin/echo "$out" >&2
      /bin/rm -f "$tmp"
      exit 1
    fi

    changed=0
    /usr/bin/cmp -s "$tmp" "$conf" || changed=1
    /bin/cat "$tmp" > "$conf"
    /bin/rm -f "$tmp"

    # `pfctl -e` fails if pf is already on; that is fine.
    /sbin/pfctl -e >/dev/null 2>&1 || true
    if ! out="$(/sbin/pfctl -f "$conf" 2>&1)"; then
      /bin/echo "$(/bin/date '+%F %T') pfctl -f failed:" >&2
      /bin/echo "$out" >&2
      exit 1
    fi
    if [ "$changed" = 1 ]; then
      /bin/echo "$(/bin/date '+%F %T') pf rule loaded; blocking 80/443 on: $phys"
    fi
  '';

  pfDaemon = {
    Label = "de.brennbach.pf-lockdown";
    ProgramArguments = [ "${libexec}/pf-lockdown" ];
    RunAtLoad = true;
    StartInterval = 120;
    StandardOutPath = "${logDir}/pf-lockdown.out.log";
    StandardErrorPath = "${logDir}/pf-lockdown.err.log";
  };

  uidStr = toString svc.uid;
  gidStr = toString svc.gid;

in
{
  ##########################################################################
  ## §3 System
  ##########################################################################

  nixpkgs.hostPlatform = "aarch64-darwin";
  system.stateVersion = 6;
  system.primaryUser = adminUser;

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  environment.systemPackages = with pkgs; [
    go
    xcaddy
    netbird
    jq            # sync.sh
  ];

  # T-10: this Mac is a server. Nothing in the old config set any of this, so it
  # was whatever the machine happened to have. Verify afterwards with:
  #   pmset -g custom | grep -iE "sleep|autorestart"
  power.sleep.computer = "never";
  power.restartAfterPowerFailure = true;
  power.restartAfterFreeze = true;

  # nix-darwin regenerates /etc/nix/nix.conf, so the ssl-cert-file line that
  # bootstrap_nix.sh appends would be dropped on the first switch. Without it
  # nix falls back to its compiled-in Linux default,
  # /etc/ssl/certs/ca-certificates.crt, which does not exist on macOS:
  #   error adding trust anchors from file /etc/ssl/certs/ca-certificates.crt
  # /etc/ssl/cert.pem is Apple's system bundle and lives outside /nix, so it
  # cannot be garbage-collected away.
  nix.settings.ssl-cert-file = "/etc/ssl/cert.pem";

  ##########################################################################
  ## §4 The service account
  ##########################################################################

  users.knownGroups = [ svc.name ];
  users.knownUsers  = [ svc.name ];

  users.groups.${svc.name}.gid = svc.gid;

  users.users.${svc.name} = {
    uid  = svc.uid;
    gid  = svc.gid;
    home = svc.home;
    createHome  = true;
    isHidden    = true;
    description = svc.description;
    shell = "/bin/zsh";           # a GUI login expects a real shell
    ignoreShellProgramCheck = true;
  };

  ##########################################################################
  ## §5 Auto-login
  ##########################################################################

  # This writes the autoLoginUser default. It does NOT write /etc/kcpassword,
  # so on its own it is inert - setup.sh completes the pair.
  system.defaults.loginwindow.autoLoginUser = svc.name;

  # Type the username instead of picking a face, and hide sub-500 accounts.
  system.defaults.loginwindow.SHOWFULLNAME = true;
  system.defaults.CustomSystemPreferences = {
    "com.apple.loginwindow" = {
      Hide500Users = true;
    };
  };

  ##########################################################################
  ## §6 Directories and agent installation
  ##########################################################################

  system.activationScripts.postActivation.text = ''
    echo "[services] creating directory tree under ${root}" >&2
  /bin/mkdir -p \
      "${jellyfin.dir}/config" "${jellyfin.dir}/data" \
      "${jellyfin.dir}/cache"  "${jellyfin.dir}/log" \
      "${logDir}" "${mountPt}" "${builtins.dirOf sentinel}" \
      "${root}/recyclarr" \
      "${seerr.dir}" \
      ${lib.concatStringsSep " " (map (a: "\"${root}/${a.name}\"") arrApps)}
  
  echo "[services] creating Caddy directory" >&2
  /bin/mkdir -p "${caddy.dir}"
  /usr/sbin/chown root:wheel "${caddy.dir}"
  /bin/chmod 755 "${caddy.dir}"

  # Install System LaunchDaemons (running as root)
  for daemon in caddy netbird; do
    _plist="/Library/LaunchDaemons/de.brennbach.$daemon.plist"
    if [ "$daemon" = "caddy" ]; then
      /bin/cp -f "${mkPlist "de.brennbach.caddy" caddyDaemon}" "$_plist"
    else
      /bin/cp -f "${mkPlist "de.brennbach.netbird" netbirdDaemon}" "$_plist"
    fi
    /usr/sbin/chown root:wheel "$_plist"
    /bin/chmod 644 "$_plist"
    if ! /usr/bin/plutil -lint "$_plist" >/dev/null 2>&1; then
      echo "[services] ERROR: $_plist is not a valid plist - leaving the running $daemon daemon alone" >&2
      continue
    fi

    if /bin/launchctl print system/de.brennbach.$daemon >/dev/null 2>&1; then
      /bin/launchctl bootout system/de.brennbach.$daemon 2>/dev/null || true
      _n=0
      while /bin/launchctl print system/de.brennbach.$daemon >/dev/null 2>&1; do
        [ "$_n" -ge 10 ] && break
        /bin/sleep 1
        _n=$((_n + 1))
      done
    fi
    if /bin/launchctl bootstrap system "$_plist"; then
      echo "[services] $daemon LaunchDaemon loaded" >&2
    else
      echo "[services] WARNING: could not bootstrap the $daemon daemon" >&2
    fi
  done

    # chown -R stops inside the data root because the mount point is NOT under
    # it, and the mount point itself is chowned non-recursively. This is the
    # bug from the old setup script; do not "fix" it by adding -R below.
  /usr/sbin/chown -R ${uidStr}:${gidStr} \
      "${jellyfin.dir}" "${logDir}" "${builtins.dirOf sentinel}" \
      "${root}/recyclarr" \
      "${seerr.dir}" \
      ${lib.concatStringsSep " " (map (a: "\"${root}/${a.name}\"") arrApps)}
    /usr/sbin/chown ${uidStr}:${gidStr} "${root}" "${mountPt}"
    /bin/chmod 755 "${root}"

    # Copy the boot-critical scripts out of the Nix store. Two reasons:
    #   1. /nix is a separate APFS volume mounted by org.nixos.darwin-store,
    #      another LaunchDaemon. launchd has no dependency ordering, so a job
    #      whose program is under /nix can be asked to spawn before /nix is
    #      there - which is why the session-bootstrap daemon produced no log
    #      output and no launchd events at all after a reboot.
    #   2. launchd refuses a LaunchDaemon whose executable sits in a directory
    #      writable by a non-root user, and ${root} is owned by ${svc.name}.
    echo "[services] installing executables into ${libexec}" >&2
    /bin/mkdir -p "${libexec}"
    /usr/sbin/chown root:wheel /usr/local/libexec "${libexec}"
    /bin/chmod 755 /usr/local/libexec "${libexec}"
    /bin/cp -f "${mountScript}"     "${libexec}/nas-mount"
    /bin/cp -f "${bootstrapScript}" "${libexec}/session-bootstrap"
    # From the flake source, so the weekly updater is root-owned in a
    # root-owned directory - launchd will not run a daemon otherwise.
    /bin/cp -f "${./install_arr.sh}" "${libexec}/install_arr.sh"
    /usr/sbin/chown root:wheel "${libexec}/nas-mount" "${libexec}/session-bootstrap" \
      "${libexec}/install_arr.sh"
    /bin/chmod 755 "${libexec}/nas-mount" "${libexec}/session-bootstrap" \
      "${libexec}/install_arr.sh"

    # Access control (T-03, T-08). sync.sh comes from the flake source for the
    # same reason install_arr.sh does: root-owned, in a root-owned directory.
    /bin/cp -f "${pfScript}"    "${libexec}/pf-lockdown"
    /bin/cp -f "${./sync.sh}"   "${libexec}/sync.sh"
    /usr/sbin/chown root:wheel "${libexec}/pf-lockdown" "${libexec}/sync.sh"
    /bin/chmod 755 "${libexec}/pf-lockdown" "${libexec}/sync.sh"

    echo "[services] installing LaunchAgents into ${svc.home}/Library/LaunchAgents" >&2
    /bin/mkdir -p "${svc.home}/Library/LaunchAgents"

    # Only the agents whose plist ACTUALLY CHANGED get torn down and reloaded.
    # The old code booted out all seven on every switch, whether or not
    # anything about them differed - which restarted Jellyfin and four *Arrs
    # for a rebuild that touched none of them, and gave every one of them a
    # chance to hit the bootout/bootstrap race. Editing a comment in this file
    # should not stop the media server.
    _changed=""
    _unchanged=""
    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (label: plist: ''
      if /usr/bin/cmp -s "${plist}" "${svc.home}/Library/LaunchAgents/${label}.plist"; then
        _unchanged="$_unchanged ${label}"
      else
        /bin/cp -f "${plist}" "${svc.home}/Library/LaunchAgents/${label}.plist"
        _changed="$_changed ${label}"
      fi
      /bin/chmod 644 "${svc.home}/Library/LaunchAgents/${label}.plist"
    '') agents)}
    /usr/sbin/chown -R ${uidStr}:${gidStr} "${svc.home}/Library/LaunchAgents"

    # Reload live, if the service session already exists. Before the first
    # auto-login there is no gui/${uidStr} domain and this is skipped.
    reload_agent() {
      _label="$1"
      _plist="${svc.home}/Library/LaunchAgents/$_label.plist"

      if /bin/launchctl print "gui/${uidStr}/$_label" >/dev/null 2>&1; then
        /bin/launchctl bootout "gui/${uidStr}/$_label" 2>/dev/null || true
        # bootout is ASYNCHRONOUS. Bootstrapping before teardown finishes fails
        # with "Bootstrap failed: 5: Input/output error" - launchd's catch-all
        # for "that label is still in the domain" - and because the bootout
        # already succeeded the job is then simply gone: loaded on neither
        # side. That is how one agent can survive a rebuild while another
        # silently disappears. Wait for it to actually leave the domain.
        #
        # 30s, not 10. Prowlarr reliably takes longer than ten seconds to shut
        # down, which is exactly how it produced that EIO.
        _n=0
        while /bin/launchctl print "gui/${uidStr}/$_label" >/dev/null 2>&1; do
          [ "$_n" -ge 30 ] && break
          /bin/sleep 1
          _n=$((_n + 1))
        done
      fi

      # Retry rather than give up on the first EIO: another second or two of
      # draining is nearly always all it needs.
      _try=0
      _err=""
      while [ "$_try" -lt 5 ]; do
        _err="$(/bin/launchctl bootstrap "gui/${uidStr}" "$_plist" 2>&1)" && break
        /bin/sleep 2
        _try=$((_try + 1))
      done

      # Report the END STATE, not the exit code of the last bootstrap. A
      # bootstrap that returned EIO because the label had not drained yet, and
      # an agent that then came back on its own, was previously announced as a
      # hard failure for a job that was in fact loaded and running - which is
      # what happened to prowlarr and sent someone reading a 400-line
      # `launchctl print gui/470` for nothing.
      if /bin/launchctl print "gui/${uidStr}/$_label" >/dev/null 2>&1; then
        if [ "$_try" -ge 5 ]; then
          # Every attempt errored, yet the label is there. That means the
          # bootout never drained and what is loaded is the PREVIOUS instance,
          # still running the old plist - not a success, however much it looks
          # like one. It resolves itself: the bootout completes, the label
          # goes, and the session-bootstrap daemon loads the new plist on its
          # next 30s tick. Say so rather than claiming victory.
          echo "[services] NOTE: $_label - every bootstrap attempt errored, but the" >&2
          echo "[services]       label is present, so the old instance is still" >&2
          echo "[services]       draining. The new plist will be loaded by the" >&2
          echo "[services]       session-bootstrap daemon within 30s. Confirm with:" >&2
          echo "[services]       sudo /etc/nix-darwin/install_arr.sh --status" >&2
        elif [ "$_try" -gt 0 ]; then
          echo "[services] $_label needed $_try retries to bootstrap, but is loaded" >&2
        fi
      else
        echo "[services] WARNING: $_label is NOT loaded." >&2
        echo "[services]          last error: $_err" >&2
        echo "[services]          The session-bootstrap daemon retries every 30s, so" >&2
        echo "[services]          check again before chasing it:" >&2
        echo "[services]          sudo launchctl print gui/${uidStr}/$_label" >&2
      fi
    }

    # An unchanged plist still has to be LOADED - it just must not be
    # restarted. This is the difference between "the config is the same" and
    # "the job is running", and only the second one is what we care about.
    # Written with explicit `if`s rather than `a && b || c`: this whole script
    # runs under set -e, and a failing activation aborts darwin-rebuild.
    ensure_loaded() {
      _label="$1"
      if /bin/launchctl print "gui/${uidStr}/$_label" >/dev/null 2>&1; then
        return 0
      fi
      if /bin/launchctl bootstrap "gui/${uidStr}" \
           "${svc.home}/Library/LaunchAgents/$_label.plist" 2>/dev/null; then
        echo "[services] $_label was not loaded; bootstrapped it" >&2
      else
        echo "[services] $_label was not loaded and would not bootstrap;" >&2
        echo "[services]   the session-bootstrap daemon retries every 30s" >&2
      fi
    }

    if /bin/launchctl print gui/${uidStr} >/dev/null 2>&1; then
      for _label in $_changed; do
        reload_agent "$_label"
      done
      for _label in $_unchanged; do
        ensure_loaded "$_label"
      done
      if [ -n "$_changed" ]; then
        echo "[services] plist changed, reloaded:$_changed" >&2
      fi
      if [ -n "$_unchanged" ]; then
        echo "[services] plist unchanged, left running:$_unchanged" >&2
      fi
    else
      echo "[services] gui/${uidStr} does not exist yet; the bootstrap daemon will load them" >&2
    fi

    # The LaunchDaemon that loads the agents at boot. This is the piece that
    # makes the whole thing survive a restart - see §1b.
    UPD_PLIST=/Library/LaunchDaemons/de.brennbach.arr-update.plist
    /bin/cp -f "${mkPlist "de.brennbach.arr-update" arrUpdateDaemon}" "$UPD_PLIST"
    /usr/sbin/chown root:wheel "$UPD_PLIST"
    /bin/chmod 644 "$UPD_PLIST"
    # bootout is ASYNCHRONOUS - the same trap reload_agent above documents at
    # length. Bootstrapping before it has drained fails with "Operation already
    # in progress", and since the bootout itself succeeded the daemon is then
    # loaded on neither side: nothing would ever update again, and the only
    # clue was a single warning with stderr silenced. Wait, and do not silence.
    if /bin/launchctl print system/de.brennbach.arr-update >/dev/null 2>&1; then
      /bin/launchctl bootout system/de.brennbach.arr-update 2>/dev/null || true
      _n=0
      while /bin/launchctl print system/de.brennbach.arr-update >/dev/null 2>&1; do
        [ "$_n" -ge 10 ] && break
        /bin/sleep 1
        _n=$((_n + 1))
      done
    fi
    if /bin/launchctl bootstrap system "$UPD_PLIST"; then
      echo "[services] weekly *Arr update daemon loaded" >&2
    else
      echo "[services] WARNING: the weekly *Arr update daemon did NOT load." >&2
      echo "[services]          Nothing will update itself. Check:" >&2
      echo "[services]          sudo launchctl print system/de.brennbach.arr-update" >&2
    fi

    # Two more system daemons: the packet filter and the matcher sync. Same
    # bootout-wait-bootstrap dance as everywhere else in this file.
    install_daemon() {
      _dlabel="$1"
      _dplist="/Library/LaunchDaemons/$_dlabel.plist"
      /bin/cp -f "$2" "$_dplist"
      /usr/sbin/chown root:wheel "$_dplist"
      /bin/chmod 644 "$_dplist"
      if /bin/launchctl print "system/$_dlabel" >/dev/null 2>&1; then
        /bin/launchctl bootout "system/$_dlabel" 2>/dev/null || true
        _n=0
        while /bin/launchctl print "system/$_dlabel" >/dev/null 2>&1; do
          [ "$_n" -ge 10 ] && break
          /bin/sleep 1
          _n=$((_n + 1))
        done
      fi
      if /bin/launchctl bootstrap system "$_dplist"; then
        echo "[services] $_dlabel loaded" >&2
      else
        echo "[services] WARNING: $_dlabel did NOT load: sudo launchctl print system/$_dlabel" >&2
      fi
    }
    install_daemon de.brennbach.pf-lockdown "${mkPlist "de.brennbach.pf-lockdown" pfDaemon}"
    install_daemon de.brennbach.caddy-sync  "${mkPlist "de.brennbach.caddy-sync" syncDaemon}"

    # Log rotation, via macOS's own newsyslog (run hourly by
    # com.apple.newsyslog). These files are appended to for ever and never
    # truncated, and a year of history in one file is how two runs of two
    # different script versions got read as a single run misbehaving.
    #
    # $M1D0 = midnight on the first of the month, count 3 = keep three months.
    # The 512KB column is a runaway guard, not the normal trigger: either
    # condition rotates. J = bzip2 the archives, N = no process needs signalling.
    #
    # ONLY the short-lived jobs are listed. Jellyfin and the four *Arrs run for
    # weeks and launchd holds their stdout open - newsyslog moving that file
    # aside would leave them writing into a deleted inode, and the log would
    # simply stop. Their own applications log into their data directories and
    # rotate those themselves.
    /bin/mkdir -p /etc/newsyslog.d
    /bin/cat > /etc/newsyslog.d/de.brennbach.conf <<'NEWSYSLOG'
# logfilename                                 [owner:group] mode count size when  flags
${logDir}/arr-update.out.log                   root:wheel    644  3     512  $M1D0 NJ
${logDir}/arr-update.err.log                   root:wheel    644  3     512  $M1D0 NJ
${logDir}/nas-mount.out.log                    ${uidStr}:${gidStr} 644 3   512  $M1D0 NJ
${logDir}/nas-mount.err.log                    ${uidStr}:${gidStr} 644 3   512  $M1D0 NJ
${logDir}/session-bootstrap.out.log            root:wheel    644  3     512  $M1D0 NJ
${logDir}/session-bootstrap.err.log            root:wheel    644  3     512  $M1D0 NJ
${logDir}/recyclarr.out.log                    ${uidStr}:${gidStr} 644 3   512  $M1D0 NJ
${logDir}/recyclarr.err.log                    ${uidStr}:${gidStr} 644 3   512  $M1D0 NJ
${logDir}/caddy.out.log                        root:wheel    644  3     512  $M1D0 NJ
${logDir}/caddy.err.log                        root:wheel    644  3     512  $M1D0 NJ
${logDir}/netbird.out.log                      root:wheel    644  3     512  $M1D0 NJ
${logDir}/netbird.err.log                      root:wheel    644  3     512  $M1D0 NJ
${logDir}/pf-lockdown.out.log                  root:wheel    644  3     512  $M1D0 NJ
${logDir}/pf-lockdown.err.log                  root:wheel    644  3     512  $M1D0 NJ
${logDir}/caddy-sync.out.log                   root:wheel    644  3     512  $M1D0 NJ
${logDir}/caddy-sync.err.log                   root:wheel    644  3     512  $M1D0 NJ
NEWSYSLOG
    /usr/sbin/chown root:wheel /etc/newsyslog.d/de.brennbach.conf
    /bin/chmod 644 /etc/newsyslog.d/de.brennbach.conf
    echo "[services] log rotation installed (monthly, 3 kept)" >&2

    BOOT_PLIST=/Library/LaunchDaemons/de.brennbach.session-bootstrap.plist
    /bin/cp -f "${mkPlist "de.brennbach.session-bootstrap" bootstrapDaemon}" "$BOOT_PLIST"
    /usr/sbin/chown root:wheel "$BOOT_PLIST"
    /bin/chmod 644 "$BOOT_PLIST"

    if /bin/launchctl print system/de.brennbach.session-bootstrap >/dev/null 2>&1; then
      /bin/launchctl bootout system/de.brennbach.session-bootstrap 2>/dev/null || true
      _n=0
      while /bin/launchctl print system/de.brennbach.session-bootstrap >/dev/null 2>&1; do
        [ "$_n" -ge 10 ] && break
        /bin/sleep 1
        _n=$((_n + 1))
      done
    fi
    if /bin/launchctl bootstrap system "$BOOT_PLIST"; then
      echo "[services] session-bootstrap daemon loaded" >&2
    else
      echo "[services] WARNING: could not bootstrap the session-bootstrap daemon;" >&2
      echo "[services]          the agents will NOT come up after a reboot." >&2
    fi
  '';
}
