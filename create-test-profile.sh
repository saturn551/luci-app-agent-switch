#!/bin/sh
# Agent Switch — create a disposable TEST identity (phase 2 live testing).
#
# DO NOT RUN during phase 1 dry-run. Phase 1 creates no user at all.
#
# Creates a dedicated test identity fully separate from the existing
# muse LuCI user and hatch SSH key:
#   - system user `agenttest` (shell /bin/false, locked password)
#   - rpcd/LuCI login `agenttest` with minimal ACL (luci-base only;
#     explicitly NOT luci-app-agent-switch and NOT any muse-switch group)
#   - one SSH key line with comment `agent-switch-test` appended to
#     /etc/dropbear/authorized_keys, only after a timestamped backup
# Records exactly what it created in
# /etc/agent-switch/test-profile.manifest so delete-test-profile.sh can
# remove it completely after testing.
#
# Never touches: muse user, hatch key, muse-switch files, Tailscale.
# Refuses to run if agenttest or the key comment already exists.
#
# Usage (on the router, as root):
#   sh create-test-profile.sh /path/to/agent-switch-test.pub
# The public key file must contain one ssh-ed25519/ssh-rsa public key.
# Its comment is replaced with `agent-switch-test`. The matching
# private key stays with the tester and is never stored on the router.
set -eu

USER_NAME=agenttest
KEY_COMMENT=agent-switch-test
AK=/etc/dropbear/authorized_keys
BASE=/etc/agent-switch
MANIFEST=$BASE/test-profile.manifest
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="/root/agent-switch-test-authorized_keys-$STAMP"

PUBKEY_FILE="${1:-}"
if [ -z "$PUBKEY_FILE" ] || [ ! -f "$PUBKEY_FILE" ]; then
	echo "Usage: sh create-test-profile.sh /path/to/agent-switch-test.pub" >&2
	exit 1
fi

# --- refuse if anything already exists (no partial/duplicate state) ---
if grep -q "^$USER_NAME:" /etc/passwd 2>/dev/null; then
	echo "Refusing: system user $USER_NAME already exists." >&2; exit 1
fi
if uci show rpcd 2>/dev/null | grep -q "username='$USER_NAME'"; then
	echo "Refusing: rpcd login $USER_NAME already exists." >&2; exit 1
fi
if [ -f "$AK" ] && grep -q " $KEY_COMMENT\$" "$AK"; then
	echo "Refusing: key comment $KEY_COMMENT already in $AK." >&2; exit 1
fi
if [ -f "$MANIFEST" ] && grep -q '^status=created' "$MANIFEST"; then
	echo "Refusing: manifest says a test profile is already created." >&2
	echo "Run delete-test-profile.sh first." >&2; exit 1
fi

# --- validate the public key (type + base64 body, comment replaced) ---
KEY_TYPE="$(awk 'NR==1{print $1}' "$PUBKEY_FILE")"
KEY_BODY="$(awk 'NR==1{print $2}' "$PUBKEY_FILE")"
case "$KEY_TYPE" in
	ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ;;
	*) echo "Refusing: unsupported key type '$KEY_TYPE'." >&2; exit 1 ;;
esac
case "$KEY_BODY" in
	''|*[!A-Za-z0-9+/=]*) echo "Refusing: invalid public key body." >&2; exit 1 ;;
esac

# --- snapshot what must remain untouched (for the manifest) ---
muse_login_before=absent
uci show rpcd 2>/dev/null | grep -q "username='muse'" && muse_login_before=present
hatch_key_before=absent
[ -f "$AK" ] && grep -q ' hatch$' "$AK" && hatch_key_before=present

# --- pick a free uid/gid from 1001 upward ---
uid=1001
while grep -q ":x:$uid:" /etc/passwd 2>/dev/null; do uid=$((uid + 1)); done

# --- backup authorized_keys before appending anything ---
mkdir -p "$BASE"
chmod 700 "$BASE"
if [ -f "$AK" ]; then
	cp -a "$AK" "$BACKUP"
	chmod 600 "$BACKUP"
else
	: > "$BACKUP.absent"
	BACKUP="$BACKUP.absent"
	touch "$AK"
	chmod 600 "$AK"
fi

# --- create system user (locked password, no shell) ---
echo "$USER_NAME:x:$uid:$uid:Agent Switch test:/nonexistent:/bin/false" >> /etc/passwd
echo "$USER_NAME:!::0:99999:7:::" >> /etc/shadow
echo "$USER_NAME:x:$uid:" >> /etc/group

# --- create rpcd/LuCI login with minimal ACL ---
# Password is locked ('!') by default. The owner may set a test
# password later with: passwd agenttest  (then rpcd $p$ lookup works).
uci add rpcd login >/dev/null
uci set "rpcd.@login[-1].username=$USER_NAME"
uci set "rpcd.@login[-1].password=\$p\$$USER_NAME"
uci add_list "rpcd.@login[-1].read=luci-base"
uci add_list "rpcd.@login[-1].write=luci-base"
uci commit rpcd

# --- append the dedicated test key line ---
echo "$KEY_TYPE $KEY_BODY $KEY_COMMENT" >> "$AK"
chmod 600 "$AK"

# --- record exactly what was created ---
cat > "$MANIFEST" <<EOF
status=created
created_at=$STAMP
username=$USER_NAME
uid=$uid
gid=$uid
shell=/bin/false
rpcd_login=$USER_NAME
rpcd_acl=luci-base
key_comment=$KEY_COMMENT
key_type=$KEY_TYPE
authorized_keys=$AK
authorized_keys_backup=$BACKUP
muse_login_before=$muse_login_before
hatch_key_before=$hatch_key_before
EOF
chmod 600 "$MANIFEST"

/etc/init.d/rpcd restart 2>/dev/null || true

echo "Test profile created: user=$USER_NAME uid=$uid key_comment=$KEY_COMMENT"
echo "Manifest: $MANIFEST"
echo "authorized_keys backup: $BACKUP"
echo "muse login before: $muse_login_before · hatch key before: $hatch_key_before"
echo "Password is locked. To enable LuCI login for testing, owner runs:"
echo "  passwd $USER_NAME"
echo "When testing is finished, remove everything with:"
echo "  sh delete-test-profile.sh"
