# Family Network Architecture

Conceptual design. All commands, paths, credentials and tests live in [home_lan_setup_tutorial.md](home_lan_setup_tutorial.md). All deployment-specific values live in that document's **§0 Inventory**, which is the single source of truth — this document uses role names only.

The recyclarr yaml config file needs to be added to the scripts and be stored at: /usr/local/services/recyclarr/recyclarr.yml


---

## 1. Purpose and Scope

Provide family-wide access to household and personal services across three physical sites, without opening ports, port forwarding, dynamic DNS, or exposing any service publicly.

**In scope:** media (Jellyfin), password management (Vaultwarden), personal photo libraries, file access, media automation.

**Out of scope:** protection against physical seizure of the Mac mini; off-site backup of the movie library; continuous monitoring.

---

## 2. Hosts and Responsibilities

| | **Mac mini M1 (macOS)** | **Synology NAS ×3** |
| --- | --- | --- |
| Role | Compute and orchestration | Storage, bulk I/O, backup target |
| Runs | Native macOS services under `launchd`, as a dedicated non-login service account | Existing Docker containers, file services |
| Administered by | SSH over the tailnet | DSM web interface |
| Holds irreplaceable data | No | Yes |
| Storage | ~100 GB, monitored | Bulk |

The Mac mini stays on **macOS** with **no Docker**, so Apple's hardware video engine remains available to Jellyfin. Every Mac-hosted service is a native build.

### Service placement

| Service | Host | Notes |
| --- | --- | --- |
| dnsmasq, Caddy, ACME client | Mac mini | Native daemons |
| Jellyfin | Mac mini | Native — requires VideoToolbox |
| Sonarr / Radarr / Prowlarr | Mac mini | Native — CPU-bound; local NAS has 1 GB RAM |
| Vaultwarden | Local NAS | Existing container; storage locality and backup coverage |
| qBittorrent | Local NAS | Existing container, own VPN; writes directly to storage |
| Synology Photos | Each NAS | Storage-bound |

---

## 3. Access Paths — Three Distinct Routes

These are **not** interchangeable. Confusing them is the most common source of misunderstanding about this design.

| Route | How it is addressed | Requires Tailscale? | Governed by |
| --- | --- | --- | --- |
| **Direct LAN** | Local IP address, e.g. the NAS address, qBittorrent's port, or `smb://<lan-address>` | No | NAS firewall only |
| **Named service access** | `*.brennbach.de` | **Yes, always** | Tailscale policy, then the reverse proxy |
| **Remote tailnet access** | `*.brennbach.de` or tailnet IP | Yes | Tailscale policy |
| **File access** | DS file at the `nas` hostname (443), or `smb://<tailnet-address>` (445) | Yes | Tailscale policy, then DSM |

**`*.brennbach.de` names resolve only to tailnet addresses.** They therefore require Tailscale **even when standing in the same room as the NAS**. A name does not silently take a shorter local path.

Direct LAN access by IP address is deliberately preserved: onsite users keep working access to their NAS and to qBittorrent's web interface without Tailscale. If named access from the LAN without Tailscale is wanted later, that requires a site-local DNS override, which is not part of this design.

---

## 4. Architecture Decisions

### ADR-001 — Identity model · **DECIDED**

Family members must reach services without an operational burden, ideally without accounts at external identity providers.

**Resolved by proof test** (tutorial §1.2). The current iOS Tailscale app offers **no auth-key entry**: sign-in requires an email address, a passkey, or a third-party account. Auth-key enrollment for personal devices is therefore unavailable, which independently rules out the tagged-personal-device compromise.

**Option A — Managed Tailscale with human identities.** Infrastructure uses tags; personal devices keep their human user identity and are authorised via a `group:family` group of authenticated email addresses. An identity provider remains an external dependency; a self-hosted OIDC provider may be possible, but its availability depends on the Tailscale plan and must be confirmed, not assumed.

**Option B — Headscale.** Self-hosted coordination server. Removes the managed control plane, but is a **medium-to-high operational-complexity** commitment: a publicly reachable HTTPS service that must be patched, backed up, monitored and recovered. It does not remove all external dependencies — official clients, app stores, a public certificate authority, DNS, and possibly public DERP relays remain. Full assessment in tutorial §3.3.

**Recommendation:** Option A, unless the owner explicitly accepts operating a small, public, security-sensitive control plane.

> **Decision: Model A** — managed Tailscale, infrastructure tagged, personal devices holding human identities in `group:family`.
> **Identity provider: Apple.**
> **Evidence:** §1.2 proof test, 2026-08-31 — no auth-key path exists in the shipping iOS app.
> **Date:** 2026-08-31

**Documented alternative not taken.** The same proof test showed the app also offers sign-in by **email address / passkey**. If that is Tailscale's own passwordless sign-in, family members would need no third-party account at all — closer to the stated goal of avoiding external providers than Apple is. Worth confirming before enrollment; switching later means re-enrolling every personal device. A QR-code option was also observed but not identified; determine what it does before relying on it.

### ADR-002 — Tags identify machines; groups identify people

Tags are machine and service identities. Applying a tag to a device **removes its human user identity**, which makes per-person authorisation impossible and misrepresents who is using it.

Therefore:

- Infrastructure (Mac mini, each NAS) is tagged.
- Personal phones and laptops are **not** tagged. They are authorised by user identity, collected into `group:family`.
- Using per-person device tags as a substitute for people is a compromise available only if ADR-001's proof test rules out identity-based enrollment, and only if chosen deliberately.

Key expiry differs by device class and is documented accordingly: infrastructure has expiry disabled because unattended reauthentication is impossible; personal devices retain expiry, because their owners are present to reauthenticate.

### ADR-003 — Mac services run as a dedicated non-login service account

All Mac-hosted services run under a dedicated service account through explicit `launchd` **LaunchDaemon** definitions using absolute paths.

A LaunchDaemon starts at boot, in the background, and **can run as a designated non-root user without that user ever logging in**. Naming a service account does not reintroduce a login requirement. A graphical session is required only if a specific framework proves to need one — the open question for VideoToolbox, resolved by proof test.

This replaces reliance on `sudo brew services` combined with user-relative paths, which resolves service and backup paths against `/var/root` rather than the intended directories.

### ADR-004 — NFS uses dedicated restricted service identities

NFS exports do **not** map all users to admin. Each NAS gains dedicated restricted service users with only the rights required: read media, write downloads, import and hardlink into the curated library.

Backup writing uses a **separate identity** from the media applications, so a misbehaving application cannot delete its own backup history.

### ADR-005 — File access · **DECIDED**

A web hostname does **not** provide a mountable filesystem: an HTTP reverse proxy cannot proxy SMB. The former `files` hostname is removed.

The family already uses the **DS file** app via QuickConnect, and that workflow is preserved rather than replaced. Two complementary paths:

| Need | Path | Port | Notes |
| --- | --- | --- | --- |
| Existing DS file workflow (primary) | DSM web API through the reverse proxy | 443 | QuickConnect ID replaced by the tailnet hostname — no new port, existing certificate |
| Finder / iOS Files mount | SMB over the tailnet | 445 | Needs a policy grant and a firewall rule |
| Onsite access | SMB by LAN address | 445 | Unchanged; no Tailscale involved |

DS file speaks DSM's **web API**, not SMB, so it already works over the reverse proxy that serves the `nas` hostname. Only the address changes.

SMB is a chatty, latency-sensitive protocol: cross-site browsing of many small files will feel slow even where bulk transfer is fine. DS file is therefore the better cross-site experience and stays primary; SMB serves Finder and same-site use.

> **Decision:** DS file (primary) plus SMB (Finder / iOS Files); local SMB by LAN address preserved.  **Date:** 2026-08-31

### ADR-006 — Backup tiers matched to consequence

**Disk redundancy is not backup.** RAID or SHR survives a disk failure. It does not survive deletion, corruption, ransomware, application error, theft, fire, or overwrite.

| Tier | Data | Protection | Accepted loss |
| --- | --- | --- | --- |
| 1 — Critical | Vaultwarden | Application-consistent backup, encrypted copy to a second physical NAS, versioned, verified, restore-tested | None |
| 2 — Valuable | Photos, Mac config and databases | NAS backup plus off-site | Recent changes only |
| 3 — Replaceable | Movie library | Local disk redundancy only | Total loss after multiple simultaneous disk failures — **explicitly accepted** |

Vaultwarden clients cache the vault locally, so a server outage remains readable. It **does** prevent reliable synchronisation and the storage of new credentials until service returns. Client caching is an availability mitigation, not a backup strategy.

### ADR-007 — Cross-site media is optional and unproven

The local NAS media library is in scope. Presenting the remote site's roughly 1 TB collection through the same Jellyfin instance is **optional future work**, gated on a disposable-share test covering reconnect behaviour, sustained throughput, permissions and rename semantics.

If cross-site NFS proves unreliable or too slow, **Jellyfin presents only local-NAS media** and the remote collection stays excluded. Its directory layout is unknown and is deliberately not specified here.

### ADR-008 — One Jellyfin instance

A second instance at the remote site would avoid cross-site reads but splits library, watch history and recommendations across servers unaware of each other. Rejected. Cross-site streaming may double-hop; if playback is too slow, users download before viewing.

---

## 5. Naming and DNS

| Pattern | Purpose |
| --- | --- |
| `<service>.brennbach.de` | Household-wide services |
| `<service>.<user>.brennbach.de` | Services on that user's NAS |

**Exact-host resolution.** Every hostname is registered explicitly and no wildcards are used. This requires an exact-match record mechanism: a prefix-matching directive would also answer for every unregistered subdomain beneath a registered name, contradicting the stated design. Both positive and negative resolution are tested.

**DNS maps names to addresses only — never to ports.** Names sharing a host resolve to one address; the reverse proxy selects the backend from the HTTP Host header. The name-to-port mapping therefore lives in the reverse proxy configuration, not in DNS.

**Split DNS** restricts `brennbach.de` to the Mac's resolver. All other lookups are untouched, so a resolver outage cannot break general internet use. The resolver never observes non-`brennbach.de` traffic, which is why no blocklisting capability is needed or possible.

**Accepted limitation:** the Mac mini is the single resolver. While it is down, no internal name resolves anywhere. A second resolver at another site is deferred, deliberately.

---

## 6. Network Exposure Model

Three independent layers, each verified separately.

1. **Bind scope.** Mac-hosted applications bind to loopback where supported; only the reverse proxy binds to the tailnet. The resolver binds only to the addresses it must serve. Not listening is stronger than firewalled.
2. **Tailscale policy.** Primary access control, evaluated before any packet reaches a host.
3. **NAS firewall.** Backstop with least privilege: sensitive ports are pinned to the single host that needs them, rather than opened to the whole tailnet range.

**Public exposure is verified for both IPv4 and IPv6.** IPv6 gives every host a globally routable address, so an IPv4-only scan proves little. Testing covers public IPv4, public IPv6 per host, router firewall behaviour, absence of public DNS records for internal services, and failure of internal names with Tailscale disabled.

**UPnP / NAT-PMP / PCP are an explicit security trade-off**, not a harmless default. They let hosts open inbound router pinholes without review. Working direct IPv6 is preferred; these are enabled only if direct connectivity cannot otherwise be achieved, and the choice is recorded.

---

## 7. Certificates

Public certificates via the **DNS-01 challenge**, mandatory because no HTTP port is open. Requires programmatic access to the domain's DNS zone at the registrar.

| Consumer | Issued by |
| --- | --- |
| Mac-hosted names | The reverse proxy, automatically |
| NAS-hosted names | ACME client on the Mac, deployed into each DSM certificate store |

No wildcards, so adding a service requires reissuing that host's certificate with the new name. Every publicly trusted certificate is logged to Certificate Transparency, making the hostname list public — nothing becomes reachable, but the service inventory is visible.

---

## 8. Governance and Continuity

A single-administrator system fails when that administrator is unavailable. Ownership is therefore documented explicitly (tutorial §18): who administers the tailnet, who revokes a lost device, where recovery codes live, who can restore Vaultwarden, how the family is told during an outage, and how domain and NAS ownership transfer.

Ownership model: the domain is already paid for; each NAS owner pays for their own NAS; at least one phone holds a cached vault copy, so credential *reading* survives an outage while *writing and synchronisation* do not.

---

## 9. Operational Cadence

A **biweekly** automated health check runs on the always-on NAS and emails only on abnormal exit. It reports certificate expiry, service availability, backup freshness and readability, Mac storage headroom against the ~100 GB budget (metadata, databases, logs, transcode cache), and whether cross-site links are direct or relayed.

Relayed connectivity is reported as a **performance warning**, distinct from a failure, so a temporary relay does not mask real problems.

---

## 10. Accepted Limitations

Recorded as decisions, not oversights:

- **Single DNS resolver** — the Mac mini. Internal names fail while it is down.
- **Cross-site double-hop streaming** — accepted; download-before-viewing is the fallback.
- **Movie library has no off-site backup** — loss after multiple simultaneous disk failures is accepted.
- **Vaultwarden outage** — reading cached credentials continues; synchronising and storing new credentials does not.
- **Physical access to the Mac mini** — outside the threat model. Secrets that need not be on the Mac are kept off it regardless.
- **Cross-site NFS** — optional, unproven, may be abandoned without affecting the rest of the design.
- **Biweekly checks** — not continuous monitoring; a fault may go unnoticed for up to two weeks.

---

## 11. Outcome

- Remote access from anywhere with no port forwarding and no public services
- Direct LAN access preserved for onsite users
- Per-device and per-person access control
- Hardware-accelerated transcoding preserved
- No GUI-session dependency for infrastructure services
- Backup effort proportional to consequence
- All configuration in text files under one directory, ready for later declarative management
