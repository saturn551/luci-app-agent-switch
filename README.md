# Agent Switch for OpenWrt

**English** | [فارسی](README-FA.md)

**Your AI assistant's access to your router, fully in your hands.**

Agent Switch is a local-first LuCI panel for OpenWrt that lets the router
owner see and control how AI assistants reach the router. Each agent gets
its own profile — its own LuCI user, access level, optional SSH key and
temporary-access timer — and its own cut switches. No cloud, no account,
no subscription. The panel runs on the router and is root-only.

Bilingual English/Persian inside the panel (Persian is RTL); OpenWrt's own
language is not changed.

> **Status: v0.1.1-beta.** Built and live-tested on a real router,
> including an internal adversarial security review and live attack tests
> (see [docs/SECURITY-REVIEW-FA.md](docs/SECURITY-REVIEW-FA.md)).
> Independent external review is invited — see [SECURITY.md](SECURITY.md).

## Why

Tool-capable AI assistants can manage a home router over SSH and LuCI,
usually through a Tailscale tunnel. That is powerful — and it means an
agent may hold standing access to the most sensitive device in the home.
Agent Switch applies the "just in time, just enough" principle:

- **Per-agent identity** — never share the root password. Each agent has
  its own user, key and level, so revocation is clean and per-agent.
- **Temporary by design** — grant access for 30 min / 1 h / 2 h / 8 h;
  when it expires, access is cut and **stays cut** until you grant again.
- **A cut means cut** — a manual cut stays cut until you turn it back on.
  Cutting SSH first removes the key line, then closes established SSH
  sessions, so reconnect is rejected immediately.
- **Transparency** — a security checklist with score, unknown-key
  detection against an owner-approved fingerprint baseline, and a
  connect/disconnect history.

## Features

- **Agents wizard** — add an agent with name, LuCI access level
  (read-only / limited / full), optional SSH public key and optional
  temporary-access duration. Max 8 profiles; reserved and duplicate
  names are refused.
- **Per-agent switches** — SSH and Panel cut/restore per profile, real
  and immediate; temporary-grant chips; delete with confirm that removes
  exactly what the profile created.
- **Access levels (LuCI only)** — read-only: status views, no write;
  limited: + diagnostics only, no configuration write;
  full: + network/wireless/firewall configuration — **root-equivalent**
  (UCI write on network/firewall can lead to code execution as root). No level ever gets the Agent Switch panel itself, SSH
  keys, cron, package installation, flashing or the root password.
- **Security checklist (7 checks)** — root password set, SSH password
  login off, unknown SSH keys vs fingerprint baseline, LuCI HTTPS,
  WAN exposure (stock OpenWrt allow rules are not counted as open ports;
  non-standard WAN ACCEPT rules, port forwards and an accepting WAN zone
  are flagged).
- **Master panel** — master switch, SSH Key / Panel User / Tailscale
  Tunnel paths, active-session estimate, read-only mode and history.
  These global switches currently run in dry-run/monitor mode; per-agent
  profile actions are real in every mode.
- **EN/FA in-panel language toggle.**

> ⚠️ **SSH key = root terminal.** A key line in dropbear's
> `authorized_keys` logs in as root on OpenWrt, whatever the level says.
> The level controls the LuCI panel only. Add a key only for an agent you
> fully trust; leave it empty for panel-only access. This warning is
> shown in the wizard itself.

## Install

### Package (recommended once published)

```sh
# OpenWrt 25.12+ (apk)
apk add luci-app-agent-switch-*.apk
# Older releases (opkg/ipk)
opkg install luci-app-agent-switch_*.ipk
```

Release packages are built by GitHub Actions from this repository with
SHA-257 checksums.

### Manual (from source)

Copy this repository to the router and run as root:

```sh
sh install-side-by-side.sh
```

It backs up any pre-existing agent-switch files with a timestamp, copies
files to the standard paths, enables the init script, adds the cron tick
idempotently, restarts rpcd and clears the LuCI cache. Rollback:
`sh uninstall.sh` (deletes all agent profiles first).

Then open LuCI as root: **Services → Agent Switch**.

The panel password of a new agent starts locked. Set it yourself over
SSH: `passwd agent-<name>`. **Golden rule: never give an agent your root
password.**

## Security model and honest limitations

See [SECURITY.md](SECURITY.md) for the full threat model. In short:

- The panel is root-only; agent profiles never receive its ACL group and
  cannot re-enable their own access.
- Agent Switch is a **control and transparency tool, not containment**
  against an agent that already has root. An agent with root could plant
  persistence the panel does not remove; the fingerprint baseline and
  checklist exist to make that visible.
- Cutting SSH closes **all** established SSH sessions (dropbear sessions
  are not reliably attributable to a key). LuCI stays up and valid key
  holders reconnect immediately; the cut agent cannot.
- The global Tailscale toggle and schedule are simulated in this beta;
  per-agent SSH/Panel actions, grants and deletes are real.
- LuCI over HTTP on the LAN remains possible unless you force HTTPS
  redirect; a strong root password is assumed.

## Layout

```
luci-app-agent-switch/     OpenWrt LuCI package (Makefile, view, core)
install-side-by-side.sh    manual installer with backup/rollback
uninstall.sh               clean uninstall (profiles deleted first)
create-test-profile.sh     disposable test identity for live testing
delete-test-profile.sh     removes the disposable test identity
docs/                      security review report (Persian)
```

The core is POSIX sh (BusyBox ash) with no extra dependencies; the rpcd
backend is a thin ucode wrapper with strict whitelist validation.

## Roadmap

- External independent security review; fixes in the next release
- Real global Tailscale toggle and schedule enforcement
- Unknown-session / persistence anomaly alerts and notifications
- Setup wizard with auto-detection; clean-router test matrix
- Signed releases; submission to the OpenWrt packages feed

## License

Apache-2.0. See [LICENSE](LICENSE).
