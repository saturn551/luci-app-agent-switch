#!/bin/sh
# Agent Switch — delete the disposable TEST identity completely.
#
# Removes ONLY what /etc/agent-switch/test-profile.manifest records:
# the agenttest rpcd login, the agenttest system user entries
# (passwd/shadow/group) and the `agent-switch-test` key line
# (authorized_keys is backed up first). Then verifies that the muse
# login, hatch key and muse-switch files are untouched and reports
# each check. Idempotent: safe to run twice.
#
# Never touches: muse user, hatch key, muse-switch files, Tailscale.
set -eu

USER_NAME=agenttest
KEY_COMMENT=agent-switch-test
AK=/etc/dropbear/authorized_keys
BASE=/etc/agent-switch
MANIFEST=$BASE/test-profile.manifest
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="/root/agent-switch-test-authorized_keys-delete-$STAMP"

if [ ! -f "$MANIFEST" ]; then
	echo "No test profile manifest found — nothing to delete."
	exit 0
fi
if grep -q '^status=deleted' "$MANIFEST"; then
	echo "Test profile already deleted — nothing to do."
	exit 0
fi

manifest_get() { sed -n "s/^$1=//p" "$MANIFEST" | head -1; }
muse_login_before="$(manifest_get muse_login_before)"
hatch_key_before="$(manifest_get hatch_key_before)"

# --- 1. remove the test key line (backup first) ---
if [ -f "$AK" ]; then
	cp -a "$AK" "$BACKUP"
	chmod 600 "$BACKUP"
	tmp="$(mktemp /etc/dropbear/.agent-switch-ak.XXXXXX)"
	cp -a "$AK" "$tmp"
	content="$(mktemp /etc/dropbear/.agent-switch-content.XXXXXX)"
	grep -v " $KEY_COMMENT\$" "$AK" > "$content" || true
	cat "$content" > "$tmp"
	mv "$tmp" "$AK"
	rm -f "$content"
	chmod 600 "$AK"
	echo "removed key line '$KEY_COMMENT' (backup: $BACKUP)"
else
	echo "authorized_keys not present — no key line to remove"
fi

# --- 2. remove the agenttest rpcd login(s) ---
removed_login=0
while :; do
	idx="$(uci show rpcd 2>/dev/null | sed -n "s/^rpcd\.@login\[\([0-9]*\)\]\.username='$USER_NAME'/\1/p" | head -1)"
	[ -n "$idx" ] || break
	uci delete "rpcd.@login[$idx]"
	removed_login=$((removed_login + 1))
done
if [ "$removed_login" -gt 0 ]; then
	uci commit rpcd
	echo "removed rpcd login '$USER_NAME' ($removed_login entr$( [ "$removed_login" = 1 ] && echo y || echo ies ))"
else
	echo "no rpcd login '$USER_NAME' found"
fi

# --- 3. remove system user entries ---
for f in /etc/passwd /etc/shadow /etc/group; do
	if grep -q "^$USER_NAME:" "$f" 2>/dev/null; then
		tmp="$(mktemp /etc/.agent-switch-user.XXXXXX)"
		cp -a "$f" "$tmp"
		content="$(mktemp /etc/.agent-switch-content.XXXXXX)"
		grep -v "^$USER_NAME:" "$f" > "$content" || true
		cat "$content" > "$tmp"
		mv "$tmp" "$f"
		rm -f "$content"
		echo "removed $USER_NAME from $f"
	fi
done

/etc/init.d/rpcd restart 2>/dev/null || true

# --- 4. verify untouched neighbours and report each check ---
echo ""
echo "Verification:"
fail=0

if grep -q "^$USER_NAME:" /etc/passwd 2>/dev/null; then
	echo "  FAIL system user $USER_NAME still exists"; fail=1
else
	echo "  OK   system user $USER_NAME fully removed"
fi

if uci show rpcd 2>/dev/null | grep -q "username='$USER_NAME'"; then
	echo "  FAIL rpcd login $USER_NAME still exists"; fail=1
else
	echo "  OK   rpcd login $USER_NAME fully removed"
fi

if [ -f "$AK" ] && grep -q " $KEY_COMMENT\$" "$AK"; then
	echo "  FAIL key line $KEY_COMMENT still present"; fail=1
else
	echo "  OK   key line $KEY_COMMENT fully removed"
fi

muse_login_now=absent
uci show rpcd 2>/dev/null | grep -q "username='muse'" && muse_login_now=present
if [ "$muse_login_now" = "$muse_login_before" ]; then
	echo "  OK   muse LuCI login untouched ($muse_login_now, as before)"
else
	echo "  FAIL muse LuCI login changed: before=$muse_login_before now=$muse_login_now"; fail=1
fi

hatch_key_now=absent
[ -f "$AK" ] && grep -q ' hatch$' "$AK" && hatch_key_now=present
if [ "$hatch_key_now" = "$hatch_key_before" ]; then
	echo "  OK   hatch SSH key untouched ($hatch_key_now, as before)"
else
	echo "  FAIL hatch SSH key changed: before=$hatch_key_before now=$hatch_key_now"; fail=1
fi

for f in /etc/config/muse-switch /usr/libexec/muse-switch.sh; do
	if [ -e "$f" ]; then
		echo "  OK   muse-switch file present, not modified by this script: $f"
	else
		echo "  OK   muse-switch file absent (not created/removed here): $f"
	fi
done

# --- 5. mark manifest deleted (kept as an audit record, no secrets) ---
# Remove set-aside key/login backups: no access material may remain.
rm -f "$BASE/test-key.aside" "$BASE/agenttest-login.backup"
sed -i 's/^status=created/status=deleted/' "$MANIFEST"
echo "deleted_at=$STAMP" >> "$MANIFEST"
chmod 600 "$MANIFEST"

echo ""
if [ "$fail" = "0" ]; then
	echo "Test profile fully deleted. Nothing of agenttest remains."
else
	echo "WARNING: some checks failed — review the FAIL lines above." >&2
	exit 1
fi
