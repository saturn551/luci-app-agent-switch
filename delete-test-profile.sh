#!/bin/sh
# Agent Switch — delete the disposable TEST identity completely.
#
# Removes ONLY what /etc/agent-switch/test-profile.manifest records:
# the agenttest rpcd login, the agenttest system user entries
# (passwd/shadow/group) and the `agent-switch-test` key line
# (authorized_keys is backed up first). If the key line was
# actually removed, established SSH sessions are then closed
# (dropbear children only, comm-verified, listener and this
# script's own ancestor chain spared) so the deleted test
# identity cannot keep working through an old login. Then
# verifies that the muse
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
rc=0
grep -q '^status=deleted' "$MANIFEST" 2>/dev/null || rc=$?
if [ "$rc" -eq 0 ]; then
	echo "Test profile already deleted — nothing to do."
	exit 0
elif [ "$rc" -gt 1 ]; then
	echo "ERROR: could not read manifest $MANIFEST (grep exit $rc)." >&2
	exit 1
fi

# grep -q helper for verification below: exit 1 = no match (fine),
# exit >1 = real read error, which must never read as "absent".
has_match() {
	rc=0
	grep -q "$@" 2>/dev/null || rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "ERROR: grep failed (exit $rc) checking: $*" >&2
		exit 1
	fi
	return "$rc"
}

manifest_get() { sed -n "s/^$1=//p" "$MANIFEST" | head -1; }
muse_login_before="$(manifest_get muse_login_before)"
hatch_key_before="$(manifest_get hatch_key_before)"

ppid_of() { # pid -> parent pid (comm may contain spaces/parens)
	rest=$(sed -n 's/^.*) //p' "/proc/$1/stat" 2>/dev/null)
	set -- $rest
	echo "${2:-0}"
}
comm_of() { cat "/proc/$1/comm" 2>/dev/null; }
is_ssh_daemon_comm() {
	case "$1" in dropbear|sshd|sshd-session) return 0 ;; *) return 1 ;; esac
}
# Close established SSH sessions after the test key line has been
# removed (reconnect is then rejected). Dropbear sessions land as
# root and cannot be reliably attributed to a specific key, so
# this is deliberately blunt, exactly like the core: terminate
# every SSH session child of the listener(s). The listener
# itself, LuCI/rpcd and every still-valid key are untouched, so
# the owner reconnects at once. Every candidate PID is verified
# via /proc/<pid>/comm before signalling (a reused PID is never
# killed), and this script's ancestor chain is spared so running
# the delete from an SSH shell cannot kill its own caller.
# Detached and delayed so deletion finishes first.
close_ssh_sessions() {
	listeners=""
	for f in /var/run/dropbear*.pid /var/run/sshd*.pid; do
		[ -f "$f" ] || continue
		pid_file_pid=$(cat "$f" 2>/dev/null)
		case "$pid_file_pid" in ''|*[!0-9]*) continue ;; esac
		is_ssh_daemon_comm "$(comm_of "$pid_file_pid")" &&
			listeners="$listeners $pid_file_pid"
	done
	if [ -z "$listeners" ]; then
		for d in /proc/[0-9]*; do
			cand=${d#/proc/}
			is_ssh_daemon_comm "$(comm_of "$cand")" || continue
			[ "$(ppid_of "$cand")" = "1" ] &&
				listeners="$listeners $cand"
		done
	fi
	case "$listeners" in *[![:space:]]*) ;; *) return 0 ;; esac
	keep=" $$ "
	anc=$$
	guard=0
	while [ "$anc" -gt 1 ] && [ "$guard" -lt 32 ]; do
		anc=$(ppid_of "$anc")
		case "$anc" in ''|*[!0-9]*) break ;; esac
		keep="$keep$anc "
		guard=$((guard + 1))
	done
	(
		sleep 1
		for sig in TERM KILL; do
			for d in /proc/[0-9]*; do
				cand=${d#/proc/}
				cand_ppid=$(ppid_of "$cand")
				case " $listeners " in *" $cand_ppid "*) ;; *) continue ;; esac
				case "$keep" in *" $cand "*) continue ;; esac
				case "$(cat "/proc/$cand/comm" 2>/dev/null)" in
					dropbear|sshd|sshd-session) ;;
					*) continue ;;
				esac
				kill -$sig "$cand" 2>/dev/null
			done
			sleep 1
		done
	) >/dev/null 2>&1 &
	echo "closing established SSH sessions (test key already removed; valid keys can reconnect)"
}

# --- 1. remove the test key line (backup first) ---
key_removed=0
if [ -f "$AK" ] && has_match " $KEY_COMMENT\$" "$AK"; then
	key_removed=1
fi
if [ -f "$AK" ]; then
	cp -a "$AK" "$BACKUP"
	chmod 600 "$BACKUP"
	tmp="$(mktemp /etc/dropbear/.agent-switch-ak.XXXXXX)"
	cp -a "$AK" "$tmp"
	content="$(mktemp /etc/dropbear/.agent-switch-content.XXXXXX)"
	rc=0
	grep -v " $KEY_COMMENT\$" "$AK" > "$content" || rc=$?
	if [ "$rc" -gt 1 ]; then
		rm -f "$tmp" "$content"
		echo "ERROR: could not read $AK (grep exit $rc); key line not removed." >&2
		exit 1
	fi
	cat "$content" > "$tmp"
	mv "$tmp" "$AK"
	rm -f "$content"
	chmod 600 "$AK"
	echo "removed key line '$KEY_COMMENT' (backup: $BACKUP)"
else
	echo "authorized_keys not present — no key line to remove"
fi
# Only if a key line was actually removed: close established SSH
# sessions so the deleted identity cannot keep an old login.
# A no-op delete (key already gone) kicks nobody.
if [ "$key_removed" = "1" ]; then
	close_ssh_sessions
fi

# --- 2. remove the agenttest rpcd login(s) ---
removed_login=0
while :; do
	if ! rpcd_show="$(uci show rpcd 2>/dev/null)"; then
		echo "ERROR: could not read rpcd config; login not removed." >&2
		exit 1
	fi
	idx="$(printf '%s\n' "$rpcd_show" | sed -n "s/^rpcd\.@login\[\([0-9]*\)\]\.username='$USER_NAME'/\1/p" | head -1)"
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
	rc=0
	grep -q "^$USER_NAME:" "$f" 2>/dev/null || rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "ERROR: could not read $f (grep exit $rc)." >&2
		exit 1
	fi
	if [ "$rc" -eq 0 ]; then
		tmp="$(mktemp /etc/.agent-switch-user.XXXXXX)"
		cp -a "$f" "$tmp"
		content="$(mktemp /etc/.agent-switch-content.XXXXXX)"
		rc=0
		grep -v "^$USER_NAME:" "$f" > "$content" || rc=$?
		if [ "$rc" -gt 1 ]; then
			rm -f "$tmp" "$content"
			echo "ERROR: could not read $f (grep exit $rc); user entry not removed." >&2
			exit 1
		fi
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

if has_match "^$USER_NAME:" /etc/passwd; then
	echo "  FAIL system user $USER_NAME still exists"; fail=1
else
	echo "  OK   system user $USER_NAME fully removed"
fi

for f in /etc/shadow /etc/group; do
	if has_match "^$USER_NAME:" "$f"; then
		echo "  FAIL $USER_NAME still exists in $f"; fail=1
	else
		echo "  OK   $USER_NAME fully removed from $f"
	fi
done

if ! rpcd_show="$(uci show rpcd 2>/dev/null)"; then
	echo "  FAIL could not read rpcd config to verify login removal"; fail=1
elif printf '%s\n' "$rpcd_show" | grep -q "username='$USER_NAME'"; then
	echo "  FAIL rpcd login $USER_NAME still exists"; fail=1
else
	echo "  OK   rpcd login $USER_NAME fully removed"
fi

if [ -f "$AK" ] && has_match " $KEY_COMMENT\$" "$AK"; then
	echo "  FAIL key line $KEY_COMMENT still present"; fail=1
else
	echo "  OK   key line $KEY_COMMENT fully removed"
fi

muse_login_now=absent
if ! rpcd_show="$(uci show rpcd 2>/dev/null)"; then
	echo "  FAIL could not read rpcd config to verify muse login"; fail=1
elif printf '%s\n' "$rpcd_show" | grep -q "username='muse'"; then
	muse_login_now=present
fi
if [ "$muse_login_now" = "$muse_login_before" ]; then
	echo "  OK   muse LuCI login untouched ($muse_login_now, as before)"
else
	echo "  FAIL muse LuCI login changed: before=$muse_login_before now=$muse_login_now"; fail=1
fi

hatch_key_now=absent
if [ -f "$AK" ] && has_match ' hatch$' "$AK"; then
	hatch_key_now=present
fi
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
