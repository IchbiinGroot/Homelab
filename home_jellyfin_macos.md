# Jellyfin on macOS — Diagnosis Log

Status: **two separate faults**, previously confused for one. Keep them apart.

---

## Fault A — Jellyfin cannot see the SMB share

**Root cause (confirmed by source/manpage, not guessed):**

1. `mount_smbfs` on current macOS has **no `-u`/`-g` option** — only `-f`/`-d` (octal modes).
   The mount's ownership is fixed to the UID that performed the mount. `chown` on an
   smbfs mount is a no-op. → All four things tried (chown before/after, symlink, root
   mount) *cannot* work by design.
2. A **LaunchDaemon starts before any SMB mount exists.** Jellyfin scans an empty
   directory and caches "path unavailable". This alone produces the original
   "inaccessible or empty" log line even when permissions are perfect.
3. **macOS TCC gates network volumes.** System Settings → Privacy & Security →
   Files and Folders → *(app)* → Network Volumes. A daemon running as a hidden,
   non-login user has no GUI session and can never be granted this.

**Consequence:** mount-as-jellyfin + LaunchDaemon is not a fixable configuration. It is
an architectural dead end on macOS 13+.

---

## Fault B — Jellyfin does not start at all (`/data/cache` permission denied)

**Confirmed mechanism** (`Jellyfin.Server/Helpers/StartupHelpers.cs`):

```csharp
if (cacheDir is null) {
    if (OperatingSystem.IsWindows() || OperatingSystem.IsMacOS())
        cacheDir = Path.Join(dataDir, "cache");   // macOS follows Windows here
    else
        cacheDir = Path.Join(GetXdgCacheHome(), "jellyfin");
}
```

- The setup script passes **no `--cachedir` and no `--logdir`**.
- All paths go through `Path.GetFullPath()`. launchd's working directory is `/`, so a
  *relative* `--datadir` value silently becomes an absolute root-level path.
- Therefore `/data/cache` means Jellyfin resolved **datadir = `/data`** — the literal
  argument it received was `data`, not `/usr/local/jellyfin/data`. Read the error path
  literally; it is a direct readout of the resolved datadir.

---

## Script bugs found by reading (independent of the above)

| Line | Bug |
| --- | --- |
| 101–102 | `chmod -R` / `chown -R` on `/usr/local/jellyfin` **descends into the SMB mount** on any re-run. With `set -euo pipefail` the script aborts here — so step 6 never runs and the daemon is never loaded. |
| 119 | `chown -R` across the entire live NAS share. Same abort, plus hours of pointless I/O. |
| 11 | Mount point `/usr/local/jellyfin/nas` lives **inside** the data root — the cause of both of the above. Move it out. |
| 33 vs 10 | `PrimaryGroupID 0` (wheel) but `GroupName`/chown use `nobody` (gid **-2**). launchd can refuse to spawn a job with an unresolvable group — which produces a dead job with **empty stdout/stderr logs**, exactly the observed symptom. |
| 118 | Password embedded in the mount URL → visible in `ps` to every user. |
| 128 | `launchctl load` is deprecated and **exits 0 on failure**. `launchctl bootstrap` reports the real error. |

---

## Refuted hypotheses (kept deliberately)

- ~~"NAS-side permissions are wrong."~~ Never were; macOS never asked the NAS.
- ~~"Mounting as the jellyfin user is the fix."~~ It fixes interactive access only. It
  does not survive boot ordering and does not survive TCC.
- ~~"POSIX bits on the mount can be corrected after mounting."~~ Impossible on smbfs.

---

## Next commands (on the Mac)

```bash
plutil -p /Library/LaunchDaemons/com.jellyfin.server.plist   # read the real --datadir
sudo launchctl print system/com.jellyfin.server              # state + last exit status
```

Then run in the foreground with a complete, explicit environment:

```bash
sudo -u jellyfin env HOME=/usr/local/jellyfin \
  /Applications/Jellyfin.app/Contents/MacOS/jellyfin \
  --configdir /usr/local/jellyfin/config \
  --datadir   /usr/local/jellyfin/data \
  --cachedir  /usr/local/jellyfin/cache \
  --logdir    /usr/local/jellyfin/log \
  --webdir    /usr/local/jellyfin/share/jellyfin-web \
  --ffmpeg    /Applications/Jellyfin.app/Contents/MacOS/ffmpeg
```

`sudo -u` does **not** set HOME — it keeps the caller's. Without the explicit `env`,
the manual run and the launchd run resolve different paths, which is why the two
disagree.

---

## Open decision

The current design ("dedicated non-login service account under a LaunchDaemon", per
`home_lan_setup.md` §2) is the thing that is broken. Not yet decided:

- **A.** LaunchAgent in an auto-login GUI session of a dedicated user — the only
  configuration where SMB mounts, TCC grants and VideoToolbox all work.
- **B.** Switch the NAS share to **NFS**, mounted by root system-wide, keeping the
  LaunchDaemon.

Nothing else in `home_lan_setup.md` changes either way.

---

# Resolution — hidden auto-login service account

**Fault B closed.** Running via the script boots Jellyfin; the failure was the
manual invocation resolving a different datadir (no `--cachedir`, `sudo -u` not
setting `HOME`). Remaining error `Cannot find folder /Movie` is a library-path
setting, not a fault.

**Fault A closed by redesign**, not by fixing the LaunchDaemon. Implementation
lives in [home_services/](home_services/).

## Feasibility verdict (checked, not assumed)

| Requirement | Verdict |
| --- | --- |
| Hidden background user, UID < 500, invisible to the login window | **Yes** — UID < 500 + `Hide500Users` + `IsHidden`. nix-darwin has `users.users.<n>.isHidden`. |
| Auto-login that user at boot | **Yes**, but **FileVault must be OFF** — macOS disables auto-login entirely while it is on. Hard constraint, no workaround. |
| Keep using the real account | **Yes** — Fast User Switching; the service session stays alive in the background with its mounts. |
| Jellyfin + future *Arr + Rust services under that user | **Yes** — LaunchAgents in the service user's session. |
| Manage it from Nix | **Partly.** Nix cannot set passwords, write `/etc/kcpassword`, or grant TCC. Those three go in `setup.sh`. |
| "NixOS" | **No — NixOS is Linux.** The macOS equivalent is Nix + **nix-darwin**. |
| `pkgs.jellyfin` on aarch64-darwin | **Unverified.** Not confirmed to build, and would swap the VideoToolbox-capable bundled ffmpeg for `jellyfin-ffmpeg`. Config keeps the official `.app`; the path is a variable. |

## Two findings that make the design work

1. **Full Disk Access is stored in the *system-wide* TCC database**
   (`kTCCServiceSystemPolicyAllFiles`), unlike per-user "Files and Folders".
   Granting it once from the admin account covers the hidden service session —
   which otherwise could never answer a privacy prompt. This is the load-bearing
   fact; without it a hidden user cannot read a network volume at all.
2. **launchd `KeepAlive.PathState` binds Jellyfin to a local sentinel file** that
   the mount agent creates only after probing the share. Jellyfin therefore
   cannot start against an empty directory, which is what produced the original
   symptom. launchd never stats the NAS itself.

## Files

| File | Owns |
| --- | --- |
| `home_services/flake.nix` | nix-darwin entry point |
| `home_services/services.nix` | user, auto-login default, directories, both LaunchAgents |
| `home_services/setup.sh` | password, `/etc/kcpassword`, `nsmb.conf`, preflight, manual-step instructions |
| `home_services/teardown.sh` | full reset, including the old `/usr/local/jellyfin` attempt |

Run order: `darwin-rebuild switch` **then** `sudo ./setup.sh`.

## Open decision

Auto-login requires FileVault off. `home_lan_setup.md` §1 declares physical
seizure out of scope, so this is consistent — but it is now a load-bearing
assumption rather than an incidental one, and should be recorded there.
