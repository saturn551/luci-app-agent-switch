# Contributing

Thanks for your interest in Agent Switch.

- **Security issues:** please follow [SECURITY.md](SECURITY.md) — report
  privately first, and never include keys, passwords or network addresses.
- **Bug reports:** include your OpenWrt version, router model, package
  version and the exact steps to reproduce. Panel screenshots help.
- **Pull requests:** keep the core POSIX sh (BusyBox ash) with no new
  dependencies, validate all input strictly, and never weaken the rule
  that agent profiles must not reach the Agent Switch panel itself.
  A cut must stay cut; grant expiry must stay cut.
- **Translations:** the panel is bilingual EN/FA; new strings need both.
