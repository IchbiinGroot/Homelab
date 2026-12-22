# Install, uninstall & rollback

> **Status:** Decided 2026-12-22 (from `PLANNING_GAPS.md` §1.2, §1.5, §7, §4).
> Fresh-machine install is Phase 4; this file is its spec. Bootstrap order
> detail (chicken-and-egg) is partly still to fix — see §5 and
> `OPEN_QUESTIONS.md` Q-INST1.

## 1. The one command

After a wipe, the only human action is:

```sh
homelab install --env path/to/env
```

Everything else is installed on the go: **XCode Command Line Tools,
Homebrew, Caddy (xcaddy build), and all services.** No Nix, no shell
scripts, no `cargo`/`rustc` on the target. Homebrew is installed as the
admin user, never via `sudo`, before any brew formula exists; `go`/`xcaddy`
follow, then the Caddy build, then the `svc` user, then plists — the exact
sequence is fixed (see §2) and is refined in Phase 4 planning.

## 2. Fixed order, idempotent, rollback-capable

- Install runs in a **fixed order** (required by runtime-generated secrets:
  apps first, keys generated, then consumers). Already-installed steps are
  skipped, but order is never changed by skipping.
- Every step verifies before skipping, so a halfway-failed install leaves a
  **re-runnable** state. Re-running `install` two times in a row must yield
  the same system (idempotency is a test, not a hope).
- **Rollback must be possible for all changes, except user generation**
  (creating/deleting the `svc` user is not rolled back automatically — it is
  handled explicitly by `uninstall`). Rollback is exercised in integration
  testing, not just designed: install → rollback → install must be repeatable
  without manual cleanup.
- The `--env` file is deleted only at the **end of the entire install
  process**, after success (`CONFIG_AND_SECRETS.md` §2).

## 3. Interactive parts (install is not fully unattended)

- **NetBird setup key is prompted for interactively** in the terminal during
  install. The key is entered by the human and **never stored** by Rust.
- The generated **`svc` password is printed** in the terminal so the executor
  can document it. No plaintext password file is written (supersedes the
  earlier file-based idea — see `CONFIG_AND_SECRETS.md` §3).
- **FileVault** is done manually by the human (auto-login requires it off).
  Install must not attempt to toggle it silently.
- At the end, install prints **all remaining manual steps** (e.g. FileVault
  off, Full Disk Access grant for Jellyfin, NetBird login if deferred) so
  nothing is left implicit.

## 4. Uninstall

Two modes, both **always ask for confirmation** (no silent wipe):

1. **Everything (clean wipe)** — removes plists, service folders, generated
   config, split secrets, `svc`-related state (except what §2 excludes from
   automatic rollback; see Q-INST2 for the exact user/`kcpassword`
   contract).
2. **Specific apps only (and their data)** — removes one named app and its
   data folder, leaving everything else running. This mode exists for
   integration testing of installs, so it must be safe to use repeatedly
   against a test system.

The old `teardown.sh` modes map as: `--keep-nix` → gone (no Nix in the
target); `--old-only` → gone (first-attempt legacy); `--keep-app` →
subsumed by mode 2 (keep everything except the named apps). The exact flag
surface and what "everything" includes (svc user, `/etc/kcpassword`, data
directories, plists, Homebrew leftovers) is still to be pinned —
`OPEN_QUESTIONS.md` Q-INST2. The current CLI sketch
(`homelab uninstall [--keep-apps] [--yes]`) is provisional and does not yet
express mode 2.

## 5. Still to fix before Phase 4

- Exact bootstrap sequence and where a halfway failure leaves the machine
  (builds on §2; Q-INST1).
- FDA prompt UX: when install prompts, how the grant is verified before
  declaring success (symptoms only — see `UPDATE_AND_BACKUP.md` §4).
- Per-job env/log-path table confirmation (`SERVICE_REGISTRY.md` §4).
- `.env` split table finalisation (destination/owner/mode per secret).
