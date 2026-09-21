# Implementation Tutorial

Companion to [home_lan_setup.md](home_lan_setup.md). That document holds the concepts and decisions; this one holds every command, path, test and recovery procedure.

## How to use this document

1. **§0 Inventory is the single source of truth.** Fill it in first. Every later command references it. Nothing else in this document contains a real address, path or credential.
2. **Phase 1 is proof tests.** Several assumptions in this design are unverified against currently shipping software. Prove them before building on them — a failed proof test may change the architecture, and it is far cheaper to learn that now.
3. **Each phase verifies only what that phase or an earlier one installed.** No verification step depends on something built later.
4. Anything marked ⚠️ **PROOF** is a product-specific assumption that has not been confirmed. Treat it as unknown until you test it.

---

## Contents

| § | Phase | Depends on |
| --- | --- | --- |
| 0 | Inventory — fill in first | — |
| 1 | **Proof tests** | 0 |
| 2 | Domain and DNS API | 0 |
| 3 | Identity model decision (ADR-001) | 1 |
| 4 | Tailnet foundation and enrollment | 3 |
| 5 | Mac mini: service account, daemons, SSH | 4 |
| 6 | NAS service identities and NFS | 4, 5 |
| 7 | dnsmasq — exact-host resolution | 5 |
| 8 | Split DNS — **resolution only** | 7 |
| 9 | Caddy and TLS — HTTPS tests live here | 2, 5 |
| 10 | Jellyfin | 6, 9 |
| 11 | Sonarr / Radarr / Prowlarr | 6, 9 |
| 12 | NAS services: Vaultwarden, file access | 9 |
| 13 | Access policy and firewalls | all above |
| 14 | Public exposure tests | 13 |
| 15 | Family enrollment | 13 |
| 16 | Backups | 6 |
| 17 | Biweekly health check | 16 |
| 18 | Governance and break-glass | — |
| 19 | Follow-on: declarative management | all |
| A | **Pre-deployment checklist** | — |
| B | Troubleshooting | — |
| C | Change log | — |

---

# §0 Inventory

Fill this in before running anything. Then create it as a machine-readable file so scripts and commands reference one source.

## 0.1 Values to determine

```text
DOMAIN AND ADMIN
  Domain                          brennbach.de
  Registrar                       1&1 / IONOS
  Admin email (certificates)      ______________________
  IONOS API prefix                ______________________  (store in vault)
  IONOS API secret                ______________________  (store in vault)
  Domain expiry / auto-renew      ______________________

TAILNET ADDRESSES        (record after enrollment — all examples are placeholders)
  Mac mini                        100.___.___.___
  NAS local (yours)               100.___.___.___
  NAS remote (Berlin)             100.___.___.___
  NAS third                       100.___.___.___

LAN
  Local site subnet               192.168.___.0/24
  NAS local LAN address           192.168.___.___
  Berlin site subnet              ______________________
  Third site subnet               ______________________

MACOS SERVICE ACCOUNTS
  Service account name            _homelab
  Service account UID / GID       ______  /  ______     (must match NAS, §6)
  Backup account name             _homelabbk
  Backup account UID / GID        ______  /  ______
  Admin (human) account           ______________________

MACOS ABSOLUTE PATHS
  Base                            /opt/homelab
  Config                          /opt/homelab/config
  State                           /opt/homelab/state
  Logs                            /opt/homelab/logs
  Scripts                         /opt/homelab/scripts
  Jellyfin data                   /opt/homelab/state/jellyfin
  Jellyfin cache / transcodes     /opt/homelab/state/jellyfin-cache
  Sonarr data                     /opt/homelab/state/sonarr
  Radarr data                     /opt/homelab/state/radarr
  Prowlarr data                   /opt/homelab/state/prowlarr
  Caddy config                    /opt/homelab/config/Caddyfile
  Caddy state                     /opt/homelab/state/caddy
  NFS mount (media)               /opt/homelab/mnt/media
  NFS mount (backup)              /opt/homelab/mnt/backup

NAS PATHS AND IDENTITIES
  Media shared folder             /volume1/______________
  Downloads path                  /volume1/______________/downloads/completed
  Curated library path            /volume1/______________/media
  Backup shared folder            /volume1/______________
  Vaultwarden container name      ______________________
  Vaultwarden data path           /volume1/______________
  Vaultwarden internal port       ______
  qBittorrent container name      ______________________
  qBittorrent WebUI port          18080
  qBittorrent internal path       ______________________  (as the container sees it)
  Media service user (NAS)        svc-media       UID ______
  Backup service user (NAS)       svc-backup      UID ______
  Cert deploy user (NAS)          svc-certdeploy

CERTIFICATE NAMES (as they appear in DSM)
  Local NAS                       ______________________
  Remote NAS                      ______________________
  Third NAS                       ______________________

HARDWARE
  Mac mini macOS version          ______________________
  Mac mini free space             ______ GB  (budget ~100 GB)
  NAS local model / DSM           ______________________
  NAS remote model / DSM          ______________________
  NAS third model / DSM           ______________________
```

## 0.2 Make it machine-readable

Scripts in later phases source this file rather than embedding values.

```bash
sudo mkdir -p /opt/homelab/config
sudo tee /opt/homelab/config/inventory.env > /dev/null <<'EOF'
# Deployment inventory — single source of truth. No secrets in this file.
DOMAIN="brennbach.de"
ADMIN_EMAIL="CHANGE_ME"

MAC_TS_IP="CHANGE_ME"
NAS_LOCAL_TS_IP="CHANGE_ME"
NAS_REMOTE_TS_IP="CHANGE_ME"
NAS_THIRD_TS_IP="CHANGE_ME"

NAS_LOCAL_LAN_IP="CHANGE_ME"
LOCAL_SUBNET="CHANGE_ME/24"

HL_BASE="/opt/homelab"
HL_CONFIG="${HL_BASE}/config"
HL_STATE="${HL_BASE}/state"
HL_LOGS="${HL_BASE}/logs"
HL_SCRIPTS="${HL_BASE}/scripts"
HL_MNT_MEDIA="${HL_BASE}/mnt/media"
HL_MNT_BACKUP="${HL_BASE}/mnt/backup"

SVC_USER="_homelab"
SVC_UID="CHANGE_ME"
BACKUP_USER="_homelabbk"
BACKUP_UID="CHANGE_ME"

NAS_MEDIA_EXPORT="/volume1/CHANGE_ME"
NAS_BACKUP_EXPORT="/volume1/CHANGE_ME"
QBIT_PORT="18080"
EOF

sudo chmod 0644 /opt/homelab/config/inventory.env
```

Secrets (IONOS key, service passwords) go in Vaultwarden and are delivered to daemons through their LaunchDaemon environment (§9.4) — never into this file, which is backed up and eventually version-controlled.

---

# §1 Proof Tests

**Run these before building anything.** Each tests an assumption that, if false, changes the design. Record every result — later phases reference them.

| # | Assumption | If it fails |
| --- | --- | --- |
| 1.2 | Mobile devices can enroll with an auth key | ADR-001 shifts to human identities (§3) |
| 1.3 | VideoToolbox works without a GUI login | Jellyfin alone needs auto-login |
| 1.4 | IONOS DNS API accepts programmatic writes | Certificate automation impossible; stop |
| 1.5 | Arr apps run natively, headless, on Apple Silicon | Reopen the no-Docker decision deliberately |
| 1.6 | Cross-site NFS is usable | Remote library excluded (ADR-007) |

## 1.2 ✅ COMPLETE — Mobile enrollment proof test

**Result, 2026-08-31 (iPhone, current App Store build):** the app offers **no auth-key entry**. Sign-in requires an **email address**, a **passkey**, or an existing third-party account (Google / Apple / …). A **QR-code** option is also present but was not identified.

**Consequences, both settled:**

1. **Auth-key enrollment for personal devices is unavailable.** The tagged-personal-device compromise (§3.2) is therefore ruled out by evidence, not preference. ADR-001 resolves to **Model A — human identities**.
2. **A third-party account may not be required after all.** The "email address" option is likely Tailscale's own passwordless sign-in. If so, family members need no Google or Apple account — which serves the stated goal better than the chosen Apple provider. Confirm before enrollment (§3.1.1); changing later means re-enrolling every personal device.

Still outstanding from this test:

- [ ] Identify what the **QR-code** option does — likely a device-to-device sign-in handoff, but do not rely on it unidentified
- [ ] Confirm whether **email sign-in** creates a Tailscale-only identity with no third-party account
- [ ] Test **reauthentication** when a personal device's key expires (§1.2b)
- [ ] Desktop client, if desktop access is required

### 1.2b Reauthentication — still required

Initial sign-in working proves little; what matters is what happens when a key expires months later.

1. In the console, expire one personal device's key deliberately.
2. Observe what the phone shows. Can the user recover unaided?
3. Record how many taps it takes and whether a browser is involved.

```text
Reauth flow:      ______________________
Unaided by a non-technical user:  yes / no
Date tested:      __________
```

Personal devices retain key expiry by design (§4.4), so this flow **will** occur roughly twice a year for every family member. If it is painful, that is worth knowing before rollout, not after.

<details>
<summary>Original test procedure, retained for the desktop client and future app versions</summary>

**This was the most consequential unknown in the design.** The tutorial previously assumed family members could paste an auth key into the Tailscale mobile app and join without any identity-provider account. That is **not established behaviour** for currently shipping app versions and must be demonstrated.

### What to test

On at least **one iPhone or iPad**, and **one desktop client** if desktop access is required:

**A. Initial enrollment**

1. Generate a single-use, pre-approved auth key in the admin console.
2. Install the current Tailscale app from the App Store.
3. Open it and look for an auth-key path. Record the exact menu wording and where it sits — or record that no such option exists.
4. If enrollment succeeds, record the app version and the exact sequence.

**B. Reauthentication — the part usually forgotten**

Initial enrollment succeeding proves little on its own. What matters is what happens months later:

1. In the admin console, note the device's key expiry state.
2. Force the situation: either set a short expiry, or use the console's option to expire the device key now.
3. Observe what the phone shows. Can the user recover **without** an identity-provider login? Does it demand a browser sign-in?
4. Record the answer.

**C. Practical family workflow**

- Can the key be delivered securely (not by unencrypted messaging)?
- Can a non-technical family member complete it unaided?
- What does the app show if it drops off the tailnet?

### Record the result

```text
App version tested:          ______________________
Auth-key enrollment:         NOT AVAILABLE (iOS, 2026-08-31)
Exact menu path:             n/a
Reauth without IdP login:    ______________________
Non-technical viable:        ______________________
Desktop client result:       ______________________
```

Do not write screenshots or menu names into this document until they come from the versions you actually tested.

</details>

## 1.3 ⚠️ PROOF — VideoToolbox without a GUI session

Does Jellyfin's hardware transcoding work from a LaunchDaemon when nobody is logged in? NO

Run this after §5 creates the service account and daemon, but treat it as a proof test whose outcome is recorded here.

1. Jellyfin running as a LaunchDaemon under the service account (§10).
2. Hardware acceleration set to Video Toolbox.
3. **Log out completely** — return to the macOS login window.
4. From another device, force a transcode by lowering client quality.
5. Log back in and check:

```bash
ps aux | grep -i ffmpeg | grep -i videotoolbox
```

| Result | Consequence |
| --- | --- |
| `videotoolbox` present, playback smooth | Fully headless; no auto-login anywhere |
| Transcode runs without `videotoolbox` | Software fallback — enable auto-login for Jellyfin's sake only |
| Jellyfin unreachable after logout | Daemon misconfigured — revisit §5.3 |

```text
Result: VideoToolbox needs a logged in User (active Display user). Even fast switching breaks the HardwareAcceleration. But simply autologging in (already implemented) works perfectly  Date: 08-09-2026
```

Note this concerns **VideoToolbox specifically**, not LaunchDaemons in general. A LaunchDaemon with a `UserName` runs at boot without any login; only this particular framework is in question.

## 1.4 ⚠️ PROOF — IONOS DNS API write access

Everything in §9 depends on this. Prove it before proceeding.

```bash
export IONOS_KEY="<prefix>.<secret>"

# List zones and find the id for the domain
curl -s -X GET "https://api.hosting.ionos.com/dns/v1/zones" \
  -H "X-API-Key: ${IONOS_KEY}" -H "Accept: application/json" \
  | python3 -m json.tool

export ZONE_ID="<id from above>"

# Write a test record
curl -s -X PATCH "https://api.hosting.ionos.com/dns/v1/zones/${ZONE_ID}" \
  -H "X-API-Key: ${IONOS_KEY}" -H "Content-Type: application/json" \
  -d '[{"name":"_test.brennbach.de","type":"TXT","content":"proof","ttl":3600,"disabled":false}]'

sleep 30
dig TXT _test.brennbach.de @1.1.1.1 +short     # expect "proof"
```

Delete the record afterwards in the IONOS DNS panel.

⚠️ The API path, header name and payload shape are IONOS-specific and change between versions. If the above fails, consult the [IONOS DNS API documentation](https://developer.hosting.ionos.de/docs/dns) rather than assuming the key is wrong.

```text
Result: pass / fail          Date: __________
```

## 1.5 ⚠️ PROOF — Native Arr applications on Apple Silicon

Do **not** assume a Homebrew cask provides a working system service. For **each** of Sonarr, Radarr and Prowlarr, establish:

| Question | How to check |
| --- | --- |
| Native `arm64` build exists? | `file $(which <app>)` or inspect the app bundle; check the project's download page |
| Runs without GUI login? | Start it as a LaunchDaemon (§11), log out, confirm it still answers |
| Exact state/config path? | Launch with an explicit data argument and confirm files land there |
| Bind address configurable? | Locate `BindAddress` in its config and set it to loopback |
| Works under the service account? | Run as `_homelab`, confirm it can read and write the NFS mount |
| Survives reboot without login? | Reboot, do not log in, confirm it answers |
| Survives an app upgrade? | Upgrade, confirm the daemon definition and data path are intact |
| Does the cask ship a service definition? | `ls /Library/LaunchDaemons /Library/LaunchAgents` after install |

```text
Sonarr:    arm64 __  headless __  data path ______________  bind ______
Radarr:    arm64 __  headless __  data path ______________  bind ______
Prowlarr:  arm64 __  headless __  data path ______________  bind ______
Date: __________
```

If a cask ships no usable service definition, write an explicit LaunchDaemon (§11.3). **Do not fall back to Docker on the Mac** — that would reopen a settled architecture decision, and doing so silently is worse than doing so deliberately.

## 1.6 ⚠️ PROOF — Cross-site NFS on a disposable share

Optional future work (ADR-007). Test on a **throwaway share with throwaway files**, never by moving production media.

On the remote NAS, create a temporary shared folder with a few large test files. Then from the Mac:

| Test | Command / method | Pass criterion |
| --- | --- | --- |
| Mount via tailnet address | `mount -t nfs -o vers=4,resvport <remote-ts-ip>:/volume1/<test> /opt/homelab/mnt/test` | Mounts |
| DSM firewall permits it | Confirm rule for the Mac's tailnet address, port 2049 | Mount survives firewall enable |
| Restricted user permissions | Read as `_homelab` | Can read; cannot reach other shares |
| Reconnect: NAS reboot | Reboot NAS, wait, `ls` the mount | Recovers automatically |
| Reconnect: Mac reboot | Reboot Mac, `ls` without intervention | Recovers automatically |
| Reconnect: WAN drop | Unplug remote WAN 5 min, restore | Recovers without manual remount |
| Sustained read | `dd if=<big file> of=/dev/null bs=1m count=2000` | Record MB/s |
| Rename within export | `time mv` a large file between directories | Sub-second |
| Hardlink within export | `ln` a file, confirm inode shared | Succeeds |
| Direct vs relayed | `tailscale ping <remote-ts-ip>` | Record `direct` or `via DERP` |

```text
Throughput: ______ MB/s     Connection: direct / DERP
Reconnect behaviour: ______________________
Verdict: proceed / exclude remote library
Date: __________
```

**If any reconnect test fails or throughput is unusable**, exclude the remote library. Jellyfin then presents local-NAS media only, and the roughly 1 TB remote collection stays out of scope. Its directory layout is unknown and must not be invented — obtain it from the site owner only if this test passes.

---

# §2 Domain and DNS API

The domain is registered at 1&1, now IONOS. **DNS hosting stays where it is.** No nameserver change, so existing mail and web records cannot be disturbed — you only *add* `_acme-challenge` TXT records.

## 2.1 Survey before touching anything

```bash
whois brennbach.de
dig NS brennbach.de +short
dig A brennbach.de +short
dig AAAA brennbach.de +short
dig MX brennbach.de +short      # if present, mail is in use — leave it alone
```

## 2.2 Obtain account access

Request a sub-user with domain permissions rather than the main password: IONOS `Menu → Account → User Administration`. Failing that, the main login.

## 2.3 Confirm the domain will not lapse

`Menu → Domains & SSL → brennbach.de → Details`

- [ ] Expiry date recorded in §0
- [ ] Auto-renew **on**
- [ ] Payment method valid
- [ ] Calendar reminder set two months before expiry

If the domain lapses, every certificate stops renewing and every internal name stops resolving.

## 2.4 Create the DNS API key

IONOS keeps DNS API keys in a **separate developer portal**: [developer.hosting.ionos.de](https://developer.hosting.ionos.de/) → DNS API → create key.

You receive a public prefix and a secret. **The secret is shown once.** Store both in Vaultwarden immediately, then run the §1.4 proof test.

## 2.5 Publish a CAA record

Restricts issuance to one certificate authority.

`Menu → Domains & SSL → brennbach.de → DNS → Add record`

```text
Type: CAA    Name: @    Flags: 0    Tag: issue    Value: letsencrypt.org
```

```bash
dig CAA brennbach.de +short
```

## 2.6 Keep the public zone empty

Create **no** public A or AAAA records for internal services. Verified in §14.3.

---

# §3 Identity Model Decision (ADR-001)

Resolve this after §1.2, before enrolling anything. Both models are documented; the decision is recorded in the architecture document.

## 3.1 Model A — Managed Tailscale with human identities

**Structure**

- Infrastructure (Mac mini, each NAS) uses **tags** and single-use auth keys.
- Personal phones and laptops keep their **human user identity**.
- People are collected into `group:family` by authenticated email address.

**Identity provider: Apple** (recorded in ADR-001). Of the mainstream options — Google, Microsoft, GitHub, Apple — all are US-based, and family members most likely already hold Apple IDs, so no new account is needed.

### 3.1.1 ⚠️ Check the email / passkey option before enrolling anyone

The §1.2 test showed the app also offers sign-in by **email address or passkey**. If that is Tailscale's own passwordless sign-in, it means **no third-party account at all** — materially closer to the stated goal than Apple.

Check before the first family member enrolls:

- [ ] Does "email" create a Tailscale-native identity, or is it a lookup that still redirects to a third-party provider?
- [ ] Does passkey sign-in work on iOS, Android and macOS alike?
- [ ] What is the account-recovery path if the passkey device is lost?
- [ ] What does the QR-code option do?

```text
Email sign-in is third-party-free:  yes / no
Decision confirmed / revised to:    ______________________
Date: __________
```

**Switching identity provider later means re-enrolling every personal device.** Ten minutes of checking now avoids that.

⚠️ **PROOF required:** a **custom self-hosted OIDC provider** (Authentik, Keycloak, Authelia) may be supportable, giving genuinely self-hosted human identity while keeping the managed control plane. **Do not assume this is available on a free plan or without added complexity.** Before relying on it, confirm:

- [ ] Which Tailscale plan exposes custom OIDC, and its cost
- [ ] Whether the OIDC provider must be publicly reachable (it usually must, reintroducing a public service — the same burden Headscale carries)
- [ ] Mobile client behaviour with a custom provider
- [ ] What happens to sign-in when the OIDC host is down

```text
Custom OIDC available on our plan?  yes / no      Cost: ______
Requires public exposure?           yes / no
Date checked: __________
```

**Dependencies:** Tailscale's control plane and coordination service; an identity provider; official clients and app stores; public DERP relays when direct connection fails.

**Privacy:** Tailscale sees device names, public keys, IP addresses and connection metadata. It does **not** see traffic content — WireGuard is end-to-end encrypted between peers.

## 3.2 Why not per-person device tags — now moot

§1.2 established that the iOS app offers no auth-key path, so this compromise is **unavailable regardless of preference**. Retained because the reasoning still applies to desktop clients, where auth keys do work:

Tagging a personal phone or laptop looks like a shortcut around identity providers. It has real costs:

- **Tagging removes the device's user identity.** The tailnet can no longer say who is using it.
- **Tags are machine identities.** Using them for people misrepresents the model and makes policy harder to reason about as the family grows.
- **Tagged devices lose ordinary key expiry**, so a lost phone stays valid until you notice and revoke it.
- **Every new device needs an admin-issued key**, making you the bottleneck.

Ruled out for mobile by §1.2. Do not reintroduce it for desktop clients without recording the decision.

## 3.3 Model B — Headscale: sober feasibility assessment

Headscale is an open-source reimplementation of the coordination server, used with official clients. It is **not a drop-in replacement**, and it does not remove every outside dependency.

### What operating it actually requires

| Area | Requirement |
| --- | --- |
| Reachability | A coordination server every device can reach, from any network, at any time |
| Public exposure | Normally public HTTPS on TCP 443 — the one thing this architecture otherwise avoids |
| Domain and TLS | A public hostname and a renewing certificate from a public CA |
| Hosting | Either a home host (fails when the home site fails) or a VPS (a new external dependency and cost) |
| Lifecycle | Updates tracking upstream Tailscale protocol changes, backups of the control database, monitoring, and a rehearsed disaster recovery |
| Security | A public, internet-facing, security-sensitive service that you now own |

### Client support

| Platform | Support | Notes |
| --- | --- | --- |
| macOS | Official client with a custom login server | Setup differs by distribution channel |
| Windows | Official client | Registry or CLI configuration to point at the server |
| Android | Official client | Custom server support has historically required extra steps |
| iOS | Official client | ⚠️ **PROOF** — custom login server support is the most constrained platform; verify before committing |
| Synology | Official package | ⚠️ **PROOF** — verify the package accepts a custom login server |

⚠️ **PROOF:** the exact mobile enrollment experience under Headscale must be tested on real devices before choosing this model. Do not assume parity with managed Tailscale.

### Identity

Headscale offers pre-authentication keys and CLI-created users. Neither is a true authenticated human identity. Obtaining that requires **also** running a self-hosted OIDC provider — a second public service to operate, doubling the burden.

### Policy

Headscale implements an access-policy language similar to Tailscale ACLs, but **feature parity is not guaranteed** and newer constructs may be missing or behave differently. Any policy in this document must be re-validated against the Headscale version in use.

### DERP

Headscale does not run relays. You either continue using **public Tailscale DERP relays** — an external dependency that contradicts the motivation for self-hosting — or operate your own relay, adding a third public service.

### Failure behaviour

| Situation | Effect |
| --- | --- |
| Headscale down, peers already connected | Existing direct connections generally continue |
| Device changes network (Wi-Fi → mobile) | Needs the coordinator to re-establish; likely fails while it is down |
| New device enrollment | Impossible |
| Key rotation or expiry during outage | Devices may drop off and cannot rejoin |
| Home site down, Headscale hosted there | Remote access to everything is lost, including the means to fix it |

**Administration recovery** must be answered before adoption: if the home site, the domain, the TLS certificate or the Headscale host fails, how do you regain control? Realistically this means an out-of-band path — physical access, or hosting the control plane away from the services it controls.

### Honest summary

Headscale removes the managed control plane. It does **not** remove: official clients, app stores, a public certificate authority, DNS, likely a VPS, and possibly public DERP relays. It converts a managed dependency into an operational burden.

**Recommend Headscale only if the owner explicitly accepts operating a small, public, security-sensitive control-plane service — including its updates, backups, monitoring and disaster recovery.** Otherwise Model A.

## 3.4 Record the decision

Enter it in ADR-001 in the architecture document, with the date and the §1.2 proof-test result that informed it.

---

# §4 Tailnet Foundation and Enrollment

## 4.1 Create the tailnet and secure the admin account

Sign up with the administrator account only. Then:

- [ ] MFA enabled on the identity provider
- [ ] Recovery codes stored offline (§18)
- [ ] Strong unique password in Vaultwarden

## 4.2 Policy skeleton — infrastructure tags and a people group

Tailscale now recommends **Grants** for new deployments; legacy `acls` remain supported. Both are given; use Grants unless the console rejects them.

⚠️ **PROOF:** confirm which syntax the console accepts before writing the full policy, and use the console's **Preview** to see exactly which devices gain and lose access.

**Grants form:**

```json
{
  "tagOwners": {
    "tag:mac":        ["autogroup:admin"],
    "tag:nas-local":  ["autogroup:admin"],
    "tag:nas-remote": ["autogroup:admin"],
    "tag:nas-third":  ["autogroup:admin"]
  },
  "groups": {
    "group:family": ["you@example.com", "person2@example.com", "person3@example.com"],
    "group:admins": ["you@example.com"]
  },
  "grants": [
    {
      "src": ["group:family"],
      "dst": ["tag:mac"],
      "ip":  ["tcp:443", "udp:53", "tcp:53"]
    },
    {
      "src": ["group:family"],
      "dst": ["tag:nas-local"],
      "ip":  ["tcp:443", "tcp:445"]
    },
    {
      "src": ["group:admins"],
      "dst": ["tag:nas-remote", "tag:nas-third"],
      "ip":  ["tcp:443"]
    },
    {
      "src": ["group:admins"],
      "dst": ["tag:mac"],
      "ip":  ["tcp:22"]
    },
    {
      "src": ["tag:mac"],
      "dst": ["tag:nas-local"],
      "ip":  ["tcp:5001", "tcp:2049", "tcp:18080"]
    },
    {
      "src": ["tag:mac"],
      "dst": ["tag:nas-remote", "tag:nas-third"],
      "ip":  ["tcp:5001"]
    }
  ]
}
```

**Legacy ACL equivalent**, if Grants are unavailable:

```json
{
  "acls": [
    { "action": "accept", "src": ["group:family"],
      "dst": ["tag:mac:443", "tag:mac:53", "tag:nas-local:443", "tag:nas-local:445"] },
    { "action": "accept", "src": ["group:admins"],
      "dst": ["tag:nas-remote:443", "tag:nas-third:443", "tag:mac:22"] },
    { "action": "accept", "src": ["tag:mac"],
      "dst": ["tag:nas-local:5001", "tag:nas-local:2049", "tag:nas-local:18080",
              "tag:nas-remote:5001", "tag:nas-third:5001"] }
  ]
}
```

Notes that matter:

- Once a policy exists, **everything not listed is denied**.
- DNS to the Mac must stay open to all family members, or name resolution breaks for everyone.
- Only the Mac reaches NFS (2049), qBittorrent (18080) and DSM (5001).
- Family devices reach **443** (DS file and every web service) and **445** (SMB for Finder / iOS Files) — see ADR-005.
- Add per-person grants for personal NAS access as needed; the skeleton grants shared services only.

Refine this in §13 once real addresses exist. Leave the policy permissive while building if you prefer, but **do not skip §13**.

## 4.3 Enroll infrastructure with tagged auth keys

Generate one single-use, pre-approved key per host, tagged appropriately.

Synology (per NAS): install the Tailscale package from Package Center, then over SSH:

```bash
sudo tailscale up --auth-key=<key> --advertise-tags=tag:nas-local
tailscale ip -4
```

Mac mini — install the **standalone** package from [pkgs.tailscale.com](https://pkgs.tailscale.com/stable/#macos), not the App Store build (sandboxed, incomplete CLI):

```bash
sudo tailscale up --auth-key=<key> --advertise-tags=tag:mac
tailscale ip -4
```

**Record every address in §0 now.**

## 4.4 Key expiry — different rules per device class

| Device class | Expiry | Reason |
| --- | --- | --- |
| Infrastructure (tagged) | **Disabled** | Nobody is present to reauthenticate a headless server |
| Personal devices (user identity) | **Left enabled** | The owner is present and can reauthenticate |

⚠️ **PROOF:** tagged devices may already be exempt from expiry by default. Confirm each server's state in `Machines → <device>` rather than assuming, and disable expiry explicitly where the console offers it.

There is no automatic device-key renewal, and this is not an oversight: renewal means re-proving identity, which needs an interactive login or an auth key, and auth keys themselves expire. Scripting it relocates the manual step rather than removing it.

**Trade-off recorded:** a compromised infrastructure node stays valid until revoked. Mitigated by §4.5.

## 4.5 Revocation and lost devices

Write this down before you need it (see also §18).

**Lost or stolen personal device:**

1. Admin console → `Machines` → the device → **Remove** (immediate; deletes its key)
2. If it held admin credentials, rotate them in Vaultwarden
3. If it had SSH access to the Mac, remove that device's public key from `authorized_keys` (§5.5)
4. Confirm the device disappears from `Machines`

**Compromised infrastructure host:**

1. Remove the device from the console
2. Rotate any auth keys that could re-enroll it
3. Rebuild before re-enrolling with a fresh key

**Departing family member:**

1. Remove them from `group:family` in the policy
2. Remove their devices
3. Remove their identity from the identity provider or the users list

## 4.6 Connectivity check

```bash
tailscale status
tailscale ping <nas-remote-ts-ip>
```

Record `direct` or `via DERP` per link in §0. Relayed links are a performance issue, not a failure (§17).

## 4.7 IPv6 — check, do not blindly enable

Direct IPv6 is the preferred fix for relayed connections. German cable connections are commonly DS-Lite (no public IPv4) with IPv6 already enabled.

```bash
curl -6 -s https://ifconfig.co || echo "no IPv6"
tailscale netcheck
```

If `netcheck` reports IPv6 available and links are `direct`, nothing to do.

⚠️ **Security trade-off — do not enable reflexively.** UPnP, NAT-PMP and PCP let any host on the LAN open inbound router pinholes without review. They are a genuine attack-surface increase, not a harmless default.

- **Preferred:** working direct IPv6, with these left **off**.
- **Only if** direct connectivity is otherwise unachievable and relayed performance is unacceptable: enable, record the decision and date, and re-verify §14 afterwards.

```text
IPv6 available: yes / no    Links direct: yes / no
UPnP/NAT-PMP enabled: no / yes (reason: ______________  date: ________)
```

---

# §5 Mac mini — Service Account, Daemons, SSH

## 5.1 Why a service account and absolute paths

Running services as root while using shell shorthand for home directories resolves those paths against `/var/root`, so state and backups land somewhere other than intended — silently. Every path below is absolute, and every daemon names the account it runs as.

**A LaunchDaemon with a `UserName` key starts at boot, in the background, as that user, with no login required.** Naming a non-root service account does not reintroduce a GUI dependency. Only VideoToolbox is in question (§1.3), and that is a framework-specific matter, not a `launchd` one.

## 5.2 Create the service accounts

Two accounts: one for services, one for backups, so applications cannot delete their own backup history.

```bash
# Find free UIDs
dscl . -list /Users UniqueID | sort -k2 -n | tail -5
```

Pick two unused IDs (e.g. 550, 551) and record them in §0. **These must match the NAS service users' UIDs (§6.2)** because NFSv4 with `sys` security maps by numeric ID.

```bash
# --- service account ---
sudo dscl . -create /Groups/_homelab PrimaryGroupID 550
sudo dscl . -create /Users/_homelab UserShell /usr/bin/false
sudo dscl . -create /Users/_homelab RealName "Homelab Service"
sudo dscl . -create /Users/_homelab UniqueID 550
sudo dscl . -create /Users/_homelab PrimaryGroupID 550
sudo dscl . -create /Users/_homelab NFSHomeDirectory /opt/homelab
sudo dscl . -create /Users/_homelab IsHidden 1

# --- backup account ---
sudo dscl . -create /Groups/_homelabbk PrimaryGroupID 551
sudo dscl . -create /Users/_homelabbk UserShell /usr/bin/false
sudo dscl . -create /Users/_homelabbk RealName "Homelab Backup"
sudo dscl . -create /Users/_homelabbk UniqueID 551
sudo dscl . -create /Users/_homelabbk PrimaryGroupID 551
sudo dscl . -create /Users/_homelabbk NFSHomeDirectory /opt/homelab-backup
sudo dscl . -create /Users/_homelabbk IsHidden 1
```

Neither has a password and both use `/usr/bin/false` as a shell, so neither can log in interactively.

## 5.3 Create the directory tree

```bash
sudo mkdir -p /opt/homelab/{config,state,logs,scripts,mnt/media,mnt/backup}
sudo mkdir -p /opt/homelab/state/{jellyfin,jellyfin-cache,sonarr,radarr,prowlarr,caddy}

sudo chown -R _homelab:_homelab /opt/homelab
sudo chmod 0750 /opt/homelab
sudo chmod 0700 /opt/homelab/config          # may hold credential files
sudo chmod 0755 /opt/homelab/logs

# backup mount owned by the backup identity only
sudo chown _homelabbk:_homelabbk /opt/homelab/mnt/backup
sudo chmod 0750 /opt/homelab/mnt/backup
```

## 5.4 LaunchDaemon template

Every service uses this shape. Replace the bracketed parts.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>              <string>de.brennbach.SERVICE</string>
  <key>UserName</key>           <string>_homelab</string>
  <key>GroupName</key>          <string>_homelab</string>
  <key>ProgramArguments</key>
  <array>
    <string>/absolute/path/to/executable</string>
    <string>--absolute-argument</string>
  </array>
  <key>WorkingDirectory</key>   <string>/opt/homelab</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>             <string>/opt/homelab</string>
  </dict>
  <key>RunAtLoad</key>          <true/>
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>StandardOutPath</key>    <string>/opt/homelab/logs/SERVICE.out.log</string>
  <key>StandardErrorPath</key>  <string>/opt/homelab/logs/SERVICE.err.log</string>
</dict>
</plist>
```

Required for every plist:

```bash
sudo chown root:wheel /Library/LaunchDaemons/de.brennbach.SERVICE.plist
sudo chmod 0644       /Library/LaunchDaemons/de.brennbach.SERVICE.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/de.brennbach.SERVICE.plist
sudo launchctl print system/de.brennbach.SERVICE | head -20
```

⚠️ `launchctl` refuses plists that are not root-owned or are group/world-writable. A plist carrying a secret in `EnvironmentVariables` is the one exception — see §9.4 for how that is handled.

To reload after editing:

```bash
sudo launchctl bootout system/de.brennbach.SERVICE
sudo launchctl bootstrap system /Library/LaunchDaemons/de.brennbach.SERVICE.plist
```

## 5.5 SSH — keys generated on clients, never on the server

**Do not generate the administration private key on the Mac and copy it out.** A private key must exist only on the device that uses it. Copying one multiplies the places it can leak and makes revoking a single device impossible.

Enable Remote Login: `System Settings → General → Sharing → Remote Login → On`, administrators only.

**On each administrator client** (laptop, phone SSH app, second machine) generate its own key:

```bash
# On the CLIENT
ssh-keygen -t ed25519 -C "daniel-macbook-2026-08"
ssh-copy-id -i ~/.ssh/id_ed25519.pub <admin-user>@<mac-tailnet-ip>
```

The comment identifies the device, so `authorized_keys` remains auditable:

```text
ssh-ed25519 AAAA... daniel-macbook-2026-08
ssh-ed25519 AAAA... daniel-iphone-termius-2026-08
```

Harden `/etc/ssh/sshd_config`:

```text
PasswordAuthentication no
ChallengeResponseAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
```

```bash
sudo launchctl kickstart -k system/com.openssh.sshd
```

**Daemon test — valid now, but not proof of remote administration:**

```bash
ssh localhost 'uname -a'                                    # key auth works
ssh -o PreferredAuthentications=password \
    -o PubkeyAuthentication=no localhost                    # must be REJECTED
```

**Remote test — required before relying on SSH:**

```bash
# From a genuinely different device on the tailnet
ssh <admin-user>@<mac-tailnet-ip> 'hostname; uptime'
```

```text
Remote SSH verified from: ______________  Date: __________
```

Until that line is filled in, treat remote administration as unproven and keep physical access available.

**Revoking a lost device:** delete its line from `~/.ssh/authorized_keys`, remove the device from the tailnet (§4.5), then confirm the key no longer works.

**Break-glass:** physical keyboard and display on the Mac mini. Recorded in §18. This is the path when the tailnet, DNS or SSH is unavailable.

## 5.6 Power and boot behaviour

```bash
sudo pmset -a sleep 0
sudo pmset -a disablesleep 1
sudo pmset -a autorestart 1
sudo pmset -a womp 1
pmset -g
```

FileVault stays **off** so daemons start after an unattended reboot (accepted trade-off; physical access is outside the threat model). Even so, keep secrets that need not be on the Mac off it — only the certificate credential must live here (§9.4).

## 5.7 Verify

- [ ] `id _homelab` and `id _homelabbk` return the recorded UIDs
- [ ] `/opt/homelab` tree exists with correct ownership
- [ ] `ssh localhost` succeeds by key; password auth rejected
- [ ] Remote SSH — recorded above, or explicitly deferred
- [ ] `pmset -g` shows sleep disabled

---

# §6 NAS Service Identities and NFS

## 6.1 Principle

No privileged mapping. Each NAS gets dedicated restricted users with only the access their role needs, and media applications cannot touch backups.

| NAS user | Purpose | Access |
| --- | --- | --- |
| `svc-media` | Read media, write downloads, import and hardlink | Media shared folder only |
| `svc-backup` | Receive Mac backups | Backup shared folder only |
| `svc-certdeploy` | Install renewed certificates | DSM certificate store only |

## 6.2 Create the NAS users and match UIDs

`Control Panel → User & Group → Create` — for each: no DSM applications, no home service, and access to exactly one shared folder.

```bash
# On the NAS, over SSH — record these in §0
sudo synouser --get svc-media   | grep -i uid
sudo synouser --get svc-backup  | grep -i uid
```

⚠️ **NFSv4 with `sys` security maps by numeric UID/GID.** The Mac's `_homelab` UID must equal the NAS's `svc-media` UID, and `_homelabbk` must equal `svc-backup`. If they differ, either recreate the macOS accounts with matching IDs (§5.2) or adjust on the NAS. Verify:

```text
NAS svc-media  UID ______  ==  Mac _homelab   UID ______
NAS svc-backup UID ______  ==  Mac _homelabbk UID ______
```

## 6.3 Shared folder layout

Media must live in its **own top-level shared folder**, not inside the folder holding container data. NFS exports are granted per shared folder, so exporting it beside Vaultwarden's data would hand the Mac read-write access to the vault's files.

```text
/volume1/<media-share>/
├── downloads/completed/<Category>/     ← qBittorrent writes here
└── media/{movies,series}/              ← curated library

/volume1/<backup-share>/                ← separate share, separate identity
└── mac/
```

Set folder ownership so `svc-media` can read, write, rename and hardlink within the media share, and has **no rights at all** on the backup share. Grant `svc-backup` the inverse.

## 6.4 NFS exports without privileged mapping

`Control Panel → File Services → NFS` → enable, NFSv4.1 on.

Then per shared folder, `Edit → NFS Permissions → Create`:

| Setting | Media share | Backup share |
| --- | --- | --- |
| Hostname or IP | Mac tailnet address | Mac tailnet address |
| Privilege | Read/Write | Read/Write |
| Squash | **No mapping** | **No mapping** |
| Security | sys | sys |

**"No mapping"** passes client UIDs through so NAS file permissions apply. `Map all users to admin` is removed deliberately — it grants every NFS client administrative rights on the export.

## 6.5 Mount on the Mac

```bash
sudo mount -t nfs -o vers=4,resvport \
  <nas-local-ts-ip>:/volume1/<media-share> /opt/homelab/mnt/media
```

Persist with `autofs`, which remounts after network interruptions:

```bash
echo '/opt/homelab/mnt/media -fstype=nfs,vers=4,resvport nfs://<nas-ts-ip>:/volume1/<media-share>' \
  | sudo tee -a /etc/auto_nfs
echo '/opt/homelab/mnt/backup -fstype=nfs,vers=4,resvport nfs://<nas-ts-ip>:/volume1/<backup-share>' \
  | sudo tee -a /etc/auto_nfs
echo '/-  auto_nfs' | sudo tee -a /etc/auto_master
sudo automount -vc
```

## 6.6 Permissions test — must pass before proceeding

Prove the service identity can do its job and nothing more.

```bash
# --- Positive: media identity can work ---
sudo -u _homelab touch /opt/homelab/mnt/media/downloads/completed/.probe
sudo -u _homelab mv /opt/homelab/mnt/media/downloads/completed/.probe \
                    /opt/homelab/mnt/media/media/.probe          # rename: must succeed
sudo -u _homelab ln  /opt/homelab/mnt/media/media/.probe \
                     /opt/homelab/mnt/media/media/.probe2        # hardlink: must succeed
sudo -u _homelab rm  /opt/homelab/mnt/media/media/.probe*

# --- Negative: media identity must NOT reach anything else ---
sudo -u _homelab ls /opt/homelab/mnt/backup            # must FAIL — backups are isolated
```

Then from the NAS side, confirm the exported shares are the only ones reachable and that Vaultwarden's data path is not within any export:

```bash
# On the NAS
sudo exportfs -v          # or inspect /etc/exports — vault path must not appear
```

| Test | Expected |
| --- | --- |
| `svc-media` renames within media share | ✅ succeeds |
| `svc-media` creates a hardlink | ✅ succeeds |
| `svc-media` reads the backup share | ❌ denied |
| `svc-media` reads Vaultwarden data | ❌ not exported at all |
| `svc-media` reads DSM administration data | ❌ denied |
| `svc-media` reads unrelated user folders | ❌ denied |
| `svc-backup` writes to the backup share | ✅ succeeds |
| `svc-backup` writes to the media share | ❌ denied |

```text
Permissions test passed: __________  Date: __________
```

## 6.7 Prove renames are server-side

Determines whether every future import is instant or copies gigabytes.

```bash
sudo -u _homelab dd if=/dev/zero \
  of=/opt/homelab/mnt/media/downloads/completed/testfile bs=1m count=2000

time sudo -u _homelab mv \
  /opt/homelab/mnt/media/downloads/completed/testfile \
  /opt/homelab/mnt/media/media/movies/testfile

sudo -u _homelab rm /opt/homelab/mnt/media/media/movies/testfile
```

Well under a second means a server-side rename. Tens of seconds means the paths are on different filesystems — fix before §11.

---

# §7 dnsmasq — Exact-Host Resolution

## 7.1 DNS maps names to addresses, never to ports

Two names on one host resolve to the same address because they *are* the same machine. The browser connects to port 443 and sends an HTTP **Host header**; the reverse proxy reads it and selects the backend.

```text
photos.<user>.brennbach.de ─┐                       ┌─ Host: photos.* → Photos app
                            ├─▶ <nas-ts-ip>:443 ────┤
nas.<user>.brennbach.de ────┘   DSM reverse proxy   └─ Host: nas.*    → DSM
```

The name-to-port mapping therefore lives in §9.3 (Caddy) and §12.3 (DSM), never in DNS.

## 7.2 Exact records, not prefix matching

The architecture states every hostname is registered explicitly with no wildcards. dnsmasq's `address=/name/ip` **also matches every subdomain beneath that name**, which contradicts that. Use `host-record`, which matches the exact name only.

```bash
sudo tee /opt/homelab/config/brennbach.conf > /dev/null <<'EOF'
# Exact host records only. host-record matches the exact name;
# address=/name/ip would also answer for every subdomain beneath it.

# --- Mac mini ---
host-record=jellyfin.brennbach.de,MAC_TS_IP
host-record=sonarr.brennbach.de,MAC_TS_IP
host-record=radarr.brennbach.de,MAC_TS_IP
host-record=prowlarr.brennbach.de,MAC_TS_IP

# --- Local NAS ---
host-record=vault.brennbach.de,NAS_LOCAL_TS_IP
host-record=nas.brennbach.de,NAS_LOCAL_TS_IP
host-record=photos.<user1>.brennbach.de,NAS_LOCAL_TS_IP

# --- Remote NAS ---
host-record=photos.<user2>.brennbach.de,NAS_REMOTE_TS_IP
host-record=nas.<user2>.brennbach.de,NAS_REMOTE_TS_IP

# --- Third NAS ---
host-record=photos.<user3>.brennbach.de,NAS_THIRD_TS_IP
host-record=nas.<user3>.brennbach.de,NAS_THIRD_TS_IP
EOF
```

Substitute real addresses from §0. `files.brennbach.de` is deliberately absent — see §12.3.

## 7.3 Bind only where needed

```bash
sudo tee -a /opt/homelab/config/dnsmasq.conf > /dev/null <<'EOF'
conf-dir=/opt/homelab/config/dnsmasq.d/,*.conf

# Serve loopback and the tailnet address only — not every interface
listen-address=127.0.0.1
listen-address=MAC_TS_IP
bind-dynamic

port=53
server=9.9.9.9
server=149.112.112.112
EOF
```

`bind-dynamic` rather than `bind-interfaces`: the tailnet interface may not exist yet at boot, and `bind-interfaces` fails hard on a missing address while `bind-dynamic` attaches when it appears.

## 7.4 LaunchDaemon

dnsmasq needs port 53 (privileged), so it starts as root and drops privileges itself via its `user=` directive.

```bash
sudo tee -a /opt/homelab/config/dnsmasq.conf > /dev/null <<'EOF'
user=_homelab
group=_homelab
EOF
```

Create `/Library/LaunchDaemons/de.brennbach.dnsmasq.plist` from the §5.4 template with:

- `ProgramArguments`: absolute dnsmasq path, `--keep-in-foreground`, `--conf-file=/opt/homelab/config/dnsmasq.conf`
- **no** `UserName` key (needs root to bind 53; drops privileges via `user=`)
- logs under `/opt/homelab/logs/dnsmasq.*.log`

```bash
sudo lsof -nP -i :53                      # must be empty first
sudo launchctl bootstrap system /Library/LaunchDaemons/de.brennbach.dnsmasq.plist
```

## 7.5 Verify — positive and negative

```bash
# Positive
dig @127.0.0.1 jellyfin.brennbach.de +short          # expect the Mac's tailnet IP
dig @<mac-ts-ip> vault.brennbach.de +short           # from another tailnet device

# NEGATIVE — the point of host-record
dig @127.0.0.1 unexpected.jellyfin.brennbach.de +short   # expect EMPTY / NXDOMAIN
dig @127.0.0.1 notregistered.brennbach.de +short         # expect EMPTY / NXDOMAIN
```

The negative tests are what prove exact-host behaviour. If `unexpected.jellyfin.brennbach.de` returns an address, a prefix-matching directive is still present.

Listener check:

```bash
sudo lsof -nP -iUDP:53 -iTCP:53           # only 127.0.0.1 and the tailnet address
```

---

# §8 Split DNS — Resolution Only

**This phase tests name resolution and nothing else.** Caddy and certificates do not exist yet, so no HTTPS or browser test belongs here. Those live in §9.6.

## 8.1 Configure

Admin console → `DNS → Nameservers → Add nameserver → Custom`:

```text
Nameserver:          <mac tailnet address>
Restrict to domain:  brennbach.de
```

Leave **Override local DNS** off — enabling it routes all DNS for every device through the Mac, so a local outage would break unrelated websites everywhere.

## 8.2 Verify — resolution only

From a second device on the tailnet:

```bash
dig jellyfin.brennbach.de +short          # expect the Mac's tailnet address
dig vault.brennbach.de +short             # expect the local NAS tailnet address
dig google.com +short                     # normal public addresses — proves scoping
dig unexpected.jellyfin.brennbach.de +short   # expect nothing
```

With Tailscale disconnected:

```bash
dig jellyfin.brennbach.de +short          # expect nothing
```

**On a phone without a terminal**, resolution alone cannot be tested directly — and a browser test would fail here for the legitimate reason that no service is listening yet. Defer phone testing to §9.6, where the browser test is meaningful. Android users can install Termux and `pkg install dnsutils` for `dig` if they want the intermediate check.

- [ ] Internal names resolve to tailnet addresses
- [ ] Public names resolve normally
- [ ] Unregistered subdomains do not resolve
- [ ] Internal names fail with Tailscale off

---

# §9 Caddy and TLS

One complete implementation — no "edit the plist or use a wrapper" ambiguity.

## 9.1 Build Caddy with the IONOS DNS module

```bash
brew install xcaddy
xcaddy build --with github.com/caddy-dns/ionos --output /opt/homelab/bin/caddy
sudo chown root:wheel /opt/homelab/bin/caddy
sudo chmod 0755 /opt/homelab/bin/caddy
```

## 9.2 Verify the module is actually present

Building without error does not prove the module linked.

```bash
/opt/homelab/bin/caddy version
/opt/homelab/bin/caddy list-modules | grep -i ionos      # must print a dns.providers entry
```

If nothing prints, the binary cannot solve DNS-01 and every certificate will fail. Stop and fix.

## 9.3 Caddyfile

⚠️ **PROOF:** the plugin's Caddyfile syntax differs between plugin versions — some take a bare token, others a structured block. Check the [caddy-dns/ionos README](https://github.com/caddy-dns/ionos) for the version you built, and validate (§9.5) before starting the daemon.

```bash
sudo tee /opt/homelab/config/Caddyfile > /dev/null <<'EOF'
{
	email ADMIN_EMAIL
	acme_dns ionos {env.IONOS_API_KEY}
	# Use public resolvers for propagation checks, since our own
	# resolver is authoritative for this zone and will not see the
	# _acme-challenge records published at the registrar.
	resolvers 9.9.9.9 1.1.1.1
}

jellyfin.brennbach.de {
	reverse_proxy 127.0.0.1:8096
}

sonarr.brennbach.de {
	reverse_proxy 127.0.0.1:8989
}

radarr.brennbach.de {
	reverse_proxy 127.0.0.1:7878
}

prowlarr.brennbach.de {
	reverse_proxy 127.0.0.1:9696
}
EOF

sudo chown _homelab:_homelab /opt/homelab/config/Caddyfile
sudo chmod 0640 /opt/homelab/config/Caddyfile
```

Backends are `127.0.0.1` because those applications bind to loopback (§10, §11). Caddy is the only process listening on the tailnet.

## 9.4 Supply the credential without committing it

The IONOS key must reach the daemon. It goes in the LaunchDaemon plist's environment, and the plist is locked down.

```bash
sudo tee /Library/LaunchDaemons/de.brennbach.caddy.plist > /dev/null <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>              <string>de.brennbach.caddy</string>
  <key>ProgramArguments</key>
  <array>
    <string>/opt/homelab/bin/caddy</string>
    <string>run</string>
    <string>--config</string>
    <string>/opt/homelab/config/Caddyfile</string>
  </array>
  <key>WorkingDirectory</key>   <string>/opt/homelab</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>             <string>/opt/homelab</string>
    <key>XDG_DATA_HOME</key>    <string>/opt/homelab/state</string>
    <key>XDG_CONFIG_HOME</key>  <string>/opt/homelab/config</string>
    <key>IONOS_API_KEY</key>    <string>PREFIX.SECRET</string>
  </dict>
  <key>RunAtLoad</key>          <true/>
  <key>KeepAlive</key>
  <dict><key>SuccessfulExit</key><false/></dict>
  <key>StandardOutPath</key>    <string>/opt/homelab/logs/caddy.out.log</string>
  <key>StandardErrorPath</key>  <string>/opt/homelab/logs/caddy.err.log</string>
</dict>
</plist>
EOF

sudo chown root:wheel /Library/LaunchDaemons/de.brennbach.caddy.plist
sudo chmod 0600       /Library/LaunchDaemons/de.brennbach.caddy.plist
```

Notes:

- **Mode 0600** keeps the key unreadable by non-root users. ⚠️ **PROOF:** if `launchctl` refuses to load it at 0600, fall back to 0640 with `root:wheel`; verify the effective mode allows loading while excluding other users.
- **This plist is excluded from backups** (§16.3) because it contains a secret.
- Caddy runs as **root** here in order to bind 443. Running it as `_homelab` requires granting the binary a port-binding capability, which macOS handles less cleanly than Linux; root with a loopback-only backend set is the pragmatic choice. Record this as a deliberate deviation from the service-account rule.
- Certificate state lands in `/opt/homelab/state` via the `XDG_DATA_HOME` override, keeping it out of `/var/root`.

## 9.5 Validate before starting

```bash
sudo /opt/homelab/bin/caddy validate --config /opt/homelab/config/Caddyfile
```

Only after it validates:

```bash
sudo launchctl bootstrap system /Library/LaunchDaemons/de.brennbach.caddy.plist
sudo launchctl print system/de.brennbach.caddy | head -20
tail -f /opt/homelab/logs/caddy.err.log
```

## 9.6 HTTPS and browser tests — the moved tests from §8

Now that a service listens on 443 with a certificate, these are meaningful.

**From the Mac:**

```bash
curl -I https://jellyfin.brennbach.de
openssl s_client -connect <mac-ts-ip>:443 -servername jellyfin.brennbach.de </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

- [ ] Issuer is Let's Encrypt, not a staging CA
- [ ] Expiry roughly 90 days out
- [ ] Subject matches the requested name

**From a phone — browser only, no terminal needed.** This tests DNS, tailnet routing, TLS and the reverse proxy at once:

| Step | Phone state | Open | Expected |
| --- | --- | --- | --- |
| 1 | Mobile data, Tailscale **on** | `https://jellyfin.brennbach.de` | Loads, padlock shown |
| 2 | Mobile data, Tailscale **on** | `https://google.com` | Loads normally |
| 3 | Mobile data, Tailscale **off** | `https://jellyfin.brennbach.de` | Fails — server not found |

Step 3 proves nothing is publicly reachable.

## 9.7 NAS certificates via the ACME client

```bash
curl https://get.acme.sh | sh -s email=<admin-email>
export IONOS_PREFIX="..."   IONOS_SECRET="..."
acme.sh --set-default-ca --server letsencrypt
```

**Staging first** — production failures are rate-limited harshly:

```bash
acme.sh --issue --staging --dns dns_ionos -d vault.brennbach.de -d nas.brennbach.de
```

Then production, one certificate per NAS carrying all of that NAS's names as SANs. Create a restricted `svc-certdeploy` user on each NAS (`administrators` group, no shared-folder access, no applications). ⚠️ MFA on that account breaks automation; leave it off for this one restricted account and constrain it by source address instead, while keeping MFA on every human account.

```bash
acme.sh --deploy -d vault.brennbach.de --deploy-hook synology_dsm \
  --deploy-env SYNO_Hostname=<nas-local-ts-ip> \
  --deploy-env SYNO_Certificate=<cert-name-from-§0>
```

## 9.8 Prove renewal end to end

```bash
acme.sh --renew -d vault.brennbach.de --force
```

If the new certificate reaches DSM, renewal is genuinely automated — this exercises the IONOS API, the DNS challenge and DSM deployment together. **The most valuable single test in this document.**

For Caddy, force renewal by removing its stored certificate and restarting:

```bash
sudo launchctl bootout system/de.brennbach.caddy
sudo mv /opt/homelab/state/caddy/certificates /opt/homelab/state/caddy/certificates.bak
sudo launchctl bootstrap system /Library/LaunchDaemons/de.brennbach.caddy.plist
# confirm reissue in the log, then remove the .bak directory
```

## 9.9 Safe Caddy upgrades

The custom binary is not upgraded by a package manager. Procedure:

```bash
# 1. Keep the current binary
sudo cp /opt/homelab/bin/caddy /opt/homelab/bin/caddy.prev

# 2. Build the new one to a temporary path
xcaddy build --with github.com/caddy-dns/ionos --output /tmp/caddy.new

# 3. Verify the module survived the rebuild
/tmp/caddy.new list-modules | grep -i ionos || echo "MODULE MISSING — do not install"

# 4. Validate the existing config against the new binary
/tmp/caddy.new validate --config /opt/homelab/config/Caddyfile || echo "CONFIG INVALID — do not install"

# 5. Install and restart only if both passed
sudo mv /tmp/caddy.new /opt/homelab/bin/caddy
sudo chown root:wheel /opt/homelab/bin/caddy && sudo chmod 0755 /opt/homelab/bin/caddy
sudo launchctl kickstart -k system/de.brennbach.caddy

# 6. Confirm, or roll back
curl -I https://jellyfin.brennbach.de || \
  { sudo cp /opt/homelab/bin/caddy.prev /opt/homelab/bin/caddy; \
    sudo launchctl kickstart -k system/de.brennbach.caddy; }
```

Steps 3 and 4 are the ones people skip. A plugin that silently fails to link produces a Caddy that starts fine and cannot renew anything — discovered 60 days later.

---

# §10 Jellyfin

## 10.1 Bind to loopback

`Dashboard → Networking`: set the bind address to `127.0.0.1`. Only Caddy should be reachable from the tailnet.

⚠️ **PROOF:** confirm the setting exists and is honoured in your version — verify with §10.4 rather than trusting the UI.

## 10.2 Absolute data paths

Launch with explicit directories so nothing lands in a user home or `/var/root`:

```text
--datadir  /opt/homelab/state/jellyfin
--cachedir /opt/homelab/state/jellyfin-cache
```

The cache directory holds transcodes and grows quickly — it is monitored in §17 against the ~100 GB budget.

## 10.3 LaunchDaemon

From the §5.4 template, with `UserName` `_homelab`, the absolute Jellyfin executable, the two directory arguments above, and logs in `/opt/homelab/logs/`.

```bash
sudo launchctl bootstrap system /Library/LaunchDaemons/de.brennbach.jellyfin.plist
```

## 10.4 Verify listeners

```bash
sudo lsof -nP -iTCP:8096 -sTCP:LISTEN
```

Must show `127.0.0.1:8096`, never `*:8096`. Then from a family device:

```bash
nc -zv <mac-ts-ip> 8096      # must FAIL — only 443 is reachable
```

## 10.5 Libraries and hardware transcoding

Point libraries at `/opt/homelab/mnt/media/media/movies` and `.../series`. The remote-site library is added only if §1.6 passed.

`Dashboard → Playback → Transcoding`: hardware acceleration `Video Toolbox`, hardware decoding and encoding enabled.

Then run the §1.3 proof test and record the result.

---

# §11 Sonarr / Radarr / Prowlarr

Proceed only with §1.5 results in hand.

## 11.1 Install and set data paths

Each accepts an explicit data directory:

```text
/opt/homelab/state/sonarr
/opt/homelab/state/radarr
/opt/homelab/state/prowlarr
```

## 11.2 Bind to loopback

In each application's `config.xml` within its data directory:

```xml
<BindAddress>127.0.0.1</BindAddress>
```

Restart, then verify (§11.5).

## 11.3 LaunchDaemons

⚠️ Do **not** assume the cask installed a usable service definition. Check:

```bash
ls -la /Library/LaunchDaemons /Library/LaunchAgents | grep -i -E 'sonarr|radarr|prowlarr'
```

If it installed a **LaunchAgent**, it waits for a login and is unsuitable — replace it with a LaunchDaemon from the §5.4 template, running as `_homelab` with absolute executable and data paths.

## 11.4 Download client and path mapping

`Settings → Download Clients → Add → qBittorrent`:

```text
Host: <nas-local-tailnet-address>      Port: 18080
```

The tailnet address, so it works from anywhere.

**Remote path mapping** — without it, imports fail with "file not found", because qBittorrent reports container paths while the Arr applications see the NFS mount:

```text
Host:        <nas-local-tailnet-address>
Remote Path: <qBittorrent's internal path, from §0>
Local Path:  /opt/homelab/mnt/media/downloads/completed/
```

Root folders: `/opt/homelab/mnt/media/media/{series,movies}`. Enable **Use Hardlinks instead of Copy** — valid because §6.7 proved single-filesystem semantics.

## 11.5 Verify

```bash
sudo lsof -nP -iTCP:8989 -iTCP:7878 -iTCP:9696 -sTCP:LISTEN   # all 127.0.0.1
```

From a family device — all must fail:

```bash
for p in 8096 8989 7878 9696; do nc -zv <mac-ts-ip> $p; done
```

Then one full cycle: add a title, let it download on the NAS, confirm the import completes in seconds and the file is hardlinked rather than copied (NAS free space must not drop by twice the file size).

---

# §12 NAS Services

## 12.1 Vaultwarden — rename to the new hostname

The container keeps running; only how it is reached changes.

1. **Update `DOMAIN`** in the container's environment to `https://vault.brennbach.de`. Vaultwarden uses this for WebAuthn and generated links — leaving the old value breaks passkeys. Restart the container.
2. **DSM reverse-proxy rule**: source `vault.brennbach.de:443` (HTTPS) → destination the container's local port. Enable HSTS and add the **WebSocket** custom header, without which the UI loads but never updates.
3. **Bind the certificate** from §9.7.
4. **Re-login every client.** Browser extensions and apps store the old server URL; this is manual, per device.

Keep the old name resolving for a few days as a fallback.

## 12.2 DSM web interface

Reverse-proxy rule for `nas.brennbach.de:443` → DSM's local port. Same for each user's `photos` name.

## 12.3 File access — DS file and SMB (ADR-005 decided)

**The `files.brennbach.de` rule is deleted.** It did not do what it appeared to: an HTTP reverse proxy cannot proxy SMB, and a web hostname does not produce a mountable filesystem.

**Decision: keep DS file as the primary path for everyone, and add SMB for Finder and iOS Files.** DS file is what the family already uses, so preserving it matters more than introducing something new.

### 12.3.1 DS file — replacing QuickConnect, no new ports

DS file speaks **DSM's web API**, not SMB. It therefore already works through the reverse proxy serving the `nas` hostname on 443, with the certificate deployed in §9.7. Replacing the QuickConnect ID with the tailnet hostname is the entire change.

In DS file on each device:

| Field | Value |
| --- | --- |
| Address | `nas.<user>.brennbach.de` |
| Port | `443` |
| HTTPS | enabled |
| Account | that person's **DSM account** — never a service account from §6 |

Everything it needs already exists: the reverse-proxy rule (§12.2), the certificate (§9.7), and the family grant to TCP 443 (§4.2). No new port, no new firewall rule, and it works cross-nation.

⚠️ **PROOF — DS file through the reverse proxy.** Synology's apps are usually fine behind a proxy, but confirm before telling the family to switch:

- [ ] Connects and lists directories
- [ ] Download of a large file completes
- [ ] Upload of a large file completes
- [ ] Photo / background upload works, if used
- [ ] Works from the other site, cross-nation
- [ ] Works on mobile data with Tailscale on
- [ ] Reconnects after the phone sleeps

```text
DS file over reverse proxy: works / fails      Date: __________
```

**If it will not work through the proxy**, the fallback is granting family devices TCP 5001 to that NAS and pointing DS file straight at `<nas-tailnet-address>:5001`. That is a deliberate widening of §13.2 — it exposes the DSM login page to every family device — so record it as a decision rather than a quiet fix, and keep MFA mandatory on every DSM human account.

**Migration note:** each device has the QuickConnect ID saved. Changing it is manual, per device, per person. Keep QuickConnect enabled for a few days in parallel, then disable it once everyone has moved — leaving it on indefinitely keeps a Synology-hosted relay path into the NAS that this architecture otherwise removes.

### 12.3.2 SMB — Finder and iOS Files

For mounting the NAS as a filesystem rather than browsing it in an app.

| Aspect | Detail |
| --- | --- |
| Protocol | SMB, TCP 445 |
| macOS | Finder, `Go → Connect to Server`, `smb://<nas-tailnet-address>` |
| iOS / iPadOS | Files app, `Connect to Server`, `smb://<nas-tailnet-address>` |
| Authentication | DSM user account |
| Certificate | Not involved — SMB does not use the web certificate |
| Reverse proxy | **Not involved** |
| Policy | Family grant to TCP 445 (§4.2) |
| Firewall | NAS rule for 445 (§13.2) |

Enable SMB in `Control Panel → File Services → SMB` if it is not already on, and require SMB3 with encryption where the clients support it.

⚠️ **Cross-site expectation.** SMB is chatty and latency-sensitive. Bulk transfer between sites will be acceptable, but **browsing directories with many small files will feel sluggish** — this is the protocol, not the tailnet, and no amount of bandwidth fixes it. Use DS file for routine cross-site access and SMB mainly onsite or for deliberate file operations.

⚠️ **PROOF — SMB over the tailnet:**

- [ ] `smb://<nas-tailnet-address>` mounts in Finder over the tailnet
- [ ] Mounts in iOS Files
- [ ] Reconnects after the Mac or phone sleeps
- [ ] Sustained transfer rate recorded, onsite and cross-site
- [ ] Directory browsing cross-site is tolerable

```text
Onsite: ______ MB/s     Cross-site: ______ MB/s
Cross-site browsing tolerable: yes / no      Date: __________
```

### 12.3.3 Local access is unchanged

Onsite, `smb://<nas-lan-address>` continues to work with **no Tailscale**, governed only by the NAS firewall (§13.2 rule 1). This is deliberate — named access always requires Tailscale, but direct LAN access by address never does.

## 12.4 qBittorrent

Reached by the Arr applications over the tailnet on 18080 (§11.4), and **directly by LAN address and port for trusted devices at that site** — deliberately preserved. No hostname, no reverse proxy, no certificate.

---

# §13 Access Policy and Firewalls

## 13.1 Finalise the tailnet policy

Return to §4.2 and replace placeholders with the real addresses and identities from §0. Use **Preview** before saving.

## 13.2 NAS firewall — least privilege, lockout-safe ordering

⚠️ **Add allow rules first, test each, and only then add the final deny.** Have physical access to the NAS the first time.

Order matters — DSM evaluates top to bottom:

| # | Source | Ports | Purpose |
| --- | --- | --- | --- |
| 1 | Local LAN subnet | All | Onsite direct access — deliberately preserved |
| 2 | **Mac's specific tailnet address** | 2049 | NFS — one host only, not the tailnet range |
| 3 | **Mac's specific tailnet address** | 18080 | qBittorrent API — one host only |
| 4 | **Mac's specific tailnet address** | 5001 | Certificate deployment — one host only |
| 5 | Tailnet range `100.64.0.0/10` | 443 | Family service access (Tailscale policy is the real gate) |
| 6 | Tailnet range `100.64.0.0/10` | 445 | SMB for Finder / iOS Files (ADR-005) |
| 7 | **Deny all** | All | Final rule |

Rules 2–4 pin sensitive ports to a **single address**, so an unrelated tailnet node cannot reach NFS, the torrent API or DSM administration even if the Tailscale policy were misconfigured. Rule 5 is broader because the Tailscale policy already gates who may reach it, and enumerating every family device address in the firewall would break each time a device is added.

Repeat per NAS, omitting rules that do not apply (only the local NAS needs 18080).

## 13.3 Negative tests — one device per role

The policy is not verified until these fail correctly.

**From a family member's device (not an admin):**

| Test | Expected |
| --- | --- |
| `https://jellyfin.brennbach.de` | ✅ loads |
| `https://vault.brennbach.de` | ✅ loads |
| `https://photos.<other-user>.brennbach.de` | ❌ denied |
| DS file at `nas.<their-user>.brennbach.de:443` | ✅ connects and lists files |
| `smb://<their-nas-tailnet-address>` in Finder / Files | ✅ mounts |
| `smb://<another-user-nas-tailnet-address>` | ❌ denied by policy |
| `nc -zv <nas-ts-ip> 5001` | ❌ denied |
| `nc -zv <nas-ts-ip> 2049` | ❌ denied |
| `nc -zv <nas-ts-ip> 18080` | ❌ denied |
| `nc -zv <mac-ts-ip> 8096` | ❌ denied |
| `ssh <mac-ts-ip>` | ❌ denied |

**From an admin device:**

| Test | Expected |
| --- | --- |
| All of the above family tests | ✅ as granted |
| `ssh <admin>@<mac-ts-ip>` | ✅ succeeds |

**From the Mac:**

| Test | Expected |
| --- | --- |
| `ls /opt/homelab/mnt/media` | ✅ NFS still mounted |
| `acme.sh --renew -d vault.brennbach.de --force` | ✅ reaches DSM |
| One Arr import cycle | ✅ qBittorrent reachable |

**From an onsite device without Tailscale:**

| Test | Expected |
| --- | --- |
| `http://<nas-lan-address>:5000` | ✅ DSM reachable on the LAN |
| `http://<nas-lan-address>:18080` | ✅ qBittorrent reachable on the LAN |
| `smb://<nas-lan-address>` | ✅ mounts without Tailscale |
| `https://jellyfin.brennbach.de` | ❌ fails — names require Tailscale by design |

That last row is expected behaviour, not a fault.

```text
Negative tests completed by: ______________  Date: __________
```

---

# §14 Public Exposure Tests

An IPv4-only scan proves little. IPv6 gives every host a globally routable address.

## 14.1 Determine the public addresses

```bash
# On the Mac
curl -4 -s https://ifconfig.co ; echo
curl -6 -s https://ifconfig.co ; echo
ifconfig | grep "inet6" | grep -v "fe80\|::1"      # global IPv6 addresses
```

Repeat on each NAS (DSM → `Control Panel → Network → Network Interface`). Record every global address.

## 14.2 Scan from outside

Run from a device **not** on your network — a laptop tethered to mobile data, with Tailscale **off**.

```bash
# IPv4
nmap -Pn -p 22,80,443,445,2049,5000,5001,8096,8989,18080 <public-ipv4>

# IPv6 — once per global address recorded above
nmap -6 -Pn -p 22,80,443,445,2049,5000,5001,8096,8989,18080 <global-ipv6>
```

All ports must be `filtered` or `closed`. **An open IPv6 port is the most likely finding**, because router IPv6 firewalls sometimes default to permissive and no NAT hides anything.

## 14.3 Confirm no public DNS records

```bash
for n in jellyfin vault nas sonarr radarr prowlarr; do
  echo "--- $n"
  dig A    $n.brennbach.de @1.1.1.1 +short
  dig AAAA $n.brennbach.de @1.1.1.1 +short
done
```

All must be empty. Anything returned is an internal address published publicly — remove it at the registrar.

## 14.4 Confirm names fail without Tailscale

```bash
# Tailscale off
dig jellyfin.brennbach.de +short          # empty
curl -sS --max-time 10 https://jellyfin.brennbach.de   # must fail
```

The single documented exception would be a deliberate site-local DNS override, which this design does not include.

## 14.5 Router firewall

- [ ] Inbound IPv6 blocked by default at each site
- [ ] No port forwarding rules present
- [ ] UPnP / NAT-PMP / PCP **off** unless recorded in §4.7 with a reason

```text
IPv4 scan clean: __   IPv6 scan clean: __   No public records: __
Tested from: ______________  Date: __________
```

---

# §15 Family Enrollment

ADR-001 is settled: **Model A, human identities.** The §1.2 proof test showed the iOS app has no auth-key path, so this is the only workable route for phones.

Complete §3.1.1 (email versus Apple sign-in) **before** the first person enrolls — switching afterwards means re-enrolling every device.

## 15.0 Per person

1. Invite them from the admin console using the email address they will sign in with.
2. They install Tailscale from their platform's app store.
3. They sign in with the identity provider chosen in ADR-001.
4. Add their identity to `group:family` in the policy.
5. Confirm the device appears under `Machines` with **their** identity — not a tag.

Their devices keep normal key expiry, so expect a reauthentication prompt roughly twice a year (§1.2b). Tell people about it in advance so an expired key is not read as a fault.

Desktop clients *can* use auth keys, but doing so tags the device and strips its user identity — do not, unless recorded as a deliberate exception (§3.2).

## 15.1 What to tell family members

> Install the Tailscale app and sign in with the invitation I sent to your email.
>
> Once it is running, open `jellyfin.brennbach.de` or `photos.<you>.brennbach.de` in any browser and it works, from anywhere.
>
> It does not slow down or monitor your normal internet use — it is only used for our own devices, and you can leave it switched on.
>
> About twice a year it will ask you to sign in again. That is normal and takes a moment — it does not mean anything is broken.
>
> To reach your NAS files, use the DS file app as before — I will give you a new address to enter in place of the QuickConnect ID.
>
> If something stops working, tell me. If your phone is lost or stolen, tell me **immediately** so I can remove its access.

## 15.2 Per-member verification

For each person, from their own device:

- [ ] Their own services load
- [ ] Shared services load
- [ ] Another person's private services do **not**
- [ ] Normal browsing is unaffected
- [ ] **DS file connects with the new address** and lists their files
- [ ] SMB mounts in Finder or Files, if they use it
- [ ] They appear in `Machines` under their own identity, not a tag

---

# §16 Backups

Direction is one-way: the Mac backs up to the NAS; the NAS backs up onward. Tiers follow ADR-006.

## 16.1 Vaultwarden — application-consistent backup

⚠️ **Copying a live SQLite database file is not a backup.** It restores, then fails subtly later. Use a consistent method.

**What must be captured** — not merely the main database file:

| Item | Why |
| --- | --- |
| `db.sqlite3` (and `-wal`, `-shm`) | The vault |
| `rsa_key.pem` / `private.pem` / `public.pem` | JWT signing keys — **without these, restored sessions and tokens break** |
| `attachments/` | File attachments |
| `sends/` | Vaultwarden Sends |
| `config.json` | Admin-page configuration |
| `icon_cache/` | Not needed — exclude |

⚠️ **PROOF:** confirm your deployment's actual data directory contents and database engine before relying on this list. A MariaDB/PostgreSQL backend needs that engine's dump tool instead.

**Method — SQLite online backup (preferred, no downtime):**

```bash
#!/bin/bash
# On the NAS. Run biweekly.
set -euo pipefail

SRC="/volume1/<vault-share>"
STAGE="/volume1/<backup-share>/vaultwarden-stage"
OUT="/volume1/<backup-share>/vaultwarden"
STAMP="$(date +%F)"

rm -rf "$STAGE"; mkdir -p "$STAGE" "$OUT"

# Consistent database copy while running
sqlite3 "$SRC/db.sqlite3" ".backup '$STAGE/db.sqlite3'"
sqlite3 "$STAGE/db.sqlite3" "PRAGMA integrity_check;" | grep -qx ok \
  || { echo "FAIL: integrity check failed"; exit 1; }

# Everything else that must be restored
cp -a "$SRC"/*.pem            "$STAGE/" 2>/dev/null || true
cp -a "$SRC/config.json"      "$STAGE/" 2>/dev/null || true
cp -a "$SRC/attachments"      "$STAGE/" 2>/dev/null || true
cp -a "$SRC/sends"            "$STAGE/" 2>/dev/null || true

TMP="$OUT/.vaultwarden-$STAMP.tar.gz.tmp"
tar czf "$TMP" -C "$STAGE" .
tar -tzf "$TMP" > /dev/null || { echo "FAIL: archive unreadable"; rm -f "$TMP"; exit 1; }
mv "$TMP" "$OUT/vaultwarden-$STAMP.tar.gz"
sha256sum "$OUT/vaultwarden-$STAMP.tar.gz" > "$OUT/vaultwarden-$STAMP.tar.gz.sha256"

chmod 0600 "$OUT/vaultwarden-$STAMP.tar.gz"
rm -rf "$STAGE"

# Retention: keep 6 (about 3 months at biweekly cadence)
ls -1t "$OUT"/vaultwarden-*.tar.gz | tail -n +7 | xargs -r rm -f
ls -1t "$OUT"/vaultwarden-*.sha256 | tail -n +7 | xargs -r rm -f

echo "vaultwarden backup ok: $STAMP"
```

**Alternative if the online backup is not viable:** stop the container, copy the complete data directory, start it again — inside a `trap` so it restarts even on failure. Downtime is seconds and clients keep working from cache.

**Encrypted transfer to the second physical NAS:** Hyper Backup with **client-side encryption enabled**, targeting the other Synology. Store the encryption key in Vaultwarden *and* in the offline location from §18 — a key stored only inside the vault you are restoring is a circular dependency.

## 16.2 Test restore — before you need it

Do this immediately after the first backup, and yearly.

```bash
# Restore into an ISOLATED instance on a different port with a copy of the data
mkdir -p /volume1/<backup-share>/restore-test
tar xzf /volume1/<backup-share>/vaultwarden/vaultwarden-<date>.tar.gz \
    -C /volume1/<backup-share>/restore-test

# Start a second container on a spare port pointing at the restored directory,
# then verify:
#   - login succeeds
#   - entries are present and decrypt
#   - an attachment downloads
#   - the item count matches production
```

Then delete the test instance and its data directory.

```text
First restore test passed: __________
Last restore test:         __________
Item count matched:        yes / no
```

## 16.3 Mac → NAS backup script

Hardened per the requirements: absolute paths, correct account, guaranteed service restart, no silenced failures, atomic writes, verified archives.

```bash
sudo tee /opt/homelab/scripts/backup-to-nas.sh > /dev/null <<'SCRIPT'
#!/bin/bash
# Mac -> NAS backup. Runs as _homelabbk via LaunchDaemon.
set -euo pipefail

source /opt/homelab/config/inventory.env

DEST="${HL_MNT_BACKUP}/mac"
STAMP="$(date +%F)"
STATUS="/opt/homelab/state/backup-status.txt"
SERVICES="de.brennbach.sonarr de.brennbach.radarr de.brennbach.prowlarr de.brennbach.jellyfin"

fail() { echo "FAIL: $*" >&2; echo "FAIL $STAMP $*" > "$STATUS"; exit 1; }

# --- Destination must be the real NFS mount, not an empty local directory ---
mount | grep -q " ${HL_MNT_BACKUP} " || fail "${HL_MNT_BACKUP} is not mounted"
FSTYPE="$(stat -f %T "${HL_MNT_BACKUP}" 2>/dev/null || echo unknown)"
[ -d "$DEST" ] || fail "destination $DEST missing"

# --- Sources must exist; a missing directory is a failure, not a skip ---
for d in "${HL_STATE}/jellyfin" "${HL_STATE}/sonarr" "${HL_STATE}/radarr" \
         "${HL_STATE}/prowlarr" "${HL_CONFIG}"; do
  [ -d "$d" ] || fail "source directory missing: $d"
done

# --- Services restart no matter how we exit ---
restart_services() {
  for s in $SERVICES; do
    launchctl kickstart system/"$s" 2>/dev/null || echo "WARN: could not restart $s" >&2
  done
}
trap restart_services EXIT INT TERM

for s in $SERVICES; do
  launchctl kill SIGTERM system/"$s" 2>/dev/null || true
done
sleep 5

# --- Archive atomically: write .tmp, verify, then rename ---
archive() {
  local name="$1" ; shift
  local tmp="$DEST/.${name}-${STAMP}.tar.gz.tmp"
  local out="$DEST/${name}-${STAMP}.tar.gz"

  tar czf "$tmp" "$@"        || { rm -f "$tmp"; fail "tar failed for $name"; }
  tar -tzf "$tmp" > /dev/null || { rm -f "$tmp"; fail "archive unreadable: $name"; }
  mv "$tmp" "$out"
  chmod 0600 "$out"
  shasum -a 256 "$out" > "$out.sha256"
  echo "  ok: $(basename "$out")"
}

# NOTE: the Caddy LaunchDaemon plist is deliberately NOT backed up — it holds a secret.
archive homelab-config -C /opt/homelab config
archive jellyfin       -C "${HL_STATE}" jellyfin
archive arr            -C "${HL_STATE}" sonarr radarr prowlarr
archive acme           -C /var/root .acme.sh 2>/dev/null || true

find "$DEST" -name '*.tar.gz'  -mtime +28 -delete
find "$DEST" -name '*.sha256'  -mtime +28 -delete
find "$DEST" -name '*.tmp'     -mtime +1  -delete

echo "OK $STAMP" > "$STATUS"
echo "backup complete: $STAMP ($FSTYPE)"
SCRIPT

sudo chown _homelabbk:_homelabbk /opt/homelab/scripts/backup-to-nas.sh
sudo chmod 0750 /opt/homelab/scripts/backup-to-nas.sh
```

Key properties:

- **`trap ... EXIT`** restarts services even if archiving fails — the previous version left them stopped on error.
- **No `|| true` on source directories** — a missing directory fails loudly instead of producing a quietly incomplete backup.
- **Atomic write** — `.tmp` then rename, so a truncated archive never looks valid.
- **Immediate readability test** on every archive.
- **Mount check**, so an unmounted share does not silently fill the boot volume.
- **Status file** consumed by the health check (§17), which runs on the NAS.
- **Mode 0600** on archives.

Schedule with a LaunchDaemon running as `_homelabbk`, `StartCalendarInterval` at 04:00, logging to `/opt/homelab/logs/`.

## 16.4 Restore test — Jellyfin and Arr databases

Creating archives is not the same as restoring from them.

```bash
mkdir -p /tmp/restore-test && cd /tmp/restore-test
tar xzf /opt/homelab/mnt/backup/mac/jellyfin-<date>.tar.gz
tar xzf /opt/homelab/mnt/backup/mac/arr-<date>.tar.gz

# Databases must open and pass integrity checks
sqlite3 jellyfin/data/library.db "PRAGMA integrity_check;"
for a in sonarr radarr prowlarr; do
  sqlite3 "$a"/*.db "PRAGMA integrity_check;"
done
```

Every check must print `ok`. Anything else means the quiesce step is not working.

```text
Restore test passed: __________
```

## 16.5 NAS backups

Hyper Backup must include the Vaultwarden backup output, the Mac archives, and Photos data. The movie library is Tier 3 — local redundancy only, loss accepted (ADR-006).

---

# §17 Biweekly Health Check

Runs on the always-on NAS and emails **only on abnormal exit**. Silence means healthy.

Bash rather than Python: DSM's Python situation (system interpreter versus virtual environments versus package builds) is avoidable, and everything needed is present.

## 17.1 Mac-side metrics collector

The check runs on the NAS but must report Mac storage. Rather than giving the NAS SSH access to the Mac, the Mac publishes a status file to the backup share.

```bash
sudo tee /opt/homelab/scripts/publish-health.sh > /dev/null <<'SCRIPT'
#!/bin/bash
set -euo pipefail
source /opt/homelab/config/inventory.env
OUT="${HL_MNT_BACKUP}/mac/health-mac.txt"
mount | grep -q " ${HL_MNT_BACKUP} " || exit 1

du_mb() { du -sm "$1" 2>/dev/null | awk '{print $1}' || echo 0; }

{
  echo "timestamp=$(date +%s)"
  echo "boot_used_pct=$(df -P / | awk 'NR==2{gsub(/%/,"",$5);print $5}')"
  echo "boot_free_gb=$(df -Pg / | awk 'NR==2{print $4}')"
  echo "jellyfin_meta_mb=$(du_mb "${HL_STATE}/jellyfin")"
  echo "jellyfin_cache_mb=$(du_mb "${HL_STATE}/jellyfin-cache")"
  echo "arr_mb=$(( $(du_mb "${HL_STATE}/sonarr") + $(du_mb "${HL_STATE}/radarr") + $(du_mb "${HL_STATE}/prowlarr") ))"
  echo "logs_mb=$(du_mb "${HL_LOGS}")"
  echo "backup_status=$(cat /opt/homelab/state/backup-status.txt 2>/dev/null | head -1)"
} > "${OUT}.tmp" && mv "${OUT}.tmp" "$OUT"
SCRIPT

sudo chown _homelab:_homelab /opt/homelab/scripts/publish-health.sh
sudo chmod 0750 /opt/homelab/scripts/publish-health.sh
```

Run it daily from a LaunchDaemon so the NAS always sees fresh figures.

## 17.2 The health check script

```bash
#!/bin/bash
# Biweekly health check — Synology Task Scheduler, user root.
# exit 0 = healthy, 2 = warnings only, 1 = failures.
# DSM emails on any non-zero exit; the body distinguishes WARN from FAIL.

# ---- thresholds ----
CERT_WARN_DAYS=30
CERT_FAIL_DAYS=14
BACKUP_WARN_DAYS=15          # biweekly cadence + 1 day grace
BACKUP_FAIL_DAYS=30
MAC_DISK_WARN_PCT=80
MAC_DISK_FAIL_PCT=90
MAC_FREE_WARN_GB=20
JELLYFIN_CACHE_WARN_MB=20000
HEALTH_STALE_WARN_H=48
NAS_DISK_WARN_PCT=85
WARN_EXIT=2                  # set to 0 to stop warning-only emails

HOSTS="jellyfin.brennbach.de vault.brennbach.de nas.brennbach.de"
PEERS="MAC_TS_IP NAS_REMOTE_TS_IP"
MAC_HEALTH="/volume1/<backup-share>/mac/health-mac.txt"
MAC_BACKUPS="/volume1/<backup-share>/mac"
VAULT_BACKUPS="/volume1/<backup-share>/vaultwarden"
TAILSCALE="/var/packages/Tailscale/target/bin/tailscale"

FAILS=0; WARNS=0
fail() { echo "[FAIL] $*"; FAILS=$((FAILS+1)); }
warn() { echo "[WARN] $*"; WARNS=$((WARNS+1)); }

echo "=== Health check $(date) ==="

# ---- 1. Certificates ----
for h in $HOSTS; do
  end=$(echo | openssl s_client -connect "${h}:443" -servername "$h" 2>/dev/null \
        | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
  if [ -z "$end" ]; then fail "$h — no certificate retrieved"; continue; fi
  days=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
  if   [ "$days" -lt "$CERT_FAIL_DAYS" ]; then fail "$h — certificate expires in $days days"
  elif [ "$days" -lt "$CERT_WARN_DAYS" ]; then warn "$h — certificate expires in $days days"
  fi
done

# ---- 2. Services answer ----
for h in $HOSTS; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://${h}/")
  case "$code" in 2*|3*|401|403) ;; *) fail "$h — HTTP $code" ;; esac
done

# ---- 3. Tailnet reachability and path quality ----
if [ -x "$TAILSCALE" ]; then
  for p in $PEERS; do
    out=$("$TAILSCALE" ping -c 1 --timeout 5s "$p" 2>&1)
    if ! echo "$out" | grep -q "pong"; then
      fail "tailnet $p unreachable"
    elif echo "$out" | grep -qi "derp"; then
      warn "tailnet $p relayed via DERP — streaming will be slow (performance only)"
    fi
  done
else
  warn "Tailscale CLI not found at $TAILSCALE"
fi

# ---- 4. Mac backups: fresh AND readable ----
newest=$(ls -1t "$MAC_BACKUPS"/homelab-config-*.tar.gz 2>/dev/null | head -1)
if [ -z "$newest" ]; then
  fail "no Mac backup archives found"
else
  age=$(( ( $(date +%s) - $(date -r "$newest" +%s) ) / 86400 ))
  if   [ "$age" -gt "$BACKUP_FAIL_DAYS" ]; then fail "newest Mac backup is $age days old"
  elif [ "$age" -gt "$BACKUP_WARN_DAYS" ]; then warn "newest Mac backup is $age days old"
  fi
  tar -tzf "$newest" > /dev/null 2>&1 || fail "newest Mac backup is unreadable: $newest"
fi

# ---- 5. Vaultwarden backups: fresh, readable, checksum valid ----
vnew=$(ls -1t "$VAULT_BACKUPS"/vaultwarden-*.tar.gz 2>/dev/null | head -1)
if [ -z "$vnew" ]; then
  fail "no Vaultwarden backup found — this is the critical tier"
else
  vage=$(( ( $(date +%s) - $(date -r "$vnew" +%s) ) / 86400 ))
  [ "$vage" -gt "$BACKUP_FAIL_DAYS" ] && fail "Vaultwarden backup is $vage days old"
  tar -tzf "$vnew" > /dev/null 2>&1 || fail "Vaultwarden backup unreadable: $vnew"
  if [ -f "$vnew.sha256" ]; then
    (cd "$VAULT_BACKUPS" && sha256sum -c "$(basename "$vnew").sha256" >/dev/null 2>&1) \
      || fail "Vaultwarden backup checksum mismatch: $vnew"
  else
    warn "no checksum file for $vnew"
  fi
fi

# ---- 6. Mac storage, from the published health file ----
if [ ! -f "$MAC_HEALTH" ]; then
  fail "Mac health file missing — the Mac may be down"
else
  hage=$(( ( $(date +%s) - $(date -r "$MAC_HEALTH" +%s) ) / 3600 ))
  [ "$hage" -gt "$HEALTH_STALE_WARN_H" ] && warn "Mac health data is ${hage}h old"

  . "$MAC_HEALTH"
  if   [ "${boot_used_pct:-0}" -ge "$MAC_DISK_FAIL_PCT" ]; then fail "Mac boot volume ${boot_used_pct}% full"
  elif [ "${boot_used_pct:-0}" -ge "$MAC_DISK_WARN_PCT" ]; then warn "Mac boot volume ${boot_used_pct}% full"
  fi
  [ "${boot_free_gb:-999}" -lt "$MAC_FREE_WARN_GB" ] && warn "Mac free space ${boot_free_gb} GB"
  [ "${jellyfin_cache_mb:-0}" -gt "$JELLYFIN_CACHE_WARN_MB" ] && \
    warn "Jellyfin transcode cache ${jellyfin_cache_mb} MB — consider clearing"
  echo "       Mac: meta ${jellyfin_meta_mb:-?}MB, cache ${jellyfin_cache_mb:-?}MB, arr ${arr_mb:-?}MB, logs ${logs_mb:-?}MB"
  case "${backup_status:-}" in FAIL*) fail "Mac reported backup failure: ${backup_status}" ;; esac
fi

# ---- 7. NAS storage and containers ----
used=$(df -P /volume1 | awk 'NR==2{gsub(/%/,"",$5);print $5}')
[ "$used" -ge "$NAS_DISK_WARN_PCT" ] && warn "volume1 ${used}% full"

if command -v docker > /dev/null 2>&1; then
  for c in <vaultwarden-container> <qbittorrent-container>; do
    docker ps --format '{{.Names}}' | grep -qx "$c" || fail "container '$c' not running"
  done
fi

# ---- Result ----
echo "=== ${FAILS} failure(s), ${WARNS} warning(s) ==="
if [ "$FAILS" -gt 0 ]; then exit 1; fi
if [ "$WARNS" -gt 0 ]; then exit "$WARN_EXIT"; fi
echo "All checks passed."
exit 0
```

Substitute the bracketed values from §0.

**Why warnings exit separately:** a temporarily relayed link is a performance issue, not a broken system. Exiting 2 keeps it visible without making everything look failed, and the body labels each line. Set `WARN_EXIT=0` to silence warning-only runs.

## 17.3 Test it, including failure

```bash
bash /volume1/scripts/health-check.sh; echo "exit=$?"
```

Then deliberately break something — stop a container, or set `CERT_FAIL_DAYS=999` — and confirm it exits 1 and names the problem. **A monitoring script that has never failed is untested.**

## 17.4 Schedule biweekly

`Control Panel → Notification → Email` — configure and send a test message first.

`Control Panel → Task Scheduler → Create → Scheduled Task → User-defined script`:

| Setting | Value |
| --- | --- |
| User | `root` |
| Schedule | Monthly, on days **1 and 15** (biweekly) |
| Time | 08:00 |
| Command | `bash /volume1/scripts/health-check.sh` |

Task Settings:

- ☑ Send run details by email
- ☑ **Send run details only when the script terminates abnormally**

## 17.5 What the script cannot check

Biweekly, by hand:

- [ ] Tailscale console — unrecognised devices
- [ ] Key expiry still disabled on infrastructure
- [ ] Hardware transcoding still engaging during a real transcode
- [ ] Updates worth applying

Yearly:

- [ ] **Vaultwarden restore test** (§16.2)
- [ ] Domain expiry unchanged
- [ ] Offline recovery material refreshed (§18)
- [ ] Policy reviewed; departed devices removed

---

# §18 Governance and Break-Glass

A single-administrator system fails when that administrator is unavailable. Fill this in and keep a printed copy.

## 18.1 Roles

```text
Primary administrator:        ______________________
Secondary administrator:      ______________________   ← must exist
Domain account holder:        ______________________   (domain already paid for)
NAS owners:                   each owner pays for and physically holds their own NAS
```

## 18.2 Who can do what

| Task | Who | How |
| --- | --- | --- |
| Administer the tailnet | Primary + secondary | Admin console; both hold credentials |
| Revoke a lost family device | Primary + secondary | `Machines → Remove` (§4.5) |
| Restore Vaultwarden | Primary + secondary | §16.2 procedure, printed |
| Renew the domain | Domain account holder | IONOS account |
| Physical access to the Mac | Whoever is at that site | Keyboard and display |

⚠️ **Add a secondary administrator to the tailnet before rollout.** A tailnet with one administrator who loses their phone and recovery codes is unrecoverable.

## 18.3 Where recovery material lives

| Item | Location |
| --- | --- |
| Tailscale recovery codes | Offline, printed, at a second site |
| IONOS credentials | Vaultwarden **and** offline |
| IONOS DNS API key | Vaultwarden **and** offline |
| Hyper Backup encryption key | Vaultwarden **and** offline |
| Vaultwarden emergency export | Encrypted, on physical media, at a second site |
| This document, printed | With the offline material |

⚠️ Anything stored **only** inside Vaultwarden is unavailable exactly when you are restoring Vaultwarden. Every item above therefore has an offline copy.

## 18.4 During a Vaultwarden outage

Tell family members, in plain terms:

> The password server is down. **Your saved passwords still work** — your app and browser extension keep a local copy, so you can read everything as normal.
>
> What does not work: saving new passwords, changing existing ones, and syncing between your devices. Anything you change now may be lost when the server returns.
>
> If you need a new password during the outage, write it somewhere safe outside the app and add it once the server is back.

Practically: reading is fine; writing waits.

## 18.5 Outage communication

```text
How the family is told:       ______________________  (e.g. a family chat group)
Expected response time:       ______________________
Who to contact if the primary administrator is unavailable: ______________________
```

## 18.6 Ownership transfer

| Asset | Transfer method |
| --- | --- |
| Domain | IONOS account transfer, or add the successor as a user |
| Tailnet | Promote the secondary administrator to owner |
| NAS | Physically owned by its user; DSM admin handover |
| Mac mini services | This document plus the backups |

Review yearly, and whenever someone joins or leaves.

---

# §19 Follow-On: Declarative Management

Later work, in order:

1. **Now** — Homebrew, explicit LaunchDaemons, all configuration under `/opt/homelab/config`.
2. **Next** — express it with `nix-darwin`: packages, daemons and settings in one flake.
3. **Later** — provision a new Mac from that flake, then rebuild the current one from the same definition.

Doing step 2 first means debugging Nix and the network simultaneously.

To keep step 2 a translation rather than a rediscovery:

- Every config stays a text file under `/opt/homelab/config` — already true
- Record every package installed; it becomes the package list
- Every LaunchDaemon written here maps to a `launchd.daemons` entry
- ⚠️ Verify `aarch64-darwin` availability before committing
- ⚠️ The custom Caddy build needs thought — `xcaddy` output is imperative

`nix-darwin` rebuilds the machine, **not its state**. Jellyfin's database, the Arr databases and certificates remain a backup concern permanently.

---

# §A Pre-Deployment Checklist

Everything here must pass **before** family-wide rollout. Ordered by consequence.

## A.1 Blocking — the system does not work without these

- [x] **§1.2** Mobile enrollment proof test completed on iPhone — no auth-key path; 2026-08-31
- [x] **ADR-001** decided — Model A, human identities, Apple as provider; 2026-08-31
- [ ] **§3.1.1** Email/passkey sign-in checked against Apple **before** anyone enrolls (switching later means re-enrolling every device)
- [ ] **§1.2b** Reauthentication flow tested on a personal device and found workable unaided
- [ ] **§12.3.1** DS file confirmed working through the reverse proxy, cross-nation
- [ ] **§1.4** IONOS DNS API write test passed
- [ ] **§9.2** `caddy list-modules` shows the IONOS provider
- [ ] **§9.8** Forced certificate renewal succeeded **and reached DSM**
- [ ] **§7.5** Positive and negative DNS tests pass — `unexpected.jellyfin.brennbach.de` does **not** resolve
- [ ] **§6.6** NFS permissions test passed, including every negative case
- [ ] **§6.7** Cross-directory rename is sub-second

## A.2 Security — must pass before anyone else is given access

- [ ] **§14.2** External scan clean on public **IPv4**
- [ ] **§14.2** External scan clean on public **IPv6**, every global address, every host
- [ ] **§14.3** No public A/AAAA records for any internal name
- [ ] **§14.4** Internal names fail with Tailscale disabled
- [ ] **§10.4 / §11.5** Jellyfin and Arr listeners bound to `127.0.0.1` only
- [ ] **§13.3** Negative tests pass from a non-admin family device
- [ ] **§13.3** Direct LAN access still works without Tailscale, including `smb://<lan-address>`
- [ ] **§12.3.1** QuickConnect disabled once every device has moved to the new address
- [ ] **§13.2** NAS firewall pins 2049 / 18080 / 5001 to the Mac's address alone
- [ ] **§5.5** No private key was generated on the server and copied out
- [ ] **§4.7** UPnP/NAT-PMP off, or recorded with a reason

## A.3 Data safety — must pass before the family relies on it

- [ ] **§16.1** Vaultwarden backup captures database **and** keys, attachments, sends, config
- [ ] **§16.2** Test restore into an isolated instance succeeded; item count matched
- [ ] **§16.1** Encrypted copy reaching the second physical NAS
- [ ] Hyper Backup encryption key stored **offline as well as** in Vaultwarden
- [ ] **§16.3** Backup script fails loudly on a missing source directory
- [ ] **§16.3** Services restart after a deliberately failed backup run
- [ ] **§16.4** Restore test of Jellyfin and Arr databases passed `PRAGMA integrity_check`
- [ ] **§17.3** Health check exits non-zero when something is genuinely broken

## A.4 Operability — must pass before you depend on it unattended

- [ ] **§5.5** Remote SSH verified from a genuinely different device *(may be deferred; record the date)*
- [ ] Reboot test: `sudo reboot`, **do not log in**, all daemons return *(may be deferred)*
- [ ] **§1.3** VideoToolbox headless result recorded, and auto-login enabled if required
- [ ] **§17.4** Biweekly task scheduled with abnormal-exit email; test email received
- [ ] **§18.2** A **secondary administrator** exists and can access the tailnet
- [ ] **§18.3** Offline recovery material exists at a second site
- [ ] **§12.3.2** SMB over the tailnet tested; cross-site browsing judged tolerable or DS file accepted as primary
- [ ] **§0** Inventory complete — no `CHANGE_ME` values remain

## A.5 Explicitly deferred — not blockers

- [ ] §1.6 Cross-site NFS — optional; remote library excluded if it fails
- [ ] Second DNS resolver — deferred; single-resolver outage accepted
- [x] ADR-005 decided — DS file primary, SMB for Finder/Files; 2026-08-31
- [ ] §19 Declarative management — after the system is stable

---

# §B Troubleshooting

| Symptom | Likely cause | Check |
| --- | --- | --- |
| Name does not resolve | Split DNS misconfigured | `dig @<mac-ts-ip> <name>` — works? then Tailscale DNS, not dnsmasq |
| Unregistered subdomain resolves | Prefix-matching directive still present | §7.2 — must be `host-record` |
| Resolves but times out | Policy or firewall | Console Preview; §13.2 rule order |
| Right host, wrong service | Reverse-proxy rule missing | §7.1 — the Host header decides |
| Certificate warning, Mac service | Caddy cannot renew | `/opt/homelab/logs/caddy.err.log` |
| Certificate warning, NAS service | Mac cannot reach DSM 5001 | §13.2 rule 4 |
| Certificates never renew after upgrade | Plugin did not link into the rebuild | §9.9 step 3 |
| Nothing starts after reboot | LaunchAgent instead of LaunchDaemon | `ls /Library/LaunchAgents`; §5.4 |
| Service writes to `/var/root` | Missing `HOME` / absolute paths | §5.4 environment block |
| Jellyfin transcodes on CPU | VideoToolbox not engaged | §1.3 result; §10.5 |
| Arr import takes minutes | Downloads and library not one filesystem | §6.7 |
| Arr "file not found" on import | Remote path mapping wrong | §11.4 |
| Backup silently incomplete | Source directory missing | §16.3 fails loudly — check the log |
| Services left stopped after backup | `trap` not firing | §16.3 |
| Vault restore fails to authenticate | Keys not included in the backup | §16.1 — the `.pem` files |
| Health check always passes | Never tested against a real failure | §17.3 |
| DS file cannot connect | Reverse proxy or missing 443 grant | §12.3.1; fallback is 5001, recorded as a decision |
| SMB will not mount over tailnet | Missing 445 in policy or NAS firewall | §4.2, §13.2 rule 6 |
| SMB browsing slow cross-site | Protocol latency, not bandwidth | Expected — use DS file cross-site (§12.3.2) |
| Family member locked out after months | Personal-device key expiry | Expected (§4.4); reauth flow §1.2b |

```bash
tailscale status ; tailscale netcheck
sudo launchctl list | grep brennbach
sudo lsof -nP -iTCP -sTCP:LISTEN | grep -E '8096|8989|7878|9696|443|53'
mount | grep nfs
acme.sh --list
```

---

# §C Change Log

Revision addressing the twenty retained weaknesses.

| # | Weakness | Resolved in |
| --- | --- | --- |
| 1 | Mobile enrollment assumed, not proven | §1.2 proof test **run** — no auth-key path on iOS; §3.1–3.3 models; **ADR-001 decided: Model A, Apple**; §3.1.1 email/passkey check outstanding; §1.2b reauth test outstanding |
| 2 | Tags misused for people; key expiry inaccurate | ADR-002; §3.2 (now moot for mobile — ruled out by evidence); §4.2 Grants + ACL; §4.4 per-class expiry; §4.5 revocation; §15 identity-based enrollment; §13.3 per-role tests |
| 3 | Daemon identity, ownership, relative paths | ADR-003; §5.1–5.4 service accounts, absolute paths, full LaunchDaemon template; §0 path inventory |
| 4 | HTTPS tested before Caddy existed | §8 resolution only; browser/TLS tests moved to §9.6 |
| 5 | Raw application ports not actually restricted | §6 model; §10.1/10.4, §11.2/11.5 loopback binds and `lsof`; §7.3 resolver binds; negative tests in §13.3 |
| 6 | LAN versus named access conflated | Architecture §3 three-route table; §13.3 onsite tests |
| 7 | `Map all users to admin` | ADR-004; §6.1–6.6 restricted identities, UID matching, positive and negative permission tests |
| 8 | Vaultwarden backup not application-consistent; RAID confused with backup | ADR-006 tiers; §16.1 online backup incl. keys/attachments/sends; §16.2 restore test |
| 9 | Fragile backup script | §16.3 trap, no silenced failures, atomic writes, archive verification, mount check, status file |
| 10 | Caddy service configuration incomplete | §9.1–9.9 build, module verification, validate, credential handling, forced renewal, upgrade with rollback |
| 11 | Native Arr support assumed | §1.5 proof matrix; §11.3 explicit LaunchDaemons; no Docker fallback |
| 12 | Cross-site NFS assumed workable | ADR-007; §1.6 disposable-share test; remote layout deliberately unspecified |
| 13 | Private key generated on the server | §5.5 client-side generation, per-device comments, revocation, break-glass, deferred remote test |
| 14 | Firewall opened whole tailnet range | §13.2 pinned rules, lockout-safe ordering; §13.3 negative tests |
| 15 | `files.brennbach.de` could not work | **ADR-005 decided**; §12.3 removed and replaced by DS file over the reverse proxy (primary, no new ports) plus SMB on 445 for Finder/iOS Files; §4.2 and §13.2 grant 445; local SMB preserved |
| 16 | Monitoring lacked Mac storage; cadence | §17 biweekly; §17.1 Mac collector; §17.2 thresholds, WARN vs FAIL |
| 17 | No governance or break-glass | Architecture §8; §18 roles, recovery material, outage messaging, transfer |
| 18 | Prefix matching contradicted exact-host claim | §7.2 `host-record`; §7.5 negative tests |
| 19 | Public exposure tested on IPv4 only | §14 IPv4 + IPv6 scans, public record checks, router firewall, UPnP as recorded trade-off |
| 20 | Deployment values scattered | §0 inventory and `inventory.env`; all later commands reference it |

**Deliberately not reopened:** example addresses (understood as placeholders); single DNS resolver (accepted, documented); remote media layout (future); Mac physical theft (out of scope); movie-library off-site backup (not required); continuous monitoring (biweekly chosen); double-hop streaming (accepted); Vaultwarden outage impact (cached reads documented, write limits stated).

---

# §D Resources

**Tailscale** — [docs](https://tailscale.com/kb/) · [Synology](https://tailscale.com/kb/1131/synology/) · [DNS](https://tailscale.com/kb/1054/dns/) · [ACLs](https://tailscale.com/kb/1018/acls/) · [tags](https://tailscale.com/kb/1068/acl-tags/) · [auth keys](https://tailscale.com/kb/1085/auth-keys/) · [key expiry](https://tailscale.com/kb/1028/key-expiry/) · [NAT traversal](https://tailscale.com/blog/how-nat-traversal-works/)

**Headscale** — [project](https://github.com/juanfont/headscale) · [docs](https://headscale.net/)

**Certificates** — [acme.sh](https://github.com/acmesh-official/acme.sh) · [DNS APIs](https://github.com/acmesh-official/acme.sh/wiki/dnsapi) · [deploy hooks](https://github.com/acmesh-official/acme.sh/wiki/deployhooks) · [caddy-dns/ionos](https://github.com/caddy-dns/ionos) · [Caddy HTTPS](https://caddyserver.com/docs/automatic-https) · [xcaddy](https://github.com/caddyserver/xcaddy) · [LE rate limits](https://letsencrypt.org/docs/rate-limits/)

**Domain** — [IONOS DNS API](https://developer.hosting.ionos.de/docs/dns) · [DENIC webwhois](https://webwhois.denic.de/)

**Services** — [Jellyfin](https://jellyfin.org/downloads/server) · [hardware acceleration](https://jellyfin.org/docs/general/administration/hardware-acceleration/) · [Servarr wiki](https://wiki.servarr.com/) · [remote path mappings](https://wiki.servarr.com/sonarr/settings#remote-path-mappings) · [Vaultwarden wiki](https://github.com/dani-garcia/vaultwarden/wiki) · [dnsmasq manual](https://thekelleys.org.uk/dnsmasq/docs/dnsmasq-man.html)

**macOS** — `man launchd.plist` · `man dscl` · [nix-darwin](https://github.com/LnL7/nix-darwin)
