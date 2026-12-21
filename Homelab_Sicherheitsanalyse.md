# Homelab Architecture: Threat & Security Analysis

Status: 2026-10-01. Supersedes the earlier version (which mislabelled T-05/T-06 and listed Fail2ban as the T-09 control).

## Executive Summary
The Homelab is a hub-and-spoke system around one macOS gateway (Mac mini) running NetBird (WireGuard) and Caddy. Devices are enrolled in NetBird with setup keys. Access is enforced in three layers:

1. **Layer 0, packet filter (T-03):** `pf` drops TCP/UDP 80 and 443 on every physical interface. Only the NetBird tunnel (`utun100`) and loopback can reach Caddy.
2. **Layer 1, NetBird:** a device must be an enrolled peer.
3. **Layer 2, Caddy:** `remote_ip` matchers generated from NetBird group membership by `sync.sh` (every 5 minutes). Anything not listed gets `abort`.
4. **Layer 3, applications:** Vaultwarden credentials/2FA, rate limiting in Caddy.

## 1. Threat Matrix and Decisions

| ID | Threat | Impact | Decision | Status |
| :-- | :-- | :-- | :-- | :-- |
| T-01 | Theft of an unlocked enrolled phone | High | Accepted; Layer 3 is the backstop | Accepted |
| T-02 | Theft/destruction of the Mac mini | Critical | Accepted; offsite encrypted backups at several locations | Accepted |
| T-03 | Rogue LAN device reaches Caddy's TLS stack | Medium | pf rule + loopback exception | **Implemented** (to verify) |
| T-04 | Setup-key interception | Medium/Low | Low likelihood, noticed immediately | Accepted |
| T-05 | Malware on an enrolled device | High | Cannot be blocked at network level | **Residual**, reduced |
| T-06 | Late report of a lost/sold device | Medium | Manual peer deletion in NetBird | Accepted |
| T-07 | Group downgrade takes up to 5 min to reach Caddy | Low | Only downgrades are affected; none expected | Accepted |
| T-08 | NetBird API outage | Low | `sync.sh` fails static | **Implemented** |
| T-09 | Brute force against Vaultwarden | High | Caddy `rate_limit` + Vaultwarden settings | **Implemented** (Vaultwarden side manual) |
| T-10 | Sleep / reboot / crash | High | launchd + power settings | **Implemented** |

## 2. Details

### T-01 Theft of an enrolled mobile device: ACCEPTED
The device keeps its NetBird IP, so the attacker passes Layers 1 and 2 and reaches every service of the device's groups. Protection is Layer 3 only: Vaultwarden master password/2FA and short vault timeout. Delete the peer in NetBird as soon as the loss is known (see T-06).

### T-02 Loss of the Mac mini: ACCEPTED
Total outage. Recovery is a rebuild from the nix-darwin configuration plus restoring Vaultwarden data from offsite encrypted backups.

### T-03 LAN exposure: IMPLEMENTED
- **Mechanism:** Caddy listens on all interfaces, so any LAN device could previously complete a TCP/TLS handshake.
- **Control:** LaunchDaemon `de.brennbach.pf-lockdown` (`services.nix`) loads Apple's `/etc/pf.conf` plus `block drop in quick on { <physical ports> } proto { tcp udp } to any port { 80 443 }`. Loopback is skipped. UDP is included because Caddy serves HTTP/3 on UDP 443.
- **Design choice:** the rule blocks physical ports (from `networksetup -listallhardwareports`) instead of allowing `utun100` by name. A rule naming an interface that does not exist yet can fail to load, and `utun100` only exists once NetBird is up. NetBird traffic arrives on `utun100` and is never matched. The daemon re-applies the rule every 2 minutes, so a new USB network adapter or a macOS update leaves at most a short gap.
- **Self-access (temporary):** this Mac reaches its own services through `/etc/hosts` (127.0.0.1). `sync.sh` adds `LOCAL_ADDRS` (default `127.0.0.1`) to the group(s) in `LOCAL_GROUPS` (default `Family`) and therefore to `@known`. **Side effect:** any local process on the Mac passes those matchers while this is set.
- **When the Mac becomes standalone:** set `LOCAL_ADDRS=""` in `sync.sh`, run `sudo LOCAL_ACCESS=0 ./activate_services.sh` (removes the hosts block), then `darwin-rebuild switch`.

### T-04 Setup-key interception: ACCEPTED
Keys are one-time and short-lived; a stolen key makes the legitimate enrolment fail, which is noticed at once. If the NetBird plan supports peer approval, enabling it turns "noticed afterwards" into prevention.

### T-05 Malware on an authorized device: RESIDUAL
Malware inherits the device's NetBird IP and passes Layers 0 to 2. What reduces the damage:
- **Delete NetBird's default "All to All" policy** and allow only what is needed, so an infected phone cannot attack other family devices directly.
- **Per-group access in the Caddyfile:** use `@<group>` instead of `@known` per service (see the comment in the Caddyfile), so a media-only device cannot reach the password manager.
- **Rate limiting** (T-09) and Vaultwarden 2FA.
- Keep client operating systems updated.

Not effective here: Fail2ban (malware with a valid session does not brute-force) and FIDO2 (it protects the login, but an infected endpoint holds the decrypted vault in memory).

### T-06 / T-07: ACCEPTED
Peer deletion cuts the tunnel immediately. Only group *downgrades* wait for the 5-minute sync, and none are expected.

### T-08 NetBird API outage: IMPLEMENTED
`sync.sh` keeps the last good matchers on any failure: API error, empty/malformed peer list, validation failure, reload failure. Details:
- Validation uses the deployed custom Caddy binary and its environment (`.env`).
- If validation fails, the previous `matchers.caddy` is restored.
- If the **reload** fails, the previous file is restored too. Otherwise the next run would find the file unchanged and never retry.
- Running as root from `de.brennbach.caddy-sync`, every 300 s.

### T-09 Brute force on Vaultwarden: IMPLEMENTED (Vaultwarden side manual)
Fail2ban was dropped: on macOS it needs the pf action and a root service, and Vaultwarden runs on the NAS, so the Mac only sees traffic via Caddy anyway.
1. **Caddy `rate_limit`** (mholt/caddy-ratelimit, compiled in by `activate_services.sh`): 10 POSTs per 5 min per client IP on `/identity/connect/token`, 10 requests per 10 min on `/admin*`. Over the limit returns HTTP 429. Tune `events`/`window` in the Caddyfile.
2. **Real client IP:** Caddy sets `X-Real-IP` toward Vaultwarden, so Vaultwarden's own limits work per device instead of seeing only the Mac.
3. **On the NAS (not verifiable from here):** `LOGIN_RATELIMIT_SECONDS` / `LOGIN_RATELIMIT_MAX_BURST`, `ADMIN_RATELIMIT_*`, `SIGNUPS_ALLOWED=false`, Argon2-hashed `ADMIN_TOKEN` or no admin page, `IP_HEADER=X-Real-IP`, and 2FA on every account.

### T-10 Availability: IMPLEMENTED
- Caddy, NetBird, sync, pf and the `*Arr` updater are LaunchDaemons (start at boot, no login needed, `KeepAlive`). The media apps are LaunchAgents of the auto-login service account, loaded by `session-bootstrap`.
- FileVault is off, so auto-login works after a reboot.
- `services.nix` now sets `power.sleep.computer = "never"`, `power.restartAfterPowerFailure` and `power.restartAfterFreeze`. Nothing in the earlier configuration set any of this.

## 3. Verification after `darwin-rebuild switch` and `activate_services.sh`
1. `sudo ./diagnose.sh`: section 6d shows the pf rule, both daemons, the matchers, the Caddy modules and `pmset`.
2. `nc -vz <mac-lan-ip> 443` from another LAN device must fail; the same device over NetBird must work.
3. From this Mac: `curl -I https://videothek.brennbach.de` works (loopback, Family).
4. From a NetBird device **not** in the services.json groups: expect a dropped connection.
5. Send 11 bad logins to `passwords.brennbach.de` within 5 minutes: expect HTTP 429.
6. Remove a test peer in NetBird, wait 5 minutes, check `matchers.caddy`.

## 4. Mandatory controls summary
1. Layer 3 hardening on Vaultwarden (see T-09, step 3).
2. Rate limiting in Caddy (done).
3. Loopback whitelisting through `LOCAL_ADDRS` (done, temporary).
4. pf lockdown of 80/443 on physical interfaces (done).
5. Delete NetBird's default "All to All" policy (**open, manual**).
