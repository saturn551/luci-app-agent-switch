#!/bin/sh
# Agent Switch — uninstaller.
# Removes ONLY agent-switch files and its cron line. It explicitly
# refuses to touch muse-switch or any other panel/access path.
set -eu

# Never leave agent access behind without its control panel:
# delete every wizard profile (user, login, key line) first, using
# the core's own scoped deletion. Refuse while the phase-2 test
# profile exists (delete-test-profile.sh handles that identity).
if [ -x /usr/libexec/agent-switch.sh ]; then
	if grep -q '^status=created' /etc/agent-switch/test-profile.manifest 2>/dev/null; then
		echo "Refusing: test profile still exists. Run delete-test-profile.sh first." >&2
		exit 1
	fi
	slugs="$(/usr/libexec/agent-switch.sh profiles | sed -n 's/^profiles_list=//p')"
	for slug in $slugs; do
		echo "Deleting agent profile: $slug"
		/usr/libexec/agent-switch.sh profile_delete "$slug" >/dev/null ||
			{ echo "Refusing: could not delete profile $slug" >&2; exit 1; }
	done
fi

for f in \
	/etc/init.d/agent-switch \
	/usr/libexec/agent-switch.sh \
	/usr/share/luci/menu.d/luci-app-agent-switch.json \
	/usr/share/rpcd/acl.d/luci-app-agent-switch.json \
	/usr/share/rpcd/ucode/agent-switch.uc \
	/www/luci-static/resources/view/agent-switch.js
do
	case "$f" in *muse-switch*)
		echo "Refusing to touch $f" >&2; exit 1 ;;
	esac
	rm -f "$f"
done

# Remove only our cron line.
if [ -f /etc/crontabs/root ]; then
	tmp="$(mktemp /tmp/agent-switch-cron.XXXXXX)"
	grep -v 'agent-switch.sh tick' /etc/crontabs/root > "$tmp" || true
	cat "$tmp" > /etc/crontabs/root
	rm -f "$tmp"
	/etc/init.d/cron restart 2>/dev/null || true
fi

/etc/init.d/rpcd restart 2>/dev/null || true
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null || true

echo "Agent Switch removed."
echo "Kept on purpose (delete manually if you want):"
echo "  /etc/config/agent-switch"
echo "  /etc/agent-switch/ (history log)"
echo "No other panel or access path was touched."
