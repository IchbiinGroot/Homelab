# Reassessment — Home LAN / Tailscale / Synology

Reviewed against [home_lan_setup.md](home_lan_setup.md) (architecture) and [home_lan_setup_tutorial.md](home_lan_setup_tutorial.md) (implementation), as they stand 2026-08-31.

Every recommendation is tagged **Necessary** / **Recommended** / **Optional**. Most of what follows is a *downgrade* — the clarifications are largely sound and several original concerns should be closed. One clarification (#7, backups) removes a control the plan depends on and is the main finding.

---

## 0. First: the stated understanding is wrong in two places

The brief asks whether its five-point summary is technically correct. Points 3 and 4 are correct. Points 1, 2 and 5 are correct **only for NAS-hosted services**, and this matters because later clarifications lean on them.

| # | Brief's statement | Verdict |
| --- | --- | --- |
| 1 | Services remain accessible locally by IP:Port | **Partly false** |
| 2 | Domain names are convenience aliases | **False for Mac-hosted services** |
| 3 | Remote users connect through Tailscale | Correct |
| 4 | DNS resolves hostnames toward Tailscale addresses | Correct |
| 5 | If certificates fail, services remain reachable by IP:Port internally | **False for Mac-hosted services** |

**Why.** Tutorial §10.1 and §11.2 bind Jellyfin, Sonarr, Radarr and Prowlarr to `127.0.0.1`. Architecture §6.1 states the intent plainly: only the reverse proxy binds to the tailnet. So:

- Jellyfin and the Arr apps have **no LAN IP:port at all**. Not a firewalled one — they are not listening.
- Hitting the Mac's tailnet address directly reaches Caddy, which selects a backend from the **HTTP Host header** (architecture §5, tutorial §7.1). Without the right Host you get no service. The hostname is load-bearing, not an alias.
- A Caddy or certificate failure therefore takes Jellyfin and the Arr stack out **completely, for everyone**. The only fallback is an SSH tunnel to loopback — and §4.2 grants port 22 to `group:admins` only, so that fallback is administrator-only.

This is a sound design, not a defect. But it should be stated accurately, because "IP:Port always works" is used to downgrade risk in clarifications #2, #5 and #8.

Where the brief **is** right: Vaultwarden, DSM, Synology Photos, qBittorrent and SMB all live on NAS hardware, keep their LAN IP:port, and are preserved deliberately (architecture §3, tutorial §12.3.3, §12.4). Clarification #2 rests on this and is valid.

> **Necessary.** Correct the mental model. Architecture §3's three-route table is already right; add one sentence distinguishing NAS-hosted services (LAN IP:port fallback exists) from Mac-hosted services (no fallback; name and certificate are required).

---

## 1. Updated risk assessment

Original concerns retained with their disposition, so the reasoning stays visible rather than being deleted.

| Concern | Original | Now | Basis |
| --- | --- | --- | --- |
| Passkey recovery procedure | High | **Low** | Root avoids passkeys — but see the replacement dependency below |
| Vaultwarden hostname migration | Medium | **Low**, one real edge case | Service does not move; WebAuthn origin binding survives as a genuine issue |
| DNS config loss on re-enrollment | Medium | **Very low** | Agreed; the wrong failure mode was being examined |
| Single resolver outage | *(not raised)* | **Medium** | Already an accepted limitation; blast radius understated |
| Tailscale re-enrollment | Medium | **Low** | Rare, and manual repair is acceptable — but touches more places than it looks |
| SMB sleep/wake transfers | Medium | **Low** | Media streaming is the workload |
| IPv6 privacy-address policy | Medium | **Very low** | Design does not depend on IPv6 addressing |
| IPv6 **public exposure** | High | **High — unchanged** | Different issue; do not fold into the above |
| Backup capacity monitoring | Medium | **Very low** | 4 TB of 8 TB, Tier 3 expendable |
| **Tier-1 backup isolation** | *(was covered)* | **HIGH — newly created** | Clarification #7 removes the off-box copy |
| Domain / IONOS dependency | Medium | **Low, accepted** | Explicitly accepted; failure is slower than assumed |
| Auto-update policy | *(not raised)* | **Medium** | No update policy exists anywhere in either document |
| Registrar MFA recovery | *(not raised)* | **Medium** | Circular dependency one level below the one §18.3 already catches |
| Sole administrator | High | **High — unchanged** | §18.2 requires a secondary admin; §A.4 still unchecked |

---

## 2. Critical — resolve before rollout

### 2.1 Tier-1 backup now has no off-box copy · **Necessary**

Clarification #7 states there is no Hyper Backup, and that protection is two 8 TB drives with data duplicated between them, surviving one drive failure.

That is **disk redundancy, not backup**. ADR-006 opens with this exact sentence, and the change log lists it as retained weakness #8 — the clarification reintroduces the weakness the document was revised to remove.

Duplication between two drives does not survive: accidental deletion (it propagates on the next sync), ransomware, application error, silent corruption copied to both sides, theft or fire if both drives sit in one chassis at one site, a controller or PSU failure taking both, or a bad Vaultwarden upgrade.

The concrete consequence: **the §16.1 backup archives now live on the same NAS as the live vault.** Losing that one box loses the vault and every backup of it together. The §16.1 script itself is good — versioned, integrity-checked, checksummed, six generations retained — it just has nowhere to go.

The fix is small, because a vault is tens of megabytes, not terabytes. **This needs no Hyper Backup and no capacity planning.** Pick one:

- Append an `rsync`/`scp` line to the existing §16.1 script, pushing the dated archive to a second NAS over the tailnet (needs one added grant in §4.2 — NAS to NAS on 22 or 5001).
- DSM **Shared Folder Sync** to the second NAS.
- Formalise the family export already mentioned in the clarification.

Whichever is chosen, the archive is currently protected at rest only by `chmod 0600` — if it leaves the household, encrypt it (`age`, `gpg`, or a passphrase-protected archive).

**Open question that changes the risk by an order of magnitude:** are the two 8 TB drives in **one** NAS or **two**? The brief does not say. One chassis means a single point of failure for Tier 1 and Tier 2 simultaneously.

**Necessary — three stale references created by this change:**

- Tutorial §16.5 instructs configuring Hyper Backup that does not exist.
- Tutorial §A.3 checklist: "Hyper Backup encryption key stored offline as well as in Vaultwarden."
- Tutorial §18.3 recovery table lists a "Hyper Backup encryption key."

And ADR-006's Tier 1 row — "encrypted copy to a second physical NAS, versioned, verified, restore-tested" — is now **aspirational, not implemented**. Either implement the copy or downgrade the ADR honestly. An architecture document claiming a protection that does not exist is worse than one that admits the gap.

### 2.2 The identity decision rests on an untested assumption · **Necessary**

The clarification says root will use email-based authentication. But ADR-001 records **Identity provider: Apple**, and tutorial §3.1.1 carries an unchecked question — does the email option create a Tailscale-native identity, or redirect to a third party? Checklist §A.1 lists this as **blocking**, precisely because switching later means re-enrolling every personal device.

So "root uses email auth" is currently the *hoped-for outcome of a test that has not been run*, not a decision.

Two things follow:

1. **Tailscale has no password login.** "Email-based" means a magic-link or passwordless flow. Root recovery therefore reduces to **control of the mailbox** — its MFA, its own recovery path, and whether its credentials live only inside Vaultwarden (the circular dependency §18.3 already warns about).
2. Run the §3.1.1 check before anyone enrolls. It is ten minutes and it is already on the blocking list.

**A dedicated passkey-recovery procedure is not necessary** — avoiding passkeys at root is a reasonable simplification, and family passkeys genuinely are disposable since the admin can remove and re-enrol a device. But the passkey dependency has been *replaced* by an email-account dependency that is documented nowhere. That substitution needs three lines in §18.3.

### 2.3 A secondary administrator still does not exist · **Necessary**

Untouched by any clarification, and the largest single point of failure. §18.2 already says it: *"A tailnet with one administrator who loses their phone and recovery codes is unrecoverable."* §A.4 has it unchecked. Combined with 2.2, the entire system currently hangs off one Apple ID and one mailbox.

### 2.4 IONOS MFA recovery is undocumented · **Necessary**

§18.3 correctly stores IONOS credentials both in Vaultwarden and offline. It does not mention the **MFA device or recovery codes**. If IONOS MFA is a TOTP seed held in Vaultwarden, and Vaultwarden is unavailable, you cannot reach IONOS to fix DNS — and DNS is what certificate renewal depends on. Same circular dependency §18.3 already guards against, one level deeper.

Two lines: add IONOS MFA recovery codes to the §18.3 offline table, and fill in the account-holder slot in §18.1, which is blank.

### 2.5 WebAuthn origin binding at the Vaultwarden rename · **Necessary**

Clarification #2 is right that the service does not move and risk is low. One edge case is real and is not what the brief describes.

WebAuthn credentials are bound to their **origin (RP ID)**. Passkeys or security keys registered under the old hostname are not "broken until certificates are corrected" — they are scoped to a different origin and **will never be offered** at `vault.brennbach.de`. Anyone using a passkey as their only second factor can lock themselves out of the vault at cutover.

§12.1 already says setting `DOMAIN` matters for WebAuthn; this is the user-facing consequence. Mitigation is one checklist line: **before the rename, everyone with WebAuthn 2FA saves their Vaultwarden two-factor recovery code; re-register passkeys after the move.**

Related, worth one sentence: the IP:port fallback is also a **different origin**, so it will not offer passkeys either, and browsers restrict WebAuthn over plain HTTP. The fallback is "read the vault with a password," not full parity.

---

## 3. Important improvements

### 3.1 Adopt an update policy · **Recommended**

Neither document mentions updates at all — a search returns nothing for auto-update, unattended, or upgrade outside the Caddy procedure. The brief is right to raise it.

| Component | Policy | Reason |
| --- | --- | --- |
| DSM **security-only** updates | **Auto** | Low risk, separable from full DSM, and these boxes hold the vault |
| DSM major version | Manual | Breaks packages, reverse-proxy rules, Docker |
| **Caddy** | **Manual, via §9.9 only** | See below — the most dangerous thing to auto-update here |
| Vaultwarden container | **Manual, deliberate** | Tier-1 datastore; upgrades can migrate the schema. Back up first |
| Jellyfin / Arr | Manual, batched | Arr database migrations; Jellyfin transcode-config changes |
| Synology Tailscale package | Auto acceptable | Protocol drift is worse than update risk; note it restarts the link |
| macOS security responses | Auto | Low risk |
| macOS major version | Manual, planned | Can reset `launchd` state and break daemon assumptions |
| qBittorrent | Auto acceptable | Behind its own VPN, replaceable |

**Caddy is the counter-intuitive one.** It is a custom `xcaddy` build carrying the IONOS DNS module (§9.1). No package manager can update it correctly, and an automatic update would **silently drop the DNS plugin** — producing a Caddy that starts cleanly and cannot renew anything, discovered 60 days later when certificates expire. §9.9 exists precisely for this, with module verification, config validation against the new binary, and `caddy.prev` rollback. The owner's instinct to auto-update Caddy should be inverted: it is the one component that must stay manual.

**A nuance worth stating.** The owner rates auto-updates most important for "internet-facing supporting infrastructure." This architecture has **no internet-facing services** — §14 verifies that on both IPv4 and IPv6. The usual argument for aggressive auto-update, drive-by exploitation of an exposed service, mostly does not apply. The realistic threat is a compromised LAN device or a malicious dependency. That argues for *prompt but reviewed* updates on the two components holding data, and *deliberate* updates on Caddy — not blanket automation.

**Staged updates and rollback: not needed as a formal process**, with one addition. Caddy already has rollback (§9.9). Add the same two-line pattern for Vaultwarden: record the current image tag before pulling, so rollback is a `docker run` with the old tag. §17.5 already carries "Updates worth applying" as a biweekly manual item — attach this table to it.

### 3.2 Document the Mac mini's true blast radius · **Recommended**

Architecture §10 accepts the single-resolver limitation. It understates the rest: the Mac mini is simultaneously the resolver, the reverse proxy, the ACME client for every NAS certificate, Jellyfin, and the Arr stack. Losing it removes **all named access at all three sites** — not just its own services.

Mitigating this properly is not worth it for a family homelab. Documenting it honestly costs one sentence, and it changes how urgently someone treats a Mac mini failure at 22:00.

### 3.3 A DNS fallback that is not a second resolver · **Recommended**

Deferring a second resolver is the right call. But when dnsmasq is down, every name fails everywhere for everyone. Tailnet IP addresses still work — SSH to the Mac by tailnet IP needs no DNS — so the administrator is not locked out. The family is.

Cheap mitigation, no new infrastructure: keep a **ready-made `/etc/hosts` block** in §0 mapping the six or so tailnet addresses to their names, printed with the §18 offline material. It turns a total outage into a per-device paste for whoever needs a service before the Mac is back.

### 3.4 Add a time-sync check, not an NTP procedure · **Recommended**

Genuinely absent from both documents. The risk is low — macOS and DSM both run NTP by default, and drift would need to reach minutes to matter.

Where it would bite: **TOTP codes** in Vaultwarden (±30 s window), certificate validity checks, JWT and WebAuthn expiry. The realistic trigger is not gradual drift but a **NAS with a dead RTC battery rebooting to an epoch date**, which fails TLS on everything at once and presents as a baffling certificate error.

**A formal NTP validation step is not justified.** Add roughly three lines to the §17.2 health check: compare each host's clock, warn above 60 seconds' skew. The Mac's time already arrives free in the §17.1 status file.

### 3.5 Keep the Tailscale policy backed up — in the document · **Recommended**

Worthwhile, because that policy is the single artifact encoding all access control and it lives only in the console. But it needs no export tooling: the JSON is already in tutorial §4.2, so **the document is the backup**.

Add one yearly item to §17.5: *"Console policy still matches §4.2; paste the current policy back into the document if it drifted."* Tags and grants need no separate export.

---

## 4. Nice to have

- **Optional** — Tailscale re-enrollment runbook. Agreed that no runbook is needed; manual repair is acceptable and this is rare (addresses are sticky across `tailscale up`; they change on delete-and-re-enrol). But record the blast radius as a table, because it is more places than "update references" suggests: dnsmasq `host-record` lines (§7.2), the dnsmasq bind address (§7.3), the Tailscale split-DNS nameserver, `inventory.env`, and **NAS firewall rules 2–4 on every NAS** (§13.2), which pin to the Mac's specific address. The firewall entries fail *silently as timeouts* — §B already lists "resolves but times out" as a symptom. Five places across four devices, one of which fails invisibly.
- **Optional** — record the domain's auto-renew state and a payment method that will not expire (§2.3 already covers lapse). A `.de` lapse is slow, silent, and the least recoverable failure in the system.
- **Optional** — note that IONOS DNS failure is not sudden. Existing certificates remain valid up to 90 days and Tailscale connectivity is wholly independent of IONOS. What breaks is *renewal*. Worth stating because it converts a panic into a scheduled repair.

---

## 5. Tests to remove, keep, or add

**Remove — Optional, agreed:**

- SMB sustained-throughput measurements, onsite and cross-site (§12.3.2). Media streaming is the workload.
- IPv6 privacy-address rotation policy testing. The design keys on Tailscale identities.
- Backup capacity planning as a distinct activity. §17.2 already samples NAS storage — keep the check, raise the threshold, write nothing new.
- DNS-policy persistence testing after re-enrollment. Low likelihood, low consequence, agreed.

**Keep — Necessary, despite the clarifications:**

- **§14.2 external scan on public IPv6, every global address, every host.** This is *not* the same as IPv6 privacy-address policy and must not be folded into it. IPv6 gives every NAS a globally routable address; an IPv4-only scan proves nothing, and the entire "no public exposure" claim rests on this test. Architecture §6 already argues exactly this. Stays blocking on §A.2.
- **§12.3.1 DS file through the reverse proxy**, including cross-nation. Blocking on §A.1. It is the family's primary file path and the whole QuickConnect migration depends on it — it is not a "large transfer" test.
- **Reconnect after sleep, for DS file only.** Phones sleep constantly and this is the primary path. One checkbox.
- **§1.2b reauthentication flow.** Personal devices retain key expiry by design, so this happens to every family member roughly twice a year. Better known before rollout.
- SMB reduced to two boxes: mounts in Finder, mounts in iOS Files. Drop the rate measurements.

**Add:**

- **Necessary** — Vaultwarden 2FA recovery codes saved before the hostname change (§2.5 above).
- **Necessary** — verify the Tier-1 archive actually lands on a second physical device, and restore from *that* copy, not the local one. §16.2's restore test currently proves the archive is good; it does not prove it exists anywhere else.
- **Recommended** — clock-skew check in §17.2.

---

## 6. Proposed additions to the implementation tutorial

| § | Change | Priority |
| --- | --- | --- |
| §16.1 | Replace the Hyper Backup paragraph with a concrete off-box copy (rsync over tailnet, or Shared Folder Sync), plus encryption if it leaves the household | **Necessary** |
| §16.5 | Rewrite — currently instructs configuring Hyper Backup that does not exist | **Necessary** |
| §12.1 | Add step 0: everyone with WebAuthn 2FA saves their recovery code before the rename; re-register passkeys after | **Necessary** |
| §18.1 | Fill in the blank account-holder and secondary-administrator slots | **Necessary** |
| §18.3 | Add IONOS MFA recovery codes; add the root mailbox recovery path; remove the Hyper Backup key row | **Necessary** |
| §A.3 | Replace the Hyper Backup checklist line with "off-box copy verified, restored from the remote copy" | **Necessary** |
| §3.1.1 | Note that email sign-in makes root recovery a *mailbox* dependency, and record where that mailbox's recovery lives | **Necessary** |
| §17.5 | Attach the update-policy table; add the yearly "policy still matches §4.2" item | **Recommended** |
| §17.2 | Clock-skew check, warn above 60 s | **Recommended** |
| §0 | A ready-to-paste `/etc/hosts` fallback block | **Recommended** |
| §12.1 | Note that the IP:port fallback is a different WebAuthn origin — password access, not full parity | **Recommended** |
| §4.3 | Table of the five places a changed Mac tailnet address must be updated | **Optional** |
| §12.3.2 | Reduce SMB proofs to "mounts in Finder / mounts in iOS Files" | **Optional** |

## 7. Proposed additions to the architecture document

| § | Change | Priority |
| --- | --- | --- |
| ADR-006 | Tier 1 currently claims an off-box encrypted copy that does not exist. Implement it, or state the gap plainly | **Necessary** |
| §3 | One sentence: NAS-hosted services keep a LAN IP:port fallback; Mac-hosted services do not — they are loopback-bound and reachable only by name through the proxy | **Necessary** |
| §10 | Add: a Caddy or certificate failure removes Jellyfin and the Arr stack entirely; there is no IP:port fallback and the SSH-tunnel workaround is admin-only | **Necessary** |
| §10 | Expand the single-resolver limitation into the Mac mini's full blast radius (resolver + proxy + ACME + Jellyfin + Arr) | **Recommended** |
| §4 | New ADR-009 recording the update policy, and specifically why Caddy must **not** auto-update | **Recommended** |
| §8 | Record that root identity recovery depends on the mailbox, not on a passkey | **Recommended** |

---

## 8. Assumptions still unsafe or insufficiently tested

1. **"Email sign-in gives a third-party-free identity."** Unverified (§3.1.1), blocking (§A.1), and expensive to reverse — switching later re-enrols every device. The clarification treats the outcome as settled.
2. **"Two duplicated drives protect the vault."** Refuted by ADR-006's own opening line. Highest-consequence assumption in the brief.
3. **Whether the two 8 TB drives are in one chassis or two.** Unstated, and it changes the Tier-1 risk by an order of magnitude.
4. **"Vaultwarden backups may occasionally be exported to trusted family members."** This is a genuine off-site tier and better than nothing — but "occasionally" is not a cadence, and an unencrypted export is a plaintext vault in someone else's house. Make it encrypted, dated, and yearly; §18.3 already has the row for it.
5. **A secondary administrator exists.** Required by §18.2, unchecked in §A.4, unaddressed by any clarification.
6. **IONOS MFA is recoverable without Vaultwarden.** Untested circular dependency.
7. **VideoToolbox works headless** (§1.3) and **the Arr apps run natively on Apple Silicon** (§1.5). Both still open proof tests, unrelated to the clarifications, still blocking.

---

## 9. Single points of failure — remaining, ranked

Architecture §10 records some already. In order of consequence:

1. **The administrator.** §18.2 demands a secondary; §A.4 unchecked. Top SPOF, untouched by the clarifications.
2. **The Apple ID or mailbox behind the tailnet owner account.** Documented nowhere. Everything else is downstream of it.
3. **The Mac mini.** Resolver + reverse proxy + ACME client + Jellyfin + Arr. Loses all named access at all three sites.
4. **The single NAS holding both the vault and its backups.** Newly created by clarification #7.
5. **Domain / IONOS.** Accepted, reasonable.
6. **Tailscale control plane.** Accepted in ADR-001, reasonable.

---

## Summary

The clarifications are mostly well-judged. Seven of the nine justify closing or downgrading the original concern, and the removed tests should genuinely be removed — the plan was over-testing SMB, IPv6 addressing policy, and DNS persistence for a household that streams media.

Two things should not be accepted as stated:

- **Clarification #7 removes the only off-box copy of the password vault** and leaves three documents referring to a backup mechanism that no longer exists. The fix is small — the vault is tens of megabytes and the versioned archives already exist — but it is not optional.
- **Clarification #1 treats an untested identity question as decided**, and quietly moves root recovery from a passkey onto a mailbox that no document mentions.

Everything else is a documentation change measured in lines, not days. The largest remaining risk is unchanged by any of this and is already written in the plan: there is still only one administrator.
