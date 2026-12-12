# Changelog

## Unreleased
- Docs: Tailscale remote-connection guide (owner account, router install, per-agent device, 2FA + manual approval + narrow ACL example, public-key-only rule, test and revoke steps) and an explanation of why the global switches are dry-run in this version, in both READMEs.

## v0.1.1-beta (2026-12-12) — independent-review hardening
- Access levels: **limited no longer writes DHCP/DNS** (read-only +
  diagnostics only); **full is documented as root-equivalent**.
- Duplicate SSH key bodies are refused; key removal matches body+comment.
- Package install now registers the per-minute tick cron, creates
  state dirs (700) and config (600), enables the service; package
  removal deletes profiles and its cron line (not on upgrade).
- Master switch now cuts/restores all real agent profiles too; the
  banner counts profiles instead of claiming a simulated full cut.
- Fail-closed grant expiry, native lock, checklist coverage (named
  firewall sections, `src='*'`, key options in fingerprint,
  PasswordAuth `0`, HTTPS redirect), targeted session destroy,
  UI error/busy handling, and CI release-job separation with pinned
  actions, version/tag check and lint.
## v0.1.0-beta (2026-12-11) — first public release
- First public beta: per-agent profiles with real SSH/Panel cut and
  restore, temporary grants that stay cut after expiry, immediate
  session termination on SSH cut, fingerprint key baseline, security
  checklist, bilingual EN/FA panel.
- Internal adversarial security review and live attack tests completed
  before release; independent external review invited.

## Immediate session termination on SSH cut (2026-12-11 night)
- Cutting a profile's SSH (manual toggle, grant expiry via tick,
  profile delete) and the phase-2 test-profile SSH cut now first
  remove/set aside the key line, then terminate established SSH
  sessions, so reconnect is rejected and the cut is immediate.
  Dropbear sessions are root and not reliably attributable to a
  key, so all dropbear session children are closed (delayed,
  detached; listener, LuCI/rpcd and valid keys untouched —
  legitimate holders reconnect at once). History logs the close.
- Live-tested with a disposable profile: established session died
  on manual cut, on grant expiry and on delete; reconnect with
  the cut key rejected (Permission denied); hatch reconnect and
  LuCI/rpcd unaffected; final dry-run, 0 profiles, checklist 100.

## Security review fixes (2026-12-11 night)
- Access levels redefined with real safe ACL subgroups (readonly:
  status views, no write; limited: +DHCP/DNS/diagnostics; full:
  +network/wireless/firewall UCI; never agent-switch or other access-control panels,
  SSH keys, cron, packages, flashing or root password). The old
  broad group names do not exist on OpenWrt 25.12 and several
  system subgroups are root-equivalent.
- Removed predictable /tmp pubkey temp file (symlink attack
  surface); pubkey is inline, strictly validated and shell-quoted,
  core re-validates field by field.
- Key baseline by fingerprint (hash of type+body); profile keys
  recognised by manifest fingerprint. A foreign key reusing a
  trusted comment is now flagged unknown (live-tested).
- Profile create + grant duration atomic in profile_create
  (no fail-open window).
- Uninstall deletes all profiles first and refuses while the
  phase-2 test profile remains; mktemp in delete scripts;
  aside/backup cleanup.
- Checklist hardening: standard WAN rule name must match
  proto/port, disabled rules/redirects ignored, all dropbear
  instances checked, locked root hash handled.
- Atomic authorized_keys/passwd edits, mutation lock,
  manifest-loss recovery via slug-derived names,
  /etc/agent-switch in sysupgrade keep list, expired grant cut at
  boot, ucode input validation, explicit file permissions.
- Live attack tests passed on the real router (25 malicious
  inputs rejected, HTTP/rpcd session denial for the profile user,
  comment-spoof detection, grant expiry and manual cut stay cut,
  clean delete). See docs/SECURITY-REVIEW-FA.md.

## Phase 3 (2026-12-11) — per-agent profile wizard
- Agents section in the panel (bilingual EN/FA): profile cards with
  level badge, ssh/panel toggles, temporary-grant chips
  (off/30m/1h/2h/8h) and delete with confirm; Add Agent wizard
  (name, level with explanation, optional SSH public key, optional
  duration) with a permanent "SSH key = root terminal" warning.
  Form state survives polling (poll pauses while the wizard is open).
- Core: `profiles`, `profile_create`, `profile_set`,
  `profile_grant`, `profile_delete` — real and scoped per profile in
  any global mode. UCI `config agent '<slug>'` (max 8, slug regex,
  reserved names refused), user `agent-<slug>` (/bin/false, locked
  password), rpcd login with level ACL allowlist (never
  agent-switch/package-manager/attendedsysupgrade),
  optional key line `agent-<slug>` after timestamped backup,
  manifest per profile, rollback on partial creation, delete
  removes only manifest items and verifies neighbours untouched.
- Tick expires per-profile grants: ssh+panel cut for real, stays cut.
- ucode: strict slug/level/minutes/path/state validation, pubkey
  single-line charset/type/length validation via a 0600 temp file
  the core consumes; kv parser accepts digits/hyphens in keys.
- ACL: read += profiles; write += profile_create/profile_set/
  profile_grant/profile_delete. Banner now notes profiles are real
  even in dry-run. Checklist treats owner-created agent keys as
  known, not unknown.

## 0.1.0 — phase 1 (dry-run)

- Initial router-only panel: master switch, SSH Key / Panel User /
  Tailscale Tunnel path switches, active-session estimate with
  "Cut all", read-only mode flag — all dry-run (desired state in UCI
  + history log only, no real access path is modified).
- Temporary access grants (30 min / 1 h / 2 h / 8 h) with cron-tick
  expiry (dry-run).
- Read-only security checklist with score: root password, SSH
  password auth, unknown SSH keys vs owner baseline, LuCI HTTPS,
  WAN open ports, Tailscale presence.
- Bilingual EN/FA in-panel UI (FA is RTL); OpenWrt language untouched.
- Root-only rpcd ACL; ucode backend with strict whitelist validation;
  POSIX sh core with no extra dependencies.
- Standard OpenWrt LuCI package layout; side-by-side install and
  uninstall scripts with timestamped backup and rollback notes.

## Phase 2 (2026-12-11) — test-profile real actions
- `mode=test`: SSH/panel/master/grant/read-only act for real ONLY on the
  disposable `agenttest` profile (`agent-switch-test` key line + `agenttest`
  rpcd login). Tailscale toggle remains simulated. Default stays dry-run.
- Safety auto-restore: a manual real cut restores itself after 15 minutes
  if left cut. Fixed 2026-12-11 evening: grant expiry no longer arms this
  restore (it previously would have silently re-enabled access 15 minutes
  after a temporary grant ended); an expired grant now stays cut.
- Grant expiry cuts ssh+panel for real in test mode (1-minute grant allowed
  via ubus for testing; UI chips unchanged).
- UI: mode banner, actual ssh/panel state dots in test mode, read-only
  On/Off labels, language change no longer writes history.

## Checklist fix + key baseline button (2026-12-11 night)
- WAN check no longer flags stock OpenWrt allow rules (DHCP/DHCPv6,
  ICMP/ICMPv6, IGMP/MLD, IPsec ESP/ISAKMP, ping) as open ports, by
  rule name and by safe characteristics (ICMP/ESP proto, UDP 68/546).
  Real exposure still flags: non-standard WAN ACCEPT rules, WAN port
  forwards (redirects), WAN zone input ACCEPT. New keys:
  `wan_standard_rules`, `wan_redirects`, `wan_zone_input_accept`;
  `wan_open_ports` is now the non-standard count only.
- Checklist is scored out of 5 checks (root password, SSH password
  off, key baseline, LuCI HTTPS, no WAN exposure); an unset baseline
  counts as a failed setup check instead of shrinking the total.
- New root-only `baseline` ubus method + bilingual panel button
  "Set key baseline / ثبت خط مبنای کلیدها": records current
  authorized_keys comments (never key material) + timestamp as
  owner-trusted, with confirm dialog listing current keys. When set,
  the panel shows baseline date + trusted key count and a re-set
  button. Baseline is never set automatically.
- Manual cut stays cut (owner decision 2026-12-11): no auto-restore.
