include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-agent-switch
PKG_VERSION:=0.1.1
PKG_RELEASE:=1
PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=Hossein <367996927+saturn551@users.noreply.github.com>

LUCI_TITLE:=LuCI support for Agent Switch (AI agent access control)
LUCI_DEPENDS:=+luci-base +rpcd +rpcd-mod-ucode
LUCI_PKGARCH:=all

define Package/$(PKG_NAME)/conffiles
/etc/config/agent-switch
endef

# On a real removal (never on upgrade) delete every agent profile
# first, so no agent access outlives its control panel, and remove
# our cron tick line. Upgrade detection: opkg/apk set PKG_UPGRADE=1
# (apk's pre-upgrade hook is a copy of prerm with PKG_UPGRADE=1
# exported); some package managers also pass an action as $$1.
# If a profile cannot be deleted, abort the removal rather than
# leaving agent access behind without a panel to revoke it.
define Package/$(PKG_NAME)/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
[ "$${PKG_UPGRADE}" = "1" ] && exit 0
case "$$1" in
	upgrade|pre-upgrade|deconfigure|failed-upgrade) exit 0 ;;
esac
# Refuse while the phase-2 test profile exists: removing the panel
# must never strand a live test identity (delete-test-profile.sh
# handles it). Checked whether or not the core is still present.
if [ -f /etc/agent-switch/test-profile.manifest ]; then
	rc=0
	grep -q '^status=created' /etc/agent-switch/test-profile.manifest 2>/dev/null || rc=$$?
	if [ "$$rc" -eq 0 ]; then
		echo "agent-switch: test profile still exists; run delete-test-profile.sh first; aborting removal" >&2
		exit 1
	elif [ "$$rc" -gt 1 ]; then
		echo "agent-switch: could not read test profile manifest; aborting removal" >&2
		exit 1
	fi
fi
# Wizard profiles must be deleted by the core before removal. If
# profile manifests or UCI agent sections exist but the core is
# missing/non-executable, refuse: never leave agent access behind
# without its control panel.
profiles_exist=0
for mf in /etc/agent-switch/profiles/*.manifest; do
	[ -e "$$mf" ] && profiles_exist=1
done
if [ -f /etc/config/agent-switch ] &&
   grep -Eq '^[[:space:]]*config[[:space:]]+agent([[:space:]]|$$)' /etc/config/agent-switch 2>/dev/null; then
	profiles_exist=1
fi
if [ "$$profiles_exist" = "1" ] && [ ! -x /usr/libexec/agent-switch.sh ]; then
	echo "agent-switch: agent profiles exist but core is missing/non-executable; aborting removal" >&2
	exit 1
fi
if [ -x /usr/libexec/agent-switch.sh ]; then
	if ! profiles_out="$$(/usr/libexec/agent-switch.sh profiles 2>/dev/null)"; then
		echo "agent-switch: could not list agent profiles; aborting removal" >&2
		exit 1
	fi
	case "$$profiles_out" in
	*profiles_list=*) ;;
	*)
		echo "agent-switch: unexpected profile list output; aborting removal" >&2
		exit 1
		;;
	esac
	slugs="$$(printf '%s\n' "$$profiles_out" | sed -n 's/^profiles_list=//p')"
	for slug in $$slugs; do
		if ! delete_out="$$(/usr/libexec/agent-switch.sh profile_delete "$$slug" 2>/dev/null)"; then
			echo "agent-switch: could not delete profile $$slug; aborting removal" >&2
			exit 1
		fi
		case "$$delete_out" in
		*error=*|*verified=0*)
			echo "agent-switch: could not delete profile $$slug ($$delete_out); aborting removal" >&2
			exit 1
			;;
		esac
	done
	# An orphan manifest (no UCI section) was not deleted above;
	# its user/login/key may still exist, so refuse rather than
	# strand it without a panel.
	for mf in /etc/agent-switch/profiles/*.manifest; do
		if [ -e "$$mf" ]; then
			echo "agent-switch: profile manifest remains ($$mf); aborting removal" >&2
			exit 1
		fi
	done
fi
# Remove ONLY our exact cron line; other lines mentioning the
# core (comments, different schedules) are not ours to delete.
if [ -f /etc/crontabs/root ]; then
	tmp="$$(mktemp /tmp/agent-switch-cron.XXXXXX)" || exit 1
	grep -vxF '* * * * * /usr/libexec/agent-switch.sh tick' /etc/crontabs/root > "$$tmp"
	rc=$$?
	if [ "$$rc" -gt 1 ]; then
		rm -f "$$tmp"
		echo "agent-switch: could not read crontab; aborting removal" >&2
		exit 1
	fi
	cat "$$tmp" > /etc/crontabs/root
	rm -f "$$tmp"
	/etc/init.d/cron restart 2>/dev/null || true
fi
rm -f /tmp/luci-indexcache.*
rm -rf /tmp/luci-modulecache/
exit 0
endef

include ../../luci.mk

# luci.mk in some feed branches does not call BuildPackage itself;
# without this the package target does not exist (CI-verified).
$(eval $(call BuildPackage,$(PKG_NAME)))
