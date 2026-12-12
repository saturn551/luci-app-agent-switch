# Security — Agent Switch

## What this is

Agent Switch is a manual access-control panel for an AI assistant that
the router owner has deliberately given access to their OpenWrt
router. It makes that access visible and revocable by the owner, from
the router itself, with no cloud dependency.

## Phase 1: dry-run

Phase 1 changes **nothing** about real access. Switches record
desired state in UCI and a history log; detection is read-only.
Installing phase 1 cannot lock the owner out and cannot cut (or
grant) assistant access. Do not rely on phase 1 switches for actual
revocation.

## Threat model

In scope:

- The owner wants to grant, time-limit, read-only-limit and revoke an
  assistant's router access paths (SSH key, LuCI user, Tailscale)
  without editing config files by hand.
- The assistant is cooperative but powerful: access should be
  just-in-time and just-enough, visible, and revocable in one action.
- Accidental over-permissioning: permanent root keys, broad LuCI
  users, default allow-all tailnet policies, unknown SSH keys.

Out of scope / not guaranteed:

- **Containment of a malicious root-level agent.** If an agent already
  has root, it can plant a differently-named key, user or cron entry
  that a switch panel does not remove. Agent Switch is a control and
  visibility tool, not a sandbox. Unknown-key/session detection
  (phase 2) narrows, but does not eliminate, this gap.
- Compromise of the router root password, the owner's Tailscale
  account, or the owner's devices. Panel security depends on a strong
  root password; enable Tailscale 2FA, manual device approval and
  narrow ACLs/grants instead of the default allow-all policy.
- Physical access to the router.

## Design rules

- Panel is root-only via rpcd ACL (`luci-app-agent-switch` group). The
  assistant's own LuCI user must never hold this group, or it could
  re-enable itself.
- Backend validates every argument against a whitelist; the shell core
  re-validates. No user input reaches a shell unquoted.
- Least privilege by default in later phases: separate agent user and
  key, read-only level enforced in the backend, temporary grants that
  expire on their own.
- Fail visible, never fail silent: unknown states are reported as
  unknown, history is append-only from the panel's perspective and
  capped, and the owner must never be locked out of the local panel.
- No secrets in the package: no keys, passwords or network addresses
  are shipped. Detection reports authorized_keys **comments only**,
  never key material.
- No `curl | sh` installs. Releases ship as apk/ipk packages with
  checksums (phase 0.3).

## Reporting

Until the public repository exists, report issues to the maintainer
directly. Please do not include keys, passwords or tailnet addresses
in reports.

## Phase 2 test mode scope
In `mode=test` the only real mutations are: removing/restoring the single
`agent-switch-test` line in `/etc/dropbear/authorized_keys`, and
removing/restoring the single `agenttest` rpcd login (backed up under
`/etc/agent-switch/`, mode 600). It refuses to act without the test-profile
manifest. Note: a key line in dropbear's authorized_keys authenticates as
root on OpenWrt, so the test private key is root-equivalent while the
profile exists — keep it private and delete the profile after testing
(`delete-test-profile.sh`, then set mode back to dry-run).

## Phase 3 per-agent profiles

Profile actions are real in any global mode and scoped to one
profile: its own `agent-<slug>` key line, rpcd login and system
user entries, recorded in `/etc/agent-switch/profiles/<slug>.manifest`.
Ops refuse to run without both the UCI `config agent '<slug>'`
section and a manifest naming exactly that profile's items; delete
removes only manifest items and logs whether neighbouring logins/
neighbouring logins and keys are unchanged. Creation validates slug,
level and public key before any write, refuses duplicates and
reserved names, caps profiles at 8, backs up `authorized_keys`
before appending, and rolls back partial state on failure.

Levels map to fixed LuCI ACL subgroup allowlists (verified on
OpenWrt 25.12, where broad `luci-mod-status/-network/-system`
groups do not exist and several system subgroups — ssh, cron,
init, flash, config — are root-equivalent): readonly = status
views only, no write list; limited = status views + diagnostics only, **no UCI write at
all** (DHCP/DNS write was removed in v0.1.1-beta: writing `dhcp`
can set `dhcpscript` and reach root code execution, and rpcd ACLs
cannot exclude single options); full = + network-config
(interfaces/wireless/firewall UCI, ifup/ifdown/wifi) and is
**root-equivalent** — treat a full profile like root. Profiles never receive
`luci-app-agent-switch`, other access-control panels, SSH-key, cron,
package-manager, attended-sysupgrade, flash or root-password
access, and a restored login backup is filtered through the same
allowlist. Full level can still disrupt the network or open
ports via UCI; that is inherent to the level.

Key baseline is by fingerprint (hash of key type+body), not
comment: a foreign key reusing a trusted comment is flagged
unknown (live-tested 2026-12-11). Profile keys are recognised by
manifest fingerprint. Public keys are passed inline with strict
validation and shell-quoting — never via a predictable temp file.
Create+grant are atomic, file edits are atomic, mutations are
locked, and uninstall deletes all profiles first.

Cutting SSH (manual, grant expiry, or profile delete) first
removes the key line, then terminates established SSH sessions,
so reconnect is rejected. Dropbear sessions land as root and
cannot be reliably attributed to one key, so ALL dropbear
sessions are closed (listener and LuCI untouched; legitimate
key holders reconnect immediately). Residual risks: LuCI may be HTTP on the LAN (owner's
choice — strong root password assumed); the global schedule,
after-power behaviour and Tailscale toggle are still simulated
(dry-run), only per-profile actions and grants are real. Internal
review 2026-12-11: see `docs/SECURITY-REVIEW-FA.md` in the repository. An independent
external review is recommended before public release.

**SSH key = root terminal, regardless of level.** The level limits
LuCI only; it is not a sandbox for SSH. The panel password starts
locked (`$p$agent-<slug>` with a locked shadow entry) until the
owner runs `passwd agent-<slug>`. Golden rule: never give an agent
the root password. A manual cut stays cut; only grant expiry cuts
automatically, and it also stays cut. This remains a control and
visibility tool, not containment of an already-root agent.

Reserved profile names (`muse`, `hatch`, `muse-switch`, `root`,
`admin`, …) are owner-protection defaults: they stop a profile from
shadowing the owner's own agent identity or access-control panels.
They are not credentials and grant nothing by themselves.

Grant deadlines use the router wall clock; a large NTP step can
shift expiry. Read-only/limited profiles can still see status
information (hostnames, MACs, logs) and limited diagnostics can
probe the LAN — grant them only to agents you trust with that.
