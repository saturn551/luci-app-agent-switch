# Agent Switch for OpenWrt

**English** | [فارسی](README-FA.md)

**Your AI assistant's access to your router, fully in your hands.**

![Agent Switch LuCI panel](docs/screenshots/agent-switch.png)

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
SHA-256 checksums.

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

## Connecting an agent remotely with Tailscale

Agent Switch is not itself a connection service; it is the owner's
control panel. A remote agent reaches the router through Tailscale and
logs in with its own identity (its own SSH key and LuCI user).

**Prerequisites:** an OpenWrt router with Agent Switch, a Tailscale
account for the owner, and an agent able to run SSH (a plain chatbot
cannot connect).

1. **Owner account:** create an account at tailscale.com and enable
   two-factor authentication (2FA). In the Tailscale console, turn on
   manual device approval so no device joins your network without your
   approval.

2. **Install on the router** (as root):

```sh
apk add tailscale        # OpenWrt 25.12+
opkg install tailscale   # older releases
/etc/init.d/tailscale enable
/etc/init.d/tailscale start
tailscale up
```

Open the login link and approve the router device in the console. The
router gets a `100.x.y.z` address; the agent reaches it at that address.

3. **Agent device:** the agent installs Tailscale on its own system and
   joins as a separate device — either invited into your tailnet, or
   with its own account and the router device shared to it. Each agent
   gets its own device so it can be cut separately. Approve a new
   device only when you are sure it belongs to that agent.

4. **Restrict with ACLs:** Tailscale's default policy lets every device
   reach every other device. Narrow it so the agent device can reach
   only the router's SSH (22) and LuCI (443) ports, not your whole home
   network. Example in the Tailscale console, Access Controls:

```json
{
  "acls": [
    { "action": "accept", "src": ["autogroup:owner"], "dst": ["*:*"] },
    { "action": "accept", "src": ["tag:agent"],
      "dst": ["tag:router:22", "tag:router:443"] }
  ]
}
```

Tag the router device `tag:router` and the agent device `tag:agent`,
and set the tag owners in `tagOwners`.

5. **Agent public key:** the agent generates an SSH key pair on its own
   system. The private key stays with the agent and is **never sent**;
   it gives you only the public key. In Agent Switch, add the agent,
   choose name, access level and temporary duration, and paste the
   public key. Set its panel password yourself:
   `passwd agent-<name>`.

> **Golden rule:** the router root password and anyone's private key
> are never shared. The agent gives only its public key.

6. **Test:** have the agent connect over the tunnel to the router's
   `100.x.y.z` address via SSH and LuCI. Then turn off its profile SSH
   switch in the panel and confirm reconnect is rejected; turn it back
   on.

7. **Revoke completely:** delete the profile in the panel (its key and
   user are removed), delete the agent device in the Tailscale console,
   and withdraw the invitation if you sent one.

## Why are the global switches dry-run?

The panel's global switches (SSH Key, Panel User, Tailscale Tunnel and
the master switch) are **dry-run/monitor** in this version: desired
state and history are recorded, but no real access path is modified.
The reason is the owner's own safety: if the global Tailscale switch
were real and the owner turned it off while testing, their own remote
tunnel would drop and they could no longer reach the router. The owner
must never lock themselves out.

**Per-agent profile actions are real:** SSH/Panel cut and restore,
temporary grants and delete all execute for real, immediately.

On the roadmap, the global switches become real with safeguards: a
clear warning and second confirmation before cutting, a check that the
owner has local panel access, and automatic rollback if the owner does
not confirm within a short window.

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
