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
# Refuses to run if agenttest (passwd, shadow, group or rpcd login),
# the key comment, or the same key BODY under any comment already
# exists. If any step fails after the first change, everything it
# created is rolled back (key line, login, user entries, manifest),
# so a failed run never leaves a partial identity behind.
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

# grep -q with error discrimination: exit 1 = no match (fine),
# exit >1 = real read error, which must never read as "absent".
has_match() {
	rc=0
	grep -q "$@" 2>/dev/null || rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "Refusing: could not read $2 (grep exit $rc)." >&2
		exit 1
	fi
	return "$rc"
}

# --- refuse if anything already exists (no partial/duplicate state) ---
# passwd, shadow AND group: a leftover entry in any one of them is
# a partial identity, and appending a second entry would corrupt it.
for f in /etc/passwd /etc/shadow /etc/group; do
	if [ ! -f "$f" ]; then
		echo "Refusing: $f is missing." >&2; exit 1
	fi
	if has_match "^$USER_NAME:" "$f"; then
		echo "Refusing: $USER_NAME already exists in $f." >&2; exit 1
	fi
	if [ ! -w "$f" ]; then
		echo "Refusing: $f is not writable." >&2; exit 1
	fi
done
if ! rpcd_show="$(uci show rpcd 2>/dev/null)"; then
	echo "Refusing: could not read rpcd config." >&2; exit 1
fi
if printf '%s\n' "$rpcd_show" | grep -q "username='$USER_NAME'"; then
	echo "Refusing: rpcd login $USER_NAME already exists." >&2; exit 1
fi
if [ -f "$AK" ] && has_match " $KEY_COMMENT\$" "$AK"; then
	echo "Refusing: key comment $KEY_COMMENT already in $AK." >&2; exit 1
fi
if [ -f "$MANIFEST" ] && has_match '^status=created' "$MANIFEST"; then
	echo "Refusing: manifest says a test profile is already created." >&2
	echo "Run delete-test-profile.sh first." >&2; exit 1
fi

# --- validate the public key (one line, type + base64 body) ---
key_lines="$(awk 'NF{n++} END{print n+0}' "$PUBKEY_FILE")"
if [ "$key_lines" != "1" ]; then
	echo "Refusing: public key file must contain exactly one key line." >&2
	exit 1
fi
KEY_TYPE="$(awk 'NF{print $1; exit}' "$PUBKEY_FILE")"
KEY_BODY="$(awk 'NF{print $2; exit}' "$PUBKEY_FILE")"
case "$KEY_TYPE" in
	ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ;;
	*) echo "Refusing: unsupported key type '$KEY_TYPE'." >&2; exit 1 ;;
esac
case "$KEY_BODY" in
	''|*[!A-Za-z0-9+/=]*) echo "Refusing: invalid public key body." >&2; exit 1 ;;
esac
if [ "${#KEY_BODY}" -lt 40 ]; then
	echo "Refusing: public key body is too short." >&2; exit 1
fi

# The same key body under ANY comment (e.g. the owner's own line,
# or a set-aside test key) must refuse: appending it again would
# make the test identity share a key with an existing identity,
# and deleting the test line could then be confused with it.
for f in "$AK" "$BASE/test-key.aside"; do
	[ -f "$f" ] || continue
	if [ ! -r "$f" ]; then
		echo "Refusing: could not read $f." >&2; exit 1
	fi
	if awk -v b="$KEY_BODY" \
		'{ for (i = 1; i <= NF; i++) if ($i == b) f = 1 }
		 END { exit f ? 0 : 1 }' "$f"; then
		echo "Refusing: this key body already exists in $f (under some comment)." >&2
		echo "Use a fresh key pair for the test profile." >&2
		exit 1
	fi
done

# --- snapshot what must remain untouched (for the manifest) ---
muse_login_before=absent
printf '%s\n' "$rpcd_show" | grep -q "username='muse'" && muse_login_before=present
hatch_key_before=absent
[ -f "$AK" ] && has_match ' hatch$' "$AK" && hatch_key_before=present

# --- pick a uid/gid free in BOTH passwd and group, from 1001 up ---
uid=1001
while awk -F: -v id="$uid" '$3 == id { f = 1 } END { exit f ? 0 : 1 }' /etc/passwd ||
      awk -F: -v id="$uid" '$3 == id { f = 1 } END { exit f ? 0 : 1 }' /etc/group; do
	uid=$((uid + 1))
done

# --- rollback machinery: armed before the first mutation ---
rb_armed=0
created_ak=0 created_passwd=0 created_shadow=0 created_group=0
created_login=0 created_key=0 created_manifest=0
login_section=""
manifest_prev=""
manifest_tmp=""

# Remove lines matching a grep pattern from $1, preserving the
# file's mode/owner via a same-directory temp + rename.
filter_out() { # file pattern
	fo_tmp="$(mktemp "$(dirname "$1")/.agent-switch.XXXXXX")" || return 1
	cp -a "$1" "$fo_tmp" 2>/dev/null || { rm -f "$fo_tmp"; return 1; }
	fo_content="$(mktemp "$(dirname "$1")/.agent-switch-content.XXXXXX")" ||
		{ rm -f "$fo_tmp"; return 1; }
	fo_rc=0
	grep -v "$2" "$1" > "$fo_content" || fo_rc=$?
	if [ "$fo_rc" -gt 1 ]; then
		rm -f "$fo_tmp" "$fo_content"
		return 1
	fi
	cat "$fo_content" > "$fo_tmp" && mv "$fo_tmp" "$1"
	fo_rc=$?
	rm -f "$fo_content" "$fo_tmp"
	return "$fo_rc"
}

rollback_partial() {
	[ "$rb_armed" = "1" ] || return 0
	rb_armed=0
	echo "Rolling back partial test profile creation..." >&2
	# Reverse order: key line, login, user entries, manifest.
	# Every item was verified absent before we started, so
	# removing by our exact names can only remove our own work.
	if [ "$created_key" = "1" ] && [ -f "$AK" ]; then
		filter_out "$AK" " $KEY_COMMENT\$" || \
			echo "WARNING: rollback could not remove the test key line from $AK" >&2
	fi
	if [ "$created_login" = "1" ]; then
		[ -n "$login_section" ] && uci -q delete "rpcd.$login_section" 2>/dev/null
		while :; do
			rb_show="$(uci show rpcd 2>/dev/null)" || break
			rb_idx="$(printf '%s\n' "$rb_show" | sed -n "s/^rpcd\.@login\[\([0-9]*\)\]\.username='$USER_NAME'/\1/p" | head -1)"
			[ -n "$rb_idx" ] || break
			uci -q delete "rpcd.@login[$rb_idx]" 2>/dev/null || break
		done
		uci commit rpcd 2>/dev/null || \
			echo "WARNING: rollback could not commit rpcd login removal" >&2
	fi
	[ "$created_group" = "1" ] && { filter_out /etc/group "^$USER_NAME:" || \
		echo "WARNING: rollback could not remove $USER_NAME from /etc/group" >&2; }
	[ "$created_shadow" = "1" ] && { filter_out /etc/shadow "^$USER_NAME:" || \
		echo "WARNING: rollback could not remove $USER_NAME from /etc/shadow" >&2; }
	[ "$created_passwd" = "1" ] && { filter_out /etc/passwd "^$USER_NAME:" || \
		echo "WARNING: rollback could not remove $USER_NAME from /etc/passwd" >&2; }
	if [ "$created_manifest" = "1" ]; then
		if [ -n "$manifest_prev" ] && [ -f "$manifest_prev" ]; then
			mv "$manifest_prev" "$MANIFEST" 2>/dev/null || \
				echo "WARNING: rollback could not restore previous manifest" >&2
		else
			rm -f "$MANIFEST"
		fi
	elif [ -n "$manifest_prev" ]; then
		rm -f "$manifest_prev"
	fi
	[ -n "$manifest_tmp" ] && rm -f "$manifest_tmp"
	if [ "$created_ak" = "1" ] && [ -f "$AK" ] && [ ! -s "$AK" ]; then
		rm -f "$AK"
	fi
	/etc/init.d/rpcd restart 2>/dev/null || true
}
trap 'rc=$?; if [ "$rc" -ne 0 ]; then rollback_partial; fi; exit "$rc"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# --- backup authorized_keys before appending anything ---
mkdir -p "$BASE" "$(dirname "$AK")"
chmod 700 "$BASE"
if [ -f "$AK" ]; then
	cp -a "$AK" "$BACKUP"
	chmod 600 "$BACKUP"
else
	: > "$BACKUP.absent"
	BACKUP="$BACKUP.absent"
fi
# Preserve a previous (deleted-status) manifest for rollback.
if [ -f "$MANIFEST" ]; then
	manifest_prev="$BASE/.test-manifest.prev.$$"
	cp -a "$MANIFEST" "$manifest_prev"
	chmod 600 "$manifest_prev"
fi

rb_armed=1
if [ ! -f "$AK" ]; then
	created_ak=1
	touch "$AK"
	chmod 600 "$AK"
fi

# --- create system user (locked password, no shell) ---
created_passwd=1
echo "$USER_NAME:x:$uid:$uid:Agent Switch test:/nonexistent:/bin/false" >> /etc/passwd
created_shadow=1
echo "$USER_NAME:!::0:99999:7:::" >> /etc/shadow
created_group=1
echo "$USER_NAME:x:$uid:" >> /etc/group

# --- create rpcd/LuCI login with minimal ACL ---
# Password is locked ('!') by default. The owner may set a test
# password later with: passwd agenttest  (then rpcd $p$ lookup works).
# Keep the section id uci returns so rollback can delete exactly
# this section even if a later set fails before username is set.
created_login=1
login_section="$(uci add rpcd login)"
uci set "rpcd.$login_section.username=$USER_NAME"
uci set "rpcd.$login_section.password=\$p\$$USER_NAME"
uci add_list "rpcd.$login_section.read=luci-base"
uci add_list "rpcd.$login_section.write=luci-base"
uci commit rpcd

# --- append the dedicated test key line ---
created_key=1
echo "$KEY_TYPE $KEY_BODY $KEY_COMMENT" >> "$AK"
chmod 600 "$AK"

# --- record exactly what was created (temp + rename) ---
manifest_tmp="$(mktemp "$BASE/.test-manifest.XXXXXX")"
cat > "$manifest_tmp" <<EOF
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
chmod 600 "$manifest_tmp"
created_manifest=1
mv "$manifest_tmp" "$MANIFEST"

# Success: disarm rollback and drop the preserved old manifest.
rb_armed=0
[ -n "$manifest_prev" ] && rm -f "$manifest_prev"

/etc/init.d/rpcd restart 2>/dev/null || true

echo "Test profile created: user=$USER_NAME uid=$uid key_comment=$KEY_COMMENT"
echo "Manifest: $MANIFEST"
echo "authorized_keys backup: $BACKUP"
echo "muse login before: $muse_login_before · hatch key before: $hatch_key_before"
echo "Password is locked. To enable LuCI login for testing, owner runs:"
echo "  passwd $USER_NAME"
echo "When testing is finished, remove everything with:"
echo "  sh delete-test-profile.sh"
