#!/bin/sh
# Agent Switch — uninstaller.
# Removes ONLY agent-switch files and its cron line. It explicitly
# refuses to touch muse-switch or any other panel/access path.
set -eu

# Refuse while the phase-2 test profile exists
# (delete-test-profile.sh handles that identity). This check runs
# whether or not the core script is still present: a missing core
# must never let a live test identity slip through.
if [ -f /etc/agent-switch/test-profile.manifest ]; then
	rc=0
	grep -q '^status=created' /etc/agent-switch/test-profile.manifest 2>/dev/null || rc=$?
	if [ "$rc" -eq 0 ]; then
		echo "Refusing: test profile still exists. Run delete-test-profile.sh first." >&2
		exit 1
	elif [ "$rc" -gt 1 ]; then
		echo "Refusing: could not read test profile manifest (grep exit $rc)." >&2
		exit 1
	fi
fi

# Never leave agent access behind without its control panel:
# delete every wizard profile (user, login, key line) first, using
# the core's own scoped deletion. Any failure in the pipeline
# (core error, missing output, error= reply) refuses the uninstall
# instead of silently leaving profiles behind. If profile
# manifests or UCI agent sections exist but the core is
# missing/non-executable, refuse outright: there is no safe way
# to delete the profiles, and removing the panel would strand
# live agent access.
profiles_exist=0
for mf in /etc/agent-switch/profiles/*.manifest; do
	[ -e "$mf" ] && profiles_exist=1
done
if [ -f /etc/config/agent-switch ] &&
   grep -Eq '^[[:space:]]*config[[:space:]]+agent([[:space:]]|$)' /etc/config/agent-switch 2>/dev/null; then
	profiles_exist=1
fi
if [ "$profiles_exist" = "1" ] && [ ! -x /usr/libexec/agent-switch.sh ]; then
	echo "Refusing: agent profiles exist but core is missing/non-executable." >&2
	echo "Restore /usr/libexec/agent-switch.sh (executable) and retry, or delete the profiles manually." >&2
	exit 1
fi
if [ -x /usr/libexec/agent-switch.sh ]; then
	if ! profiles_out="$(/usr/libexec/agent-switch.sh profiles)"; then
		echo "Refusing: could not list agent profiles." >&2
		exit 1
	fi
	case "$profiles_out" in
	*profiles_list=*) ;;
	*)
		echo "Refusing: unexpected profile list output; not uninstalling." >&2
		exit 1
		;;
	esac
	slugs="$(printf '%s\n' "$profiles_out" | sed -n 's/^profiles_list=//p')"
	for slug in $slugs; do
		echo "Deleting agent profile: $slug"
		if ! delete_out="$(/usr/libexec/agent-switch.sh profile_delete "$slug")"; then
			echo "Refusing: could not delete profile $slug" >&2
			exit 1
		fi
		case "$delete_out" in
		*error=*|*verified=0*)
			echo "Refusing: could not delete profile $slug ($delete_out)" >&2
			exit 1
			;;
		esac
	done
	# An orphan manifest (no UCI section) was not deleted above;
	# its user/login/key may still exist, so refuse rather than
	# strand it without a panel.
	for mf in /etc/agent-switch/profiles/*.manifest; do
		if [ -e "$mf" ]; then
			echo "Refusing: profile manifest remains ($mf); not uninstalling." >&2
			exit 1
		fi
	done
fi

# Disable the boot service and remove its rc.d links before the
# init script itself is deleted below.
if [ -x /etc/init.d/agent-switch ]; then
	/etc/init.d/agent-switch disable 2>/dev/null || true
fi
rm -f /etc/rc.d/S*agent-switch /etc/rc.d/K*agent-switch

# Remove ONLY our exact cron line; other lines mentioning the
# core (comments, different schedules) are not ours to delete.
# grep exit 1 means "no lines left" (fine); exit >1 is a real
# read error and must not be masked.
if [ -f /etc/crontabs/root ]; then
	tmp="$(mktemp /tmp/agent-switch-cron.XXXXXX)"
	rc=0
	grep -vxF '* * * * * /usr/libexec/agent-switch.sh tick' /etc/crontabs/root > "$tmp" || rc=$?
	if [ "$rc" -gt 1 ]; then
		rm -f "$tmp"
		echo "Refusing: could not read /etc/crontabs/root (grep exit $rc)." >&2
		exit 1
	fi
	cat "$tmp" > /etc/crontabs/root
	rm -f "$tmp"
	/etc/init.d/cron restart 2>/dev/null || true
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


/etc/init.d/rpcd restart 2>/dev/null || true
rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null || true

echo "Agent Switch removed."
echo "Kept on purpose (delete manually if you want):"
echo "  /etc/config/agent-switch"
echo "  /etc/agent-switch/ (history log)"
echo "No other panel or access path was touched."
