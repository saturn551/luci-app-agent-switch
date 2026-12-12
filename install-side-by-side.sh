#!/bin/sh
# Agent Switch — side-by-side installer for OpenWrt.
#
# Installs luci-app-agent-switch NEXT TO any existing panels. It only
# writes agent-switch paths and explicitly refuses to touch muse-switch.
# Installing this does not change any existing access path (keys,
# logins, Tailscale, firewall stay exactly as they are). Existing
# config (including phase 3 agent profiles) is preserved.
#
# Usage (on the router, as root, from the extracted agent-switch folder):
#   sh install-side-by-side.sh
set -eu

SRC="$(cd "$(dirname "$0")" && pwd)/luci-app-agent-switch"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="/root/agent-switch-backup-$STAMP"

# Safety: never touch the existing Muse Switch installation.
for p in /etc/muse-switch /usr/libexec/muse-switch.sh /etc/config/muse-switch; do
	case "$SRC" in *muse-switch*)
		echo "Refusing: source path mentions muse-switch." >&2; exit 1 ;;
	esac
	# We only verify we will not write there; existence is fine.
	: "$p"
done

if [ ! -d "$SRC/root" ]; then
	echo "Cannot find $SRC/root — run this from the extracted agent-switch folder." >&2
	exit 1
fi

echo "Backing up any pre-existing agent-switch files to $BACKUP"
mkdir -p "$BACKUP"
for f in \
	/etc/config/agent-switch \
	/etc/init.d/agent-switch \
	/usr/libexec/agent-switch.sh \
	/usr/share/luci/menu.d/luci-app-agent-switch.json \
	/usr/share/rpcd/acl.d/luci-app-agent-switch.json \
	/usr/share/rpcd/ucode/agent-switch.uc \
	/www/luci-static/resources/view/agent-switch.js
do
	if [ -e "$f" ]; then
		mkdir -p "$BACKUP$(dirname "$f")"
		cp -a "$f" "$BACKUP$f"
	fi
done

echo "Installing files..."
mkdir -p /etc/agent-switch /etc/agent-switch/profiles \
	/etc/config /etc/init.d /usr/libexec \
	/usr/share/luci/menu.d \
	/usr/share/rpcd/acl.d \
	/usr/share/rpcd/ucode \
	/www/luci-static/resources/view

# Install one file atomically: copy to a temp file in the SAME
# directory, set its mode there, then rename over the target.
# A crash/power cut mid-copy can never leave a truncated core,
# view or ACL in place, and rename replaces a planted symlink
# itself instead of writing through it.
install_file() { # src dest mode
	tmp="$(mktemp "$(dirname "$2")/.agent-switch.XXXXXX")" || return 1
	if ! cp "$1" "$tmp" || ! chmod "$3" "$tmp" || ! mv "$tmp" "$2"; then
		rm -f "$tmp"
		echo "Refusing: could not install $2" >&2
		return 1
	fi
}

# Preserve an existing config; only install defaults if absent.
if [ ! -f /etc/config/agent-switch ]; then
	install_file "$SRC/root/etc/config/agent-switch" \
		/etc/config/agent-switch 600
fi
install_file "$SRC/root/etc/init.d/agent-switch" \
	/etc/init.d/agent-switch 755
install_file "$SRC/root/usr/libexec/agent-switch.sh" \
	/usr/libexec/agent-switch.sh 755
install_file "$SRC/root/usr/share/luci/menu.d/luci-app-agent-switch.json" \
	/usr/share/luci/menu.d/luci-app-agent-switch.json 644
install_file "$SRC/root/usr/share/rpcd/acl.d/luci-app-agent-switch.json" \
	/usr/share/rpcd/acl.d/luci-app-agent-switch.json 644
install_file "$SRC/root/usr/share/rpcd/ucode/agent-switch.uc" \
	/usr/share/rpcd/ucode/agent-switch.uc 644
install_file "$SRC/htdocs/luci-static/resources/view/agent-switch.js" \
	/www/luci-static/resources/view/agent-switch.js 644

chmod 700 /etc/agent-switch /etc/agent-switch/profiles
# Keep manifests/aside files across sysupgrade, or profiles would
# survive in UCI while their manifests vanish (revocation recovery
# exists in the core, but keeping the files is the clean path).
touch /etc/sysupgrade.conf
grep -qx '/etc/agent-switch/' /etc/sysupgrade.conf 2>/dev/null ||
	echo '/etc/agent-switch/' >> /etc/sysupgrade.conf
# (LuCI static view + menu/ACL JSON are installed 644 above:
# world-readable or uhttpd returns 403 loading the view, found
# live 2026-12-11.)
/etc/init.d/agent-switch enable

# Cron tick (idempotent): expires temporary grants, dry-run safe.
# Exact whole-line match: a comment or a different schedule
# mentioning the core must not suppress our tick line.
mkdir -p /etc/crontabs
touch /etc/crontabs/root
if ! grep -qxF '* * * * * /usr/libexec/agent-switch.sh tick' /etc/crontabs/root; then
	echo '* * * * * /usr/libexec/agent-switch.sh tick' >> /etc/crontabs/root
fi
/etc/init.d/cron restart 2>/dev/null || true

/etc/init.d/rpcd restart
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null || true

echo ""
echo "Agent Switch installed (main switches dry-run, Tailscale simulated; agent profiles are real and the master switch cuts them)."
echo "Open LuCI as root: Services -> Agent Switch"
echo ""
echo "Rollback: run uninstall.sh from this folder, or restore from:"
echo "  $BACKUP"
echo "Existing panels (including Muse Switch) were not touched."
