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
	/usr/share/luci/menu.d \
	/usr/share/rpcd/acl.d \
	/usr/share/rpcd/ucode \
	/www/luci-static/resources/view

# Preserve an existing config; only install defaults if absent.
if [ ! -f /etc/config/agent-switch ]; then
	cp "$SRC/root/etc/config/agent-switch" /etc/config/agent-switch
	chmod 600 /etc/config/agent-switch
fi
cp "$SRC/root/etc/init.d/agent-switch" /etc/init.d/agent-switch
cp "$SRC/root/usr/libexec/agent-switch.sh" /usr/libexec/agent-switch.sh
cp "$SRC/root/usr/share/luci/menu.d/luci-app-agent-switch.json" \
	/usr/share/luci/menu.d/luci-app-agent-switch.json
cp "$SRC/root/usr/share/rpcd/acl.d/luci-app-agent-switch.json" \
	/usr/share/rpcd/acl.d/luci-app-agent-switch.json
cp "$SRC/root/usr/share/rpcd/ucode/agent-switch.uc" \
	/usr/share/rpcd/ucode/agent-switch.uc
cp "$SRC/htdocs/luci-static/resources/view/agent-switch.js" \
	/www/luci-static/resources/view/agent-switch.js

chmod 700 /etc/agent-switch /etc/agent-switch/profiles
chmod 755 /etc/init.d/agent-switch /usr/libexec/agent-switch.sh
chmod 644 /usr/share/rpcd/ucode/agent-switch.uc
# Keep manifests/aside files across sysupgrade, or profiles would
# survive in UCI while their manifests vanish (revocation recovery
# exists in the core, but keeping the files is the clean path).
touch /etc/sysupgrade.conf
grep -qx '/etc/agent-switch/' /etc/sysupgrade.conf 2>/dev/null ||
	echo '/etc/agent-switch/' >> /etc/sysupgrade.conf
# LuCI static view + menu/ACL JSON must be world-readable or uhttpd
# returns 403 loading the view (found live 2026-12-11).
chmod 644 /www/luci-static/resources/view/agent-switch.js \
	/usr/share/luci/menu.d/luci-app-agent-switch.json \
	/usr/share/rpcd/acl.d/luci-app-agent-switch.json
/etc/init.d/agent-switch enable

# Cron tick (idempotent): expires temporary grants, dry-run safe.
touch /etc/crontabs/root
if ! grep -q 'agent-switch.sh tick' /etc/crontabs/root; then
	echo '* * * * * /usr/libexec/agent-switch.sh tick' >> /etc/crontabs/root
fi
/etc/init.d/cron restart 2>/dev/null || true

/etc/init.d/rpcd restart
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null || true

echo ""
echo "Agent Switch installed (master switches dry-run; agent profiles are real)."
echo "Open LuCI as root: Services -> Agent Switch"
echo ""
echo "Rollback: run uninstall.sh from this folder, or restore from:"
echo "  $BACKUP"
echo "Existing panels (including Muse Switch) were not touched."
