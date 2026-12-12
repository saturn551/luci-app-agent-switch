#!/bin/sh
# Agent Switch core — AI agent access control for OpenWrt (router-only).
#
# Modes: dry-run (default; desired state only) and test (phase 2).
# In test mode real actions are scoped ONLY to the disposable agenttest
# profile: the 'agent-switch-test' key line and the 'agenttest' rpcd
# login. Tailscale always stays simulated. Nothing here ever touches
# other key lines, other logins, firewall or dropbear config.
#
# Phase 3: per-agent profiles (the wizard) are REAL and scoped per
# profile regardless of the global dry-run/test mode: each profile is
# UCI section `config agent '<slug>'`, system/LuCI user `agent-<slug>`
# and optional SSH key line with comment `agent-<slug>`, recorded in
# /etc/agent-switch/profiles/<slug>.manifest. Profile actions only
# ever touch that profile's own key line, login and user entries.
# The level (readonly|limited|full) controls LuCI ACL groups ONLY;
# an SSH key line in dropbear's authorized_keys is a root terminal
# regardless of level. Never grant luci-app-agent-switch (or any
# other panel/package-manager group) to an agent profile.
# limited = read-only + diagnostics (no UCI write); full includes
# network/firewall UCI write and is root-equivalent for network
# purposes. Master off cuts ALL real profiles (ssh+panel) and
# records each profile's prior desired state; master on restores
# it. A manual cut stays cut until the owner turns it back on.
#
# Commands: status | checklist | baseline | set <path> <on|off> |
#           master <on|off> | setting <key> <value> | grant <minutes> |
#           profiles | profile_create <slug> <level> <pubkey|-> [minutes] |
#           profile_set <slug> <ssh|panel> <on|off> |
#           profile_grant <slug> <minutes> | profile_delete <slug> |
#           reconcile | tick | boot | history
# All output is key=value lines for the rpcd ucode wrapper.
# POSIX sh / BusyBox ash compatible: no bashisms.

umask 077
BASE=/etc/agent-switch
LOG=$BASE/history.log
AK=/etc/dropbear/authorized_keys
MANIFEST=$BASE/test-profile.manifest
KEY_ASIDE=$BASE/test-key.aside
LOGIN_BACKUP=$BASE/agenttest-login.backup
PROFILE_USER=agenttest
KEY_COMMENT=agent-switch-test
PROFILES_DIR=$BASE/profiles
MAX_PROFILES=8

mkdir -p "$BASE" 2>/dev/null
chmod 700 "$BASE" 2>/dev/null
[ -d "$PROFILES_DIR" ] && chmod 700 "$PROFILES_DIR" 2>/dev/null
trap '' HUP

log() {
	echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG" 2>/dev/null
	tail -n 200 "$LOG" > "$LOG.tmp.$$" 2>/dev/null &&
		mv "$LOG.tmp.$$" "$LOG" 2>/dev/null
	rm -f "$LOG.tmp.$$" 2>/dev/null
}

# Serialize mutating commands (panel, cron tick, boot) so concurrent
# calls cannot race on authorized_keys / rpcd logins / UCI state.
# Preferred: OpenWrt's /bin/lock (flock-backed; a crashed holder's
# lock is released by the kernel, so no stale-lock guessing and a
# live holder is never broken). Released via trap on exit.
# Fallback (no /bin/lock): atomic mkdir lockdir carrying the holder
# PID; it is broken ONLY when that PID is provably dead (no /proc
# entry) — never on age alone, so a slow-but-live holder (e.g. a
# long tick) is never preempted. Breaking uses an atomic rename so
# exactly one contender wins the stale lock.
LOCKDIR=$BASE/.lock
LOCKFILE=$BASE/.lockfile
LOCK_HELD=0
cleanup_stale_temps() {
	# Only ever called with the lock held: any .agent-switch.*
	# temp in these dirs is then provably stale (crashed holder).
	rm -f /etc/.agent-switch.* /etc/dropbear/.agent-switch.* \
		"$BASE"/.agent-switch.* "$PROFILES_DIR"/.agent-switch.* \
		2>/dev/null
}
release_lock() {
	# Guarded so a double trap (INT then EXIT) can never unlock
	# a lock another process has since acquired.
	[ "$LOCK_HELD" = "1" ] || return 0
	LOCK_HELD=0
	if [ -x /bin/lock ] && [ -f "$LOCKFILE" ]; then
		/bin/lock -u "$LOCKFILE" 2>/dev/null
	fi
	if [ -d "$LOCKDIR" ] &&
	   [ "$(cat "$LOCKDIR/pid" 2>/dev/null)" = "$$" ]; then
		rm -f "$LOCKDIR/pid" 2>/dev/null
		rmdir "$LOCKDIR" 2>/dev/null
	fi
}
acquire_lock() {
	local i=0 holder trash
	if [ -x /bin/lock ]; then
		while [ "$i" -le 10 ]; do
			if /bin/lock "$LOCKFILE" 2>/dev/null; then
				LOCK_HELD=1
				trap 'release_lock' EXIT
				trap 'exit 130' INT
				trap 'exit 143' TERM
				cleanup_stale_temps
				return 0
			fi
			i=$((i + 1))
			sleep 1
		done
		return 1
	fi
	while ! mkdir "$LOCKDIR" 2>/dev/null; do
		i=$((i + 1))
		holder=$(cat "$LOCKDIR/pid" 2>/dev/null)
		case "$holder" in
			''|*[!0-9]*)
				# Holder has not written its PID yet (or an
				# old-format lock). Give it a grace period;
				# only a lock still PID-less after that is
				# treated as crashed-before-write.
				if [ "$i" -gt 10 ]; then
					trash="$LOCKDIR.stale.$$"
					if mv "$LOCKDIR" "$trash" 2>/dev/null; then
						rm -rf "$trash" 2>/dev/null
						i=0
						continue
					fi
					return 1
				fi
				;;
			*)
				if [ ! -d "/proc/$holder" ]; then
					# Provably dead holder: break atomically.
					trash="$LOCKDIR.stale.$$"
					if mv "$LOCKDIR" "$trash" 2>/dev/null; then
						# Re-check inside the renamed dir:
						# if a live PID appeared, put it back.
						holder=$(cat "$trash/pid" 2>/dev/null)
						case "$holder" in
							''|*[!0-9]*) rm -rf "$trash" 2>/dev/null ;;
							*)
								if [ -d "/proc/$holder" ]; then
									mv "$trash" "$LOCKDIR" 2>/dev/null
									return 1
								fi
								rm -rf "$trash" 2>/dev/null
								;;
						esac
						i=0
						continue
					fi
				fi
				[ "$i" -gt 10 ] && return 1
				;;
		esac
		sleep 1
	done
	echo "$$" > "$LOCKDIR/pid" 2>/dev/null
	LOCK_HELD=1
	trap 'release_lock' EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM
	cleanup_stale_temps
	return 0
}

# Atomically rewrite $1 keeping only lines NOT matching fixed string
# $2 (exact whole line when $3=exact, else lines ending in " $2").
# Temp files live in the same directory; rename is atomic, so a power
# cut cannot leave a truncated authorized_keys/passwd behind.
filter_file_out() { # file needle [exact]
	local file="$1" needle="$2" mode="${3:-suffix}" dir tmp content rc fmode
	[ -f "$file" ] || return 0
	dir=$(dirname "$file")
	tmp=$(mktemp "$dir/.agent-switch.XXXXXX" 2>/dev/null) ||
		tmp="$dir/.agent-switch.tmp.$$"
	content=$(mktemp "$dir/.agent-switch.XXXXXX" 2>/dev/null) ||
		content="$dir/.agent-switch.content.$$"
	cp -a "$file" "$tmp" 2>/dev/null || { rm -f "$tmp" "$content"; return 1; }
	# mktemp creates 0600; restore the target's own mode (passwd/
	# group must stay world-readable) before the atomic rename.
	fmode=$(stat -c %a "$file" 2>/dev/null)
	case "$fmode" in ''|*[!0-7]*) ;; *) chmod "$fmode" "$tmp" 2>/dev/null ;; esac
	if [ "$mode" = "exact" ]; then
		grep -vxF -- "$needle" "$file" > "$content"
	else
		grep -v -- " $needle\$" "$file" > "$content"
	fi
	rc=$?
	# grep exit 1 = no lines selected (result legitimately empty);
	# exit >1 = real error (unreadable file, I/O): fail WITHOUT
	# replacing the target, never truncate it on error.
	if [ "$rc" -gt 1 ]; then
		rm -f "$tmp" "$content"
		return 1
	fi
	cat "$content" > "$tmp" && mv "$tmp" "$file"
	rc=$?
	rm -f "$tmp" "$content"
	return $rc
}

# Print "type body comment options" for every real key line in
# authorized_keys (skips blanks/comments; tolerates an options
# prefix before the type). Options is "-" when absent, else the
# prefix fields joined by single spaces (kept last because it may
# itself contain spaces). The options prefix is part of the key's
# identity: command=/from=/restrict change what the key can do.
ak_keys() {
	[ -f "$AK" ] || return 0
	awk '
		/^[[:space:]]*($|#)/ { next }
		{
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)$/ && i < NF) {
					c = (NF > i + 1) ? $NF : "-"
					opts = "-"
					if (i > 1) {
						opts = $1
						for (j = 2; j < i; j++) opts = opts " " $j
					}
					print $i, $(i + 1), c, opts
					next
				}
			}
			print "INVALID", "-", $NF, "-"
		}' "$AK" 2>/dev/null
}
key_fingerprint() { # type body [options] — stable id, never the key itself in UI
	# Options prefix (command=, from=, restrict, ...) is hashed in
	# when present, so adding options to a trusted key makes it a
	# different (unknown) key. With no options the hash input is
	# exactly "type body" as before, keeping old baselines valid.
	local material="$1 $2"
	case "${3:-}" in ''|-) ;; *) material="$3 $1 $2" ;; esac
	if command -v sha256sum >/dev/null 2>&1; then
		printf '%s' "$material" | sha256sum | awk '{print "sha256:" $1}'
	elif command -v md5sum >/dev/null 2>&1; then
		printf '%s' "$material" | md5sum | awk '{print "md5:" $1}'
	else
		echo "body:$material"
	fi
}
key_body_present() { # body
	ak_keys | awk -v b="$1" '$2 == b { f = 1 } END { exit !f }'
}
key_body_comment_present() { # body comment — the profile's OWN line
	ak_keys | awk -v b="$1" -v c="$2" \
		'$2 == b && $3 == c { f = 1 } END { exit !f }'
}
# Print the first line of aside file $1 that is a well-formed key
# line ending in comment $2 (and carrying body $3 when given).
# Restores append ONLY this validated line, never the whole aside
# file, so a tampered/extra line in the aside can never be
# re-granted.
validated_aside_line() { # file comment [body]
	[ -f "$1" ] || return 1
	awk -v c="$2" -v b="${3:-}" '
		$NF == c {
			for (i = 1; i < NF; i++) {
				if ($i ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)$/ &&
				    (b == "" || $(i + 1) == b)) { print; found = 1; exit }
			}
		}
		END { exit !found }' "$1"
}

uci_get() { uci -q get "agent-switch.$1.$2"; }
uci_set() { uci set "agent-switch.$1.$2=$3" && uci commit agent-switch; }

# ---------- read-only detection helpers ----------
ts_installed() { command -v tailscale >/dev/null 2>&1 || [ -x /etc/init.d/tailscale ]; }
ts_running() { pidof tailscaled >/dev/null 2>&1; }
dropbear_present() { [ -x /usr/sbin/dropbear ] || command -v dropbear >/dev/null 2>&1; }

session_count() {
	# Estimate only: dropbear child sessions + uhttpd workers.
	# The dropbear listener itself is not a session, hence -1 when present.
	n=0
	d=$(pidof dropbear 2>/dev/null | wc -w)
	u=$(pidof uhttpd 2>/dev/null | wc -w)
	[ "$d" -gt 0 ] && d=$((d - 1))
	n=$((d + u))
	[ "$n" -lt 0 ] && n=0
	echo "$n"
}

grant_remaining() {
	dl=$(uci_get state grant_deadline)
	now=$(date +%s)
	case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
	if [ "$dl" -gt "$now" ]; then echo $((dl - now)); else echo 0; fi
}

# ---------- mode / test-profile helpers ----------
mode() {
	m=$(uci_get settings mode)
	case "$m" in test) echo test ;; *) echo dry-run ;; esac
}
is_test() { [ "$(mode)" = "test" ]; }
manifest_ok() { [ -f "$MANIFEST" ] && grep -q '^status=created' "$MANIFEST"; }
require_profile() {
	if is_test && ! manifest_ok; then
		echo "error=test-profile-absent"
		return 1
	fi
	return 0
}
ssh_actual() {
	if [ -f "$AK" ] && grep -q " $KEY_COMMENT\$" "$AK"; then echo on; else echo off; fi
}
panel_idx() {
	uci show rpcd 2>/dev/null | sed -n "s/^rpcd\.@login\[\([0-9]*\)\]\.username='$PROFILE_USER'/\1/p" | head -1
}
panel_actual() {
	if [ -n "$(panel_idx)" ]; then echo on; else echo off; fi
}
rpcd_restart_soon() {
	# FALLBACK ONLY (targeted session destroy below is the norm):
	# delayed so the rpcd response that triggered us can return first.
	( sleep 1; /etc/init.d/rpcd restart ) >/dev/null 2>&1 &
}
# Destroy only $1's ubus/LuCI sessions (Muse Switch v4 pattern):
# parse `ubus call session list` JSON — "ubus_rpc_session" appears
# before the "username" inside that session's data block.
destroy_user_sessions() { # username
	local sessions sids sid count=0
	command -v ubus >/dev/null 2>&1 || return 1
	sessions=$(ubus call session list 2>/dev/null) || return 1
	sids=$(printf '%s\n' "$sessions" | awk -v user="$1" '
		/"ubus_rpc_session":/ {
			if (match($0, /"[0-9a-fA-F]{16,}"/))
				sid = substr($0, RSTART + 1, RLENGTH - 2)
			else
				sid = ""
			next
		}
		/"username":/ {
			if (sid != "" && $0 ~ "\"username\":[ \t]*\"" user "\"")
				print sid
			sid = ""
		}')
	if [ -z "$sids" ]; then
		# Username present in the session list but no SID could
		# be parsed for it: fail so the caller falls back to an
		# rpcd restart instead of leaving a live session behind.
		if printf '%s\n' "$sessions" |
		   grep -q "\"username\":[[:space:]]*\"$1\""; then
			log "WARNING: session(s) for $1 present but no SID parsed; rpcd restart fallback needed"
			return 1
		fi
		return 0
	fi
	for sid in $sids; do
		ubus call session destroy \
			"{\"ubus_rpc_session\":\"$sid\"}" >/dev/null 2>&1 || return 1
		count=$((count + 1))
	done
	log "destroyed $count LuCI session(s) for $1"
	return 0
}
# After an rpcd login change for $1: reload rpcd config (gentle —
# the owner's LuCI session survives) and destroy only that user's
# stale sessions so the new/removed ACL applies immediately.
# Full restart only as fallback when reload/destroy fails.
rpcd_apply_user() { # username
	if /etc/init.d/rpcd reload >/dev/null 2>&1; then
		destroy_user_sessions "$1" && return 0
		log "WARNING: ubus session destroy for $1 failed; falling back to rpcd restart"
	else
		log "WARNING: rpcd reload failed; falling back to rpcd restart"
	fi
	rpcd_restart_soon
	return 0
}
# Aggregate session handling for multi-profile operations (master
# cut/restore, tick expiry): queue work, flush ONCE at the end —
# one SSH close, one rpcd reload + per-user session destroy —
# instead of restarting/reloading per profile.
DEFER_SESSIONS=0
PENDING_SSH_CLOSE=0
PENDING_RPCD_USERS=""
queue_ssh_close() {
	# Callers must call this ONLY when a key line was actually
	# removed; a no-op cut must not kick established sessions.
	if [ "$DEFER_SESSIONS" = "1" ]; then
		PENDING_SSH_CLOSE=1
	else
		close_ssh_sessions
	fi
}
queue_rpcd_user() { # username
	if [ "$DEFER_SESSIONS" = "1" ]; then
		case " $PENDING_RPCD_USERS " in
			*" $1 "*) ;;
			*) PENDING_RPCD_USERS="${PENDING_RPCD_USERS:+$PENDING_RPCD_USERS }$1" ;;
		esac
	else
		rpcd_apply_user "$1"
	fi
}
flush_pending_sessions() {
	local user failed=0
	if [ -n "$PENDING_RPCD_USERS" ]; then
		if /etc/init.d/rpcd reload >/dev/null 2>&1; then
			for user in $PENDING_RPCD_USERS; do
				destroy_user_sessions "$user" || failed=1
			done
			if [ "$failed" = "1" ]; then
				log "WARNING: ubus session destroy failed for some users; falling back to rpcd restart"
				rpcd_restart_soon
			fi
		else
			log "WARNING: rpcd reload failed; falling back to rpcd restart"
			rpcd_restart_soon
		fi
		PENDING_RPCD_USERS=""
	fi
	if [ "$PENDING_SSH_CLOSE" = "1" ]; then
		PENDING_SSH_CLOSE=0
		close_ssh_sessions
	fi
}
ppid_of() { # pid -> parent pid (comm may contain spaces/parens)
	local rest
	rest=$(sed -n 's/^.*) //p' "/proc/$1/stat" 2>/dev/null)
	set -- $rest
	echo "${2:-0}"
}
comm_of() { # pid -> /proc/<pid>/comm (kernel-truncated to 15 chars)
	cat "/proc/$1/comm" 2>/dev/null
}
is_ssh_daemon_comm() { # comm
	case "$1" in dropbear|sshd|sshd-session) return 0 ;; *) return 1 ;; esac
}
close_ssh_sessions() {
	# Called ONLY after a cut key line has actually been removed
	# from authorized_keys (callers verify removal first), so any
	# reconnect attempt is rejected. Dropbear sessions land as
	# root and cannot be reliably attributed to a specific key
	# (the auth log rotates and PIDs are reused), so this is
	# deliberately blunt: terminate every SSH session child of
	# the listener(s). The listener itself, LuCI/rpcd and every
	# still-valid key are untouched, so the owner and legitimate
	# key holders reconnect at once. Every candidate PID is
	# verified via /proc/<pid>/comm (dropbear/sshd/sshd-session)
	# before signalling, so a reused PID is never killed.
	# The ancestor chain of this process is spared so a cut issued
	# from an SSH CLI cannot kill its own caller mid-operation;
	# a panel (rpcd) cut has no SSH ancestor and closes them all.
	# Detached and delayed so the triggering response returns and
	# all state is already committed before any session dies.
	local listeners="" f p d pid keep=" $$ " guard=0
	for f in /var/run/dropbear*.pid /var/run/sshd*.pid; do
		[ -f "$f" ] || continue
		p=$(cat "$f" 2>/dev/null)
		case "$p" in ''|*[!0-9]*) continue ;; esac
		# Verify the PID file still names an SSH daemon.
		is_ssh_daemon_comm "$(comm_of "$p")" &&
			listeners="$listeners $p"
	done
	if [ -z "$listeners" ]; then
		# PID-file fallback: scan /proc for SSH daemons whose
		# parent is init (listeners, not session children).
		for d in /proc/[0-9]*; do
			pid=${d#/proc/}
			is_ssh_daemon_comm "$(comm_of "$pid")" || continue
			[ "$(ppid_of "$pid")" = "1" ] &&
				listeners="$listeners $pid"
		done
	fi
	case "$listeners" in *[![:space:]]*) ;; *) return 0 ;; esac
	p=$$
	while [ "$p" -gt 1 ] && [ "$guard" -lt 32 ]; do
		p=$(ppid_of "$p")
		case "$p" in ''|*[!0-9]*) break ;; esac
		keep="$keep$p "
		guard=$((guard + 1))
	done
	(
		sleep 1
		for sig in TERM KILL; do
			for d in /proc/[0-9]*; do
				pid=${d#/proc/}
				ppid=$(ppid_of "$pid")
				case " $listeners " in *" $ppid "*) ;; *) continue ;; esac
				case "$keep" in *" $pid "*) continue ;; esac
				# Re-verify identity at kill time (PID reuse).
				case "$(cat "/proc/$pid/comm" 2>/dev/null)" in
					dropbear|sshd|sshd-session) ;;
					*) continue ;;
				esac
				kill -$sig "$pid" 2>/dev/null
			done
			sleep 1
		done
	) >/dev/null 2>&1 &
	log "established SSH sessions closed (all SSH sessions; cut key already removed, reconnect rejected)"
}
arm_restore() {
	# Owner decision (2026-12-11): a manual cut STAYS cut until the
	# owner turns it back on. No auto-restore timer is ever armed;
	# the only timed behavior is a temporary grant expiring to cut.
	uci_set state restore_deadline 0
}
clear_restore_if_on() {
	if [ "$(ssh_actual)" = "on" ] && [ "$(panel_actual)" = "on" ]; then
		uci_set state restore_deadline 0
	fi
}

ssh_apply() { # on|off — only the agent-switch-test key line
	if [ "$1" = "off" ]; then
		if [ "$(ssh_actual)" = "on" ]; then
			grep " $KEY_COMMENT\$" "$AK" | head -1 > "$KEY_ASIDE" || return 1
			chmod 600 "$KEY_ASIDE"
			# Remove exactly the line we set aside, nothing else.
			filter_file_out "$AK" "$(cat "$KEY_ASIDE")" exact || return 1
			chmod 600 "$AK"
			[ "$(ssh_actual)" = "off" ] || return 1
			# Key line actually removed; now close established
			# sessions so the cut is immediate, not just for
			# new connections. (No removal = no session kick.)
			queue_ssh_close
		fi
		return 0
	else
		if [ "$(ssh_actual)" = "off" ] && [ -s "$KEY_ASIDE" ]; then
			local aside_line
			aside_line=$(validated_aside_line "$KEY_ASIDE" "$KEY_COMMENT") ||
				return 1
			printf '%s\n' "$aside_line" >> "$AK" || return 1
			chmod 600 "$AK"
		fi
		[ "$(ssh_actual)" = "on" ]
	fi
}

panel_backup() {
	idx=$(panel_idx)
	[ -n "$idx" ] || return 0
	{
		echo "username=$(uci -q get rpcd.@login[$idx].username)"
		echo "password=$(uci -q get rpcd.@login[$idx].password)"
		echo "read=$(uci -q get rpcd.@login[$idx].read)"
		echo "write=$(uci -q get rpcd.@login[$idx].write)"
	} > "$LOGIN_BACKUP"
	chmod 600 "$LOGIN_BACKUP"
}

panel_apply_readonly() {
	idx=$(panel_idx)
	[ -n "$idx" ] || return 0
	uci -q delete "rpcd.@login[$idx].read"
	uci -q delete "rpcd.@login[$idx].write"
	uci add_list "rpcd.@login[$idx].read=luci-base"
	if [ "$(uci_get state readonly)" != "1" ]; then
		uci add_list "rpcd.@login[$idx].write=luci-base"
	fi
	uci commit rpcd
}

panel_apply() { # on|off — only the agenttest rpcd login
	if [ "$1" = "off" ]; then
		idx=$(panel_idx)
		if [ -n "$idx" ]; then
			panel_backup || return 1
			uci delete "rpcd.@login[$idx]" || return 1
			uci commit rpcd || return 1
			queue_rpcd_user "$PROFILE_USER"
		fi
		[ -z "$(panel_idx)" ]
	else
		if [ -z "$(panel_idx)" ] && [ -f "$LOGIN_BACKUP" ]; then
			pw=$(sed -n 's/^password=//p' "$LOGIN_BACKUP" | head -1)
			uci add rpcd login >/dev/null || return 1
			uci set "rpcd.@login[-1].username=$PROFILE_USER" || return 1
			uci set "rpcd.@login[-1].password=${pw:-\$p\$$PROFILE_USER}" || return 1
			uci commit rpcd || return 1
			panel_apply_readonly
			queue_rpcd_user "$PROFILE_USER"
		fi
		[ -n "$(panel_idx)" ]
	fi
}

# ---------- status ----------
status() {
	echo "now=$(date +%s)"
	echo "mode=$(mode)"
	if is_test; then echo "dry_run=0"; else echo "dry_run=1"; fi
	echo "profile_user=$PROFILE_USER"
	if manifest_ok; then echo "profile_present=1"; else echo "profile_present=0"; fi
	profiles_total=0; profiles_on=0; profiles_master_cut=0
	for slug in $(agent_slugs); do
		profiles_total=$((profiles_total + 1))
		if [ "$(p_ssh_actual "$slug")" = "on" ] ||
		   [ "$(p_panel_actual "$slug")" = "on" ]; then
			profiles_on=$((profiles_on + 1))
		fi
		if [ "$(uci_get "$slug" master_cut_ssh)" = "1" ] ||
		   [ "$(uci_get "$slug" master_cut_panel)" = "1" ]; then
			profiles_master_cut=$((profiles_master_cut + 1))
		fi
	done
	profiles_invalid=0
	for raw in $(all_agent_sections); do
		valid_slug "$raw" || profiles_invalid=$((profiles_invalid + 1))
	done
	echo "profiles_invalid=$profiles_invalid"
	echo "profiles_count=$profiles_total"
	echo "profiles_total=$profiles_total"
	echo "profiles_on=$profiles_on"
	echo "profiles_master_cut=$profiles_master_cut"
	echo "ssh_actual=$(ssh_actual)"
	echo "panel_actual=$(panel_actual)"
	echo "restore_deadline=$(uci_get state restore_deadline)"
	echo "language=$(uci_get settings language)"
	echo "master_desired=$(uci_get state master)"
	echo "ssh_desired=$(uci_get state ssh)"
	echo "panel_desired=$(uci_get state panel)"
	echo "tailscale_desired=$(uci_get state tailscale)"
	echo "readonly=$(uci_get state readonly)"
	echo "grant_minutes=$(uci_get state grant_minutes)"
	echo "grant_deadline=$(uci_get state grant_deadline)"
	echo "grant_remaining=$(grant_remaining)"
	echo "schedule_enabled=$(uci_get settings schedule_enabled)"
	echo "schedule_time=$(uci_get settings schedule_time)"
	echo "after_power=$(uci_get settings after_power)"
	if ts_installed; then echo "tailscale_installed=1"; else echo "tailscale_installed=0"; fi
	if ts_running; then echo "tailscale_running=1"; else echo "tailscale_running=0"; fi
	if dropbear_present; then echo "dropbear_present=1"; else echo "dropbear_present=0"; fi
	echo "master_prev_ssh=$(uci_get state master_prev_ssh)"
	echo "master_prev_panel=$(uci_get state master_prev_panel)"
	echo "master_prev_tailscale=$(uci_get state master_prev_tailscale)"
	last_tick=$(cat "$BASE/last-tick" 2>/dev/null)
	case "$last_tick" in ''|*[!0-9]*) last_tick=0 ;; esac
	echo "last_tick=$last_tick"
	if [ "$last_tick" -gt 0 ]; then
		echo "tick_age=$(( $(date +%s) - last_tick ))"
	else
		echo "tick_age=-1"
	fi
	echo "sessions=$(session_count)"
}

# ---------- security checklist (read-only) ----------
checklist() {
	pass=0
	total=0

	# 1. root password set?
	total=$((total + 1))
	rootpw=$(awk -F: '$1=="root"{print $2}' /etc/shadow 2>/dev/null)
	# Locked / no-password markers: empty, !, !!, !<hash>, *,
	# *LK*, *NP*, x. Note '*' quoted is a literal star, so *LK*
	# needs its own literal pattern.
	case "$rootpw" in
		''|'!'*|'*'|'*LK*'|'*NP*'|'x') echo "root_password=0" ;;
		*) echo "root_password=1"; pass=$((pass + 1)) ;;
	esac

	# 2. SSH password authentication off?
	total=$((total + 1))
	# Every dropbear instance must have password auth off; checking
	# only the first section would miss a second listening instance.
	pa=off; rpa=off; db_sections=0
	for s in $(uci show dropbear 2>/dev/null | sed -n "s/^dropbear\.\([^.=]*\)=dropbear$/\1/p"); do
		db_sections=$((db_sections + 1))
		# 'off' and '0' both mean disabled in dropbear UCI.
		case "$(uci -q get "dropbear.$s.PasswordAuth")" in
			off|0) ;; *) pa=on ;;
		esac
		case "$(uci -q get "dropbear.$s.RootPasswordAuth")" in
			off|0) ;; *) rpa=on ;;
		esac
	done
	[ "$db_sections" = "0" ] && { pa=unset; rpa=unset; }
	echo "ssh_password_auth=$pa"
	echo "ssh_root_password_auth=$rpa"
	# OpenSSH, if present alongside dropbear, is a second SSH
	# door: its password auth must be explicitly off too.
	# Unknown (no config / no explicit setting = OpenSSH default
	# "yes") fails the check, it never passes silently.
	openssh_present=0; openssh_pa=absent; openssh_root=absent
	if [ -x /usr/sbin/sshd ] || command -v sshd >/dev/null 2>&1 ||
	   [ -x /etc/init.d/sshd ]; then
		openssh_present=1
		openssh_pa=unknown; openssh_root=unknown; openssh_kbd=unknown
		# sshd uses the FIRST obtained value; the stock config
		# Includes sshd_config.d/*.conf first, so scan those
		# before the main file.
		for cfg in /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config; do
			[ -f "$cfg" ] || continue
			if [ "$openssh_pa" = "unknown" ]; then
				v=$(sed -n 's/^[[:space:]]*PasswordAuthentication[[:space:]]\{1,\}\([A-Za-z]*\).*/\1/p' "$cfg" | head -1)
				case "$v" in
					no) openssh_pa=off ;;
					yes) openssh_pa=on ;;
				esac
			fi
			if [ "$openssh_kbd" = "unknown" ]; then
				v=$(sed -n 's/^[[:space:]]*KbdInteractiveAuthentication[[:space:]]\{1,\}\([A-Za-z]*\).*/\1/p' "$cfg" | head -1)
				case "$v" in
					no) openssh_kbd=off ;;
					yes) openssh_kbd=on ;;
				esac
			fi
			if [ "$openssh_root" = "unknown" ]; then
				v=$(sed -n 's/^[[:space:]]*PermitRootLogin[[:space:]]\{1,\}\([A-Za-z-]*\).*/\1/p' "$cfg" | head -1)
				case "$v" in
					no|prohibit-password|forced-commands-only) openssh_root=off ;;
					yes) openssh_root=on ;;
				esac
			fi
		done
		[ "$openssh_pa" = "off" ] && [ "$openssh_kbd" = "on" ] &&
			openssh_pa=on
	fi
	echo "openssh_present=$openssh_present"
	echo "openssh_password_auth=$openssh_pa"
	echo "openssh_root_password_auth=$openssh_root"
	if [ "$pa" = "off" ] && [ "$rpa" = "off" ] &&
	   { [ "$openssh_present" = "0" ] ||
	     { [ "$openssh_pa" = "off" ] && [ "$openssh_root" = "off" ]; }; }; then
		echo "ssh_password_off=1"; pass=$((pass + 1))
	else
		echo "ssh_password_off=0"
	fi

	# 3. authorized_keys: presence, count, comments only (never key material)
	if [ -f "$AK" ]; then
		echo "authorized_keys_present=1"
		# Count real key lines only: blanks and # comment lines
		# are not keys (ak_keys already skips both).
		count=$(ak_keys | grep -c .)
		comments=$(ak_keys | awk '{print $3}' | tr '\n' ' ')
		echo "authorized_keys_count=${count:-0}"
		echo "authorized_keys_comments=$comments"
	else
		echo "authorized_keys_present=0"
		echo "authorized_keys_count=0"
		echo "authorized_keys_comments="
		comments=""
	fi

	# 4. unknown keys vs owner-approved baseline. The baseline stores
	# key FINGERPRINTS (hash of options+type+body), not just
	# comments: a key that merely copies a trusted comment (e.g.
	# "hatch") is still unknown, and adding an options prefix
	# (command=/from=/restrict) to a trusted key changes its
	# fingerprint. Legacy comment-only baselines are honoured but
	# flagged baseline_legacy=1 so the owner re-sets them. Scored
	# (6 checks total): an unset baseline is a failed check, not
	# excluded from total.
	total=$((total + 1))
	baseline=$(uci_get profile baseline_key_comments)
	baseline_fps=$(uci_get profile baseline_key_fingerprints)
	baseline_at=$(uci_get profile baseline_set_at)
	if [ -z "$baseline" ] && [ -z "$baseline_fps" ]; then
		echo "baseline_set=0"
		echo "baseline_legacy=0"
		echo "baseline_set_at="
		echo "baseline_key_count=0"
		echo "unknown_keys=baseline_not_set"
	else
		echo "baseline_set=1"
		echo "baseline_set_at=$baseline_at"
		unknown=""
		if [ -n "$baseline_fps" ]; then
			echo "baseline_legacy=0"
			bcount=0
			for b in $baseline_fps; do bcount=$((bcount + 1)); done
			echo "baseline_key_count=$bcount"
			# Fingerprints of owner-created profile keys are known
			# by construction (from their manifests, not comments).
			profile_fps=""
			for slug in $(agent_slugs); do
				mf=$(p_manifest "$slug")
				[ -f "$mf" ] || continue
				kt=$(sed -n 's/^key_type=//p' "$mf" | head -1)
				kb=$(sed -n 's/^key_body=//p' "$mf" | head -1)
				[ -n "$kt" ] && [ -n "$kb" ] &&
					profile_fps="$profile_fps $(key_fingerprint "$kt" "$kb")"
			done
			while read -r kt kb kc kopts; do
				[ -n "$kt" ] || continue
				if [ "$kt" = "INVALID" ]; then
					unknown="$unknown $kc"
					continue
				fi
				fp=$(key_fingerprint "$kt" "$kb" "$kopts")
				found=0
				for b in $baseline_fps $profile_fps; do
					[ "$fp" = "$b" ] && found=1
				done
				[ "$found" = "0" ] && unknown="$unknown $kc"
			done <<EOF
$(ak_keys)
EOF
		else
			echo "baseline_legacy=1"
			bcount=0
			for b in $baseline; do bcount=$((bcount + 1)); done
			echo "baseline_key_count=$bcount"
			for c in $comments; do
				found=0
				for b in $baseline; do
					[ "$c" = "$b" ] && found=1
				done
				for b in $(agent_slugs); do
					[ "$c" = "agent-$b" ] && found=1
				done
				[ "$found" = "0" ] && unknown="$unknown $c"
			done
		fi
		if [ -n "$unknown" ]; then
			echo "unknown_keys=$unknown"
		else
			echo "unknown_keys=none"
			pass=$((pass + 1))
		fi
	fi

	# 5. LuCI HTTPS listening?  6. HTTP->HTTPS redirect on?
	# (HTTPS without redirect still leaves a plaintext login page,
	# so redirect_https is its own scored check.)
	total=$((total + 1))
	https=$(uci -q get uhttpd.main.listen_https)
	redirect=$(uci -q get uhttpd.main.redirect_https)
	if [ -n "$https" ]; then echo "luci_https=1"; pass=$((pass + 1)); else echo "luci_https=0"; fi
	total=$((total + 1))
	case "$redirect" in
		1|on|true)
			echo "luci_redirect_https=1"; pass=$((pass + 1)) ;;
		*)
			echo "luci_redirect_https=0" ;;
	esac

	# 7. WAN exposure check. Stock OpenWrt allow rules (DHCP renew,
	# DHCPv6, ICMP/ICMPv6, IGMP/MLD, IPsec ESP/ISAKMP, ping) are NOT
	# open ports and must not warn. Flag only real exposure:
	# non-standard ACCEPT rules from wan, wan port forwards
	# (redirects), and a wan zone whose input policy is ACCEPT.
	total=$((total + 1))
	wan_rules=0
	wan_standard=0
	wan_accept=0
	# WAN zones identified by network MEMBERSHIP (zone contains
	# the wan/wan6 networks), not only by the name "wan": a
	# renamed WAN zone must not hide its exposure. Rules and
	# redirects whose src is any such zone count.
	wan_zones=""
	wan_zone_accept=0
	for s in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\([^.=]*\)=zone$/\1/p"); do
		zname=$(uci -q get "firewall.$s.name")
		is_wan=0
		[ "$zname" = "wan" ] && is_wan=1
		for net in $(uci -q get "firewall.$s.network"); do
			case "$net" in wan|wan6) is_wan=1 ;; esac
		done
		[ "$is_wan" = "1" ] || continue
		wan_zones="$wan_zones $zname"
		[ "$(uci -q get "firewall.$s.input")" = "ACCEPT" ] &&
			wan_zone_accept=1
	done
	# Enumerate by section TYPE so named sections (config rule
	# 'myrule') are checked too, not only anonymous @rule[N].
	# src='wan' and src='*' (any zone, incl. WAN) both count.
	for s in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\([^.=]*\)=rule$/\1/p"); do
		src_zone=$(uci -q get "firewall.$s.src")
		case " $wan_zones " in
			*" $src_zone "*) ;;
			*) [ "$src_zone" = "*" ] || continue ;;
		esac
		wan_rules=$((wan_rules + 1))
		rname=$(uci -q get "firewall.$s.name")
		target=$(uci -q get "firewall.$s.target")
		proto=$(uci -q get "firewall.$s.proto")
		dport=$(uci -q get "firewall.$s.dest_port")
		[ "$(uci -q get "firewall.$s.enabled")" = "0" ] && continue
		standard=0
		# A stock rule NAME alone is never enough (a rule renamed
		# "Allow-Ping" opening TCP/22 must still warn): the name
		# must match its expected protocol/port, or the rule must
		# have intrinsically safe characteristics. ICMP/ICMPv6/
		# IGMP/ESP carry no service port; UDP 68/546 are DHCP
		# client replies, not listening services.
		case "$proto" in
			icmp|icmpv6|igmp|esp) standard=1 ;;
			udp)
				case "$dport" in 68|546) standard=1 ;; esac
				if [ "$rname" = "Allow-ISAKMP" ] && [ "$dport" = "500" ]; then
					standard=1
				fi
				;;
		esac
		if [ "$standard" = "1" ]; then
			wan_standard=$((wan_standard + 1))
		elif [ "$target" = "ACCEPT" ]; then
			wan_accept=$((wan_accept + 1))
		fi
	done
	# Port forwards from wan (or src='*') are real exposure.
	wan_redirects=0
	for s in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\([^.=]*\)=redirect$/\1/p"); do
		src_zone=$(uci -q get "firewall.$s.src")
		case " $wan_zones " in
			*" $src_zone "*) ;;
			*) [ "$src_zone" = "*" ] || continue ;;
		esac
		[ "$(uci -q get "firewall.$s.enabled")" = "0" ] && continue
		wan_redirects=$((wan_redirects + 1))
	done
	# wan_zone_accept computed above by network membership.
	wan_open_ports=$((wan_accept + wan_redirects + wan_zone_accept))
	echo "wan_rules=$wan_rules"
	echo "wan_standard_rules=$wan_standard"
	echo "wan_redirects=$wan_redirects"
	echo "wan_zone_input_accept=$wan_zone_accept"
	echo "wan_open_ports=$wan_open_ports"
	if [ "$wan_open_ports" = "0" ]; then pass=$((pass + 1)); fi

	# 8. Tailscale present (informational, not scored)
	if ts_installed; then echo "tailscale_present=1"; else echo "tailscale_present=0"; fi
	if ts_running; then echo "tailscale_running=1"; else echo "tailscale_running=0"; fi

	# 9. firewall defaults input policy: ACCEPT exposes every
	# listening service on every zone without its own policy.
	total=$((total + 1))
	defaults_input_accept=0
	for s in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\([^.=]*\)=defaults$/\1/p"); do
		[ "$(uci -q get "firewall.$s.input")" = "ACCEPT" ] &&
			defaults_input_accept=1
	done
	echo "firewall_defaults_input_accept=$defaults_input_accept"
	[ "$defaults_input_accept" = "0" ] && pass=$((pass + 1))

	# 10. tick heartbeat: a live grant depends on the per-minute
	# tick to expire it. Scored only while a grant is active;
	# stale (>180s) or missing heartbeat then fails the check.
	last_tick=$(cat "$BASE/last-tick" 2>/dev/null)
	case "$last_tick" in ''|*[!0-9]*) last_tick=0 ;; esac
	if [ "$last_tick" -gt 0 ]; then
		tick_age=$(( $(date +%s) - last_tick ))
	else
		tick_age=-1
	fi
	echo "last_tick=$last_tick"
	echo "tick_age=$tick_age"
	if any_grant_active; then
		echo "grant_active=1"
		total=$((total + 1))
		if [ "$tick_age" -ge 0 ] && [ "$tick_age" -le 180 ]; then
			echo "tick_stale=0"; pass=$((pass + 1))
		else
			echo "tick_stale=1"
		fi
	else
		echo "grant_active=0"
		echo "tick_stale=0"
	fi

	echo "checklist_pass=$pass"
	echo "checklist_total=$total"
	if [ "$total" -gt 0 ]; then
		echo "score=$((pass * 100 / total))"
	else
		echo "score=0"
	fi
}

# ---------- key baseline (owner action) ----------
baseline_set() {
	# Records the CURRENT authorized_keys as owner-approved: comments
	# for display plus a fingerprint (hash of options+type+body) per key for
	# unknown-key detection. Never adds/removes keys, and is only
	# ever run when the owner presses the panel button (root-only ACL).
	if [ ! -f "$AK" ]; then
		echo "error=no-authorized-keys"
		return 1
	fi
	comments=""
	fps=""
	count=0
	while read -r kt kb kc kopts; do
		[ -n "$kt" ] || continue
		if [ "$kt" = "INVALID" ]; then
			echo "error=bad-key-line"
			return 1
		fi
		case "$kc" in
			*[!A-Za-z0-9_.@-]*)
				echo "error=bad-key-comment"
				return 1
				;;
		esac
		fp=$(key_fingerprint "$kt" "$kb" "$kopts")
		case " $fps " in
			*" $fp "*) ;;
			*)
				fps="${fps:+$fps }$fp"
				comments="${comments:+$comments }$kc"
				count=$((count + 1))
				;;
		esac
	done <<EOF
$(ak_keys)
EOF
	if [ "$count" = "0" ]; then
		echo "error=no-keys"
		return 1
	fi
	at=$(date '+%Y-%m-%d %H:%M:%S')
	uci set "agent-switch.profile.baseline_key_comments=$comments"
	uci set "agent-switch.profile.baseline_key_fingerprints=$fps"
	uci set "agent-switch.profile.baseline_set_at=$at"
	uci commit agent-switch
	log "key baseline set by owner: $count key(s) recorded as trusted (fingerprints)"
	echo "result=ok"
	echo "baseline_set=1"
	echo "baseline_set_at=$at"
	echo "baseline_key_count=$count"
	echo "baseline_key_comments=$comments"
}

# ---------- writers (dry-run desired state / test real actions) ----------
sync_master() {
	if [ "$(uci_get state ssh)" = "on" ] && [ "$(uci_get state panel)" = "on" ] && [ "$(uci_get state tailscale)" = "on" ]; then
		uci_set state master on
	else
		uci_set state master off
	fi
}

set_path() { # path on|off
	case "$1" in
		ssh|panel|tailscale) ;;
		*) echo "error=unknown-path"; return 1 ;;
	esac
	case "$2" in
		on|off) ;;
		*) echo "error=bad-value"; return 1 ;;
	esac
	if [ "$1" != "tailscale" ]; then
		require_profile || return 1
	fi
	uci_set state "$1" "$2"
	# Manual owner action supersedes recorded master-cut prev.
	uci set "agent-switch.state.master_cut_$1=0"
	uci set "agent-switch.state.master_prev_$1="
	uci commit agent-switch
	sync_master
	if is_test && [ "$1" = "ssh" ] && ! ssh_apply "$2"; then
		echo "error=apply-failed"; return 1
	fi
	if is_test && [ "$1" = "panel" ] && ! panel_apply "$2"; then
		echo "error=apply-failed"; return 1
	fi
	if is_test && [ "$1" != "tailscale" ]; then
		if [ "$2" = "off" ]; then arm_restore; else clear_restore_if_on; fi
		log "$1 -> $2 (test profile, real)"
	else
		log "$1 -> $2 ($(mode), simulated)"
	fi
	echo "result=ok"
	echo "mode=$(mode)"
}

# Master cut/restore across ALL real agent profiles (profiles are
# real in any global mode, so master off cuts them even in dry-run).
# Per profile/path the pre-cut desired state is recorded in UCI
# (master_prev_ssh/master_prev_panel + master_cut_* flags) so
# master on restores exactly what was on. Idempotent: a repeated
# master off never overwrites the recorded prev with "off" (the
# cut flag guards it), and master on touches only profiles that
# carry a cut flag — manual per-profile state is otherwise left
# alone. A manual profile_set/profile_grant clears that path's
# flag (owner action supersedes the recorded prev), as does grant
# expiry in tick (an expired grant must not be resurrected).
# Callers set DEFER_SESSIONS=1 and flush once afterwards.
master_profiles_off() {
	local slug prev failed=0
	for slug in $(all_agent_sections); do
		if valid_slug "$slug"; then
			if ! profile_operable "$slug"; then
				log "WARNING: master cut skipped profile $slug (manifest/UCI mismatch); cut it manually"
				failed=1
				continue
			fi
		elif raw_profile_recovery_ok "$slug"; then
			# M9: invalid-slug section with safe derived names
			# is cut too; master on never restores it.
			log "WARNING: master cut including invalid-slug section $slug (recovery cut, derived names)"
		else
			log "WARNING: master cut skipped unsafe/invalid section $slug; cut it manually"
			failed=1
			continue
		fi
		if [ "$(uci_get "$slug" master_cut_ssh)" != "1" ]; then
			prev=$(uci_get "$slug" ssh_desired)
			case "$prev" in on|off) ;; *) prev=$(p_ssh_actual "$slug") ;; esac
			uci set "agent-switch.$slug.master_prev_ssh=$prev"
			uci set "agent-switch.$slug.master_cut_ssh=1"
		fi
		if [ "$(uci_get "$slug" master_cut_panel)" != "1" ]; then
			prev=$(uci_get "$slug" panel_desired)
			case "$prev" in on|off) ;; *) prev=$(p_panel_actual "$slug") ;; esac
			uci set "agent-switch.$slug.master_prev_panel=$prev"
			uci set "agent-switch.$slug.master_cut_panel=1"
		fi
		uci set "agent-switch.$slug.ssh_desired=off"
		uci set "agent-switch.$slug.panel_desired=off"
		uci commit agent-switch
		p_ssh_apply "$slug" off ||
			{ log "WARNING: master cut ssh failed for profile $slug"; failed=1; }
		p_panel_apply "$slug" off ||
			{ log "WARNING: master cut panel failed for profile $slug"; failed=1; }
		log "profile $slug cut by master off (prev recorded)"
	done
	return $failed
}
master_profiles_on() {
	local slug prev_ssh prev_panel failed=0
	for slug in $(agent_slugs); do
		[ "$(uci_get "$slug" master_cut_ssh)" = "1" ] ||
		[ "$(uci_get "$slug" master_cut_panel)" = "1" ] || continue
		if ! profile_operable "$slug"; then
			log "WARNING: master restore skipped profile $slug (manifest/UCI mismatch); prev kept"
			failed=1
			continue
		fi
		if [ "$(manifest_status "$slug")" = "creating" ]; then
			log "WARNING: master restore skipped profile $slug (status=creating, incomplete); prev kept, stays cut"
			failed=1
			continue
		fi
		if [ "$(uci_get "$slug" master_cut_ssh)" = "1" ]; then
			prev_ssh=$(uci_get "$slug" master_prev_ssh)
			if [ "$prev_ssh" = "on" ] && p_ssh_apply "$slug" on; then
				uci set "agent-switch.$slug.ssh_desired=on"
			else
				[ "$prev_ssh" = "on" ] &&
					log "profile $slug ssh prev=on but no key to restore; stays off"
				p_ssh_apply "$slug" off
				uci set "agent-switch.$slug.ssh_desired=off"
			fi
			uci set "agent-switch.$slug.master_cut_ssh=0"
			uci set "agent-switch.$slug.master_prev_ssh="
		fi
		if [ "$(uci_get "$slug" master_cut_panel)" = "1" ]; then
			prev_panel=$(uci_get "$slug" master_prev_panel)
			if [ "$prev_panel" = "on" ]; then
				if p_panel_apply "$slug" on; then
					uci set "agent-switch.$slug.panel_desired=on"
					uci set "agent-switch.$slug.master_cut_panel=0"
					uci set "agent-switch.$slug.master_prev_panel="
				else
					# Keep flag+prev: next master on retries.
					log "WARNING: master restore panel failed for profile $slug; prev kept for retry"
					failed=1
				fi
			else
				p_panel_apply "$slug" off
				uci set "agent-switch.$slug.panel_desired=off"
				uci set "agent-switch.$slug.master_cut_panel=0"
				uci set "agent-switch.$slug.master_prev_panel="
			fi
		fi
		uci commit agent-switch
		log "profile $slug restored by master on (prev applied)"
	done
	return $failed
}

master_set() { # on|off — profiles always real; test profile real in test mode, tailscale simulated
	local test_ok=1 failed=0 path prev target any_cut=0
	case "$1" in
		on|off) ;;
		*) echo "error=bad-value"; return 1 ;;
	esac
	if is_test && ! manifest_ok; then
		# A missing test profile must not block cutting the real
		# profiles; only error when there is nothing else to cut.
		if [ -z "$(all_agent_sections)" ]; then
			echo "error=test-profile-absent"; return 1
		fi
		test_ok=0
		log "WARNING: master $1 with test profile absent; real profiles still applied"
	fi
	# M7: record each main path's desired state before a master
	# cut (guarded by its cut flag, so a repeated master off
	# never overwrites prev with "off"); master on restores
	# exactly that prev instead of forcing everything on. With
	# no cut flags recorded (legacy/manual state) master on
	# turns all paths on, as before.
	if [ "$1" = "off" ]; then
		for path in ssh panel tailscale; do
			if [ "$(uci_get state "master_cut_$path")" != "1" ]; then
				prev=$(uci_get state "$path")
				case "$prev" in on|off) ;; *)
					case "$path" in
						ssh) prev=$(ssh_actual) ;;
						panel) prev=$(panel_actual) ;;
						*) prev=off ;;
					esac ;;
				esac
				uci set "agent-switch.state.master_prev_$path=$prev"
				uci set "agent-switch.state.master_cut_$path=1"
			fi
			uci set "agent-switch.state.$path=off"
		done
		uci set "agent-switch.state.master=off"
		uci commit agent-switch
	else
		for path in ssh panel tailscale; do
			[ "$(uci_get state "master_cut_$path")" = "1" ] && any_cut=1
		done
		for path in ssh panel tailscale; do
			if [ "$(uci_get state "master_cut_$path")" = "1" ]; then
				target=$(uci_get state "master_prev_$path")
				case "$target" in on|off) ;; *) target=off ;; esac
			elif [ "$any_cut" = "1" ]; then
				# Path was manually set after the cut; leave it.
				target=$(uci_get state "$path")
				case "$target" in on|off) ;; *) target=off ;; esac
			else
				target=on
			fi
			uci set "agent-switch.state.$path=$target"
			uci set "agent-switch.state.master_cut_$path=0"
			uci set "agent-switch.state.master_prev_$path="
			eval "target_$path=$target"
		done
		uci commit agent-switch
		sync_master
	fi
	DEFER_SESSIONS=1
	if is_test && [ "$test_ok" = "1" ]; then
		if [ "$1" = "off" ]; then
			ssh_apply off || failed=1
			panel_apply off || failed=1
			arm_restore
		else
			ssh_apply "$target_ssh" || failed=1
			panel_apply "$target_panel" || failed=1
			if [ "$target_ssh" = "on" ] && [ "$target_panel" = "on" ]; then
				uci_set state restore_deadline 0
			else
				arm_restore
			fi
		fi
	fi
	if [ "$1" = "off" ]; then
		master_profiles_off || failed=1
	else
		master_profiles_on || failed=1
	fi
	DEFER_SESSIONS=0
	flush_pending_sessions
	if is_test; then
		log "master -> $1 (test profile + all agent profiles, real; tailscale simulated)"
	else
		log "master -> $1 (dry-run test profile; all agent profiles real)"
	fi
	if [ "$failed" = "1" ]; then
		# Surface the failure; keep the usual result fields.
		if [ "$1" = "off" ]; then
			echo "error=partial-cut"
		else
			echo "error=partial-restore"
		fi
		echo "mode=$(mode)"
		echo "master_profiles_failed=$failed"
		return 1
	fi
	echo "result=ok"
	echo "mode=$(mode)"
	echo "master_profiles_failed=$failed"
}

setting() { # key value
	case "$1" in
		readonly)
			case "$2" in 0|1) ;; *) echo "error=bad-value"; return 1 ;; esac
			require_profile || return 1
			uci_set state readonly "$2"
			if is_test; then
				panel_apply_readonly
				[ -n "$(panel_idx)" ] && rpcd_apply_user "$PROFILE_USER"
				log "setting readonly=$2 (test profile, real)"
			else
				log "setting readonly=$2 (dry-run)"
			fi
			;;
		language)
			case "$2" in en|fa) uci_set settings language "$2" ;; *) echo "error=bad-value"; return 1 ;; esac
			# Language changes are UI preference only: never logged.
			;;
		mode)
			case "$2" in
				dry-run) uci_set settings mode dry-run ;;
				test)
					if manifest_ok; then
						uci_set settings mode test
					else
						echo "error=test-profile-absent"; return 1
					fi
					;;
				*) echo "error=bad-value"; return 1 ;;
			esac
			log "setting mode=$2"
			;;
		after_power)
			case "$2" in restore|on|off) uci_set settings after_power "$2" ;; *) echo "error=bad-value"; return 1 ;; esac
			log "setting after_power=$2 ($(mode))"
			;;
		schedule_time)
			# Hour 00-23 only (24:00-29:59 are not valid times).
			case "$2" in [01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) uci_set settings schedule_time "$2" ;; *) echo "error=bad-value"; return 1 ;; esac
			log "setting schedule_time=$2 ($(mode))"
			;;
		schedule_enabled)
			case "$2" in 0|1) uci_set settings schedule_enabled "$2" ;; *) echo "error=bad-value"; return 1 ;; esac
			log "setting schedule_enabled=$2 ($(mode))"
			;;
		# baseline_key_comments/fingerprints are deliberately NOT
		# writable via setting: the trusted-key baseline may only
		# be recorded by the owner pressing the baseline button
		# (baseline_set), never edited piecemeal through settings.
		*) echo "error=unknown-setting"; return 1 ;;
	esac
	echo "result=ok"
	echo "mode=$(mode)"
}

grant() { # minutes: 0 = cancel timer, else temporary access window
	case "$1" in
		0|1|30|60|120|480) ;;
		*) echo "error=bad-value"; return 1 ;;
	esac
	require_profile || return 1
	if [ "$1" = "0" ]; then
		uci_set state grant_minutes 0
		uci_set state grant_deadline 0
		log "temporary access timer -> off ($(mode))"
	else
		uci_set state grant_minutes "$1"
		uci_set state grant_deadline $(( $(date +%s) + $1 * 60 ))
		uci_set state ssh on
		uci_set state panel on
		uci set "agent-switch.state.master_cut_ssh=0"
		uci set "agent-switch.state.master_prev_ssh="
		uci set "agent-switch.state.master_cut_panel=0"
		uci set "agent-switch.state.master_prev_panel="
		uci commit agent-switch
		sync_master
		if is_test; then
			ssh_apply on || log "WARNING: grant ssh apply failed (test profile)"
			panel_apply on || log "WARNING: grant panel apply failed (test profile)"
			uci_set state restore_deadline 0
			log "temporary access granted ${1}m (test profile, real)"
		else
			log "temporary access granted ${1}m (dry-run)"
		fi
	fi
	echo "result=ok"
	echo "mode=$(mode)"
	echo "grant_remaining=$(grant_remaining)"
}

# ---------- phase 3: per-agent profiles (wizard, real, scoped) ----------
# One profile = UCI `config agent '<slug>'` + system/LuCI user
# `agent-<slug>` + optional SSH key line comment `agent-<slug>` +
# manifest /etc/agent-switch/profiles/<slug>.manifest. Section type
# is 'agent' (not 'profile') so it can never collide with the
# existing settings/state/profile sections. Actions are real in any
# global mode and touch only that profile's own items. A manual cut
# stays cut; only a grant expiry cuts automatically (tick).

valid_slug() { # ^[a-z0-9][a-z0-9-]{1,23}$  (2-24 chars)
	local s="$1" n=${#1}
	[ "$n" -ge 2 ] && [ "$n" -le 24 ] || return 1
	case "$s" in [a-z0-9]*) ;; *) return 1 ;; esac
	case "$s" in *[!a-z0-9-]*) return 1 ;; esac
	return 0
}
# Reserved slugs: owner-protection defaults. muse/hatch/muse-switch
# (and root/admin/agenttest plus this app's own UCI section names)
# can never become agent profiles, so a profile can never shadow,
# cut or delete the owner's own access. These are configurable
# defaults in spirit — an owner with different names would edit
# this list — but they are intentionally NOT runtime-configurable
# via UCI/settings, so no panel action can weaken them.
reserved_slug() {
	case "$1" in
		muse|hatch|muse-switch|root|agenttest|admin|agent-switch|settings|state|profile)
			return 0 ;;
		*) return 1 ;;
	esac
}
valid_level() {
	case "$1" in readonly|limited|full) return 0 ;; *) return 1 ;; esac
}
# LuCI ACL groups per level. IMPORTANT (verified on OpenWrt
# 25.12): there are no "luci-mod-status/-network/-system" groups;
# acl.d defines subgroups, and several system subgroups are
# root-equivalent (luci-mod-system-ssh writes authorized_keys,
# -cron writes root crontab, -init writes rc.local, -flash flashes
# firmware, -config can set passwords, luci-app-firewall writes
# /etc/firewall.user). Levels therefore use ONLY the subgroups
# below; never add system/app subgroups beyond these.
#   readonly: status views only, no write list at all.
#   limited:  read-only + diagnostics. DHCP/DNS are READ groups
#             only (view leases/config); there is NO dhcp/dns/
#             network/firewall UCI write at this level. The only
#             write group is luci-base (session/UI basics).
#   full:     + DHCP/DNS write and network-config (interfaces/
#             wireless/firewall UCI, ifup/ifdown/wifi). This is
#             effectively root-equivalent for network purposes:
#             it can disrupt the network or open ports (documented
#             as such in the UI/docs). It still cannot reach this
#             panel, SSH keys, cron, packages, flashing or the
#             root password directly.
level_read() {
	case "$1" in
		readonly) echo "luci-base luci-base-network-status luci-mod-status-index luci-mod-status-realtime luci-mod-status-logs luci-mod-status-routes luci-mod-status-index-dhcp luci-mod-status-index-storage luci-mod-status-index-ports luci-mod-status-index-wifi" ;;
		limited)  echo "luci-base luci-base-network-status luci-mod-status-index luci-mod-status-realtime luci-mod-status-logs luci-mod-status-routes luci-mod-status-index-dhcp luci-mod-status-index-storage luci-mod-status-index-ports luci-mod-status-index-wifi luci-mod-network-dns luci-mod-network-dhcp luci-mod-network-diagnostics" ;;
		full)     echo "luci-base luci-base-network-status luci-mod-status-index luci-mod-status-realtime luci-mod-status-logs luci-mod-status-routes luci-mod-status-index-dhcp luci-mod-status-index-storage luci-mod-status-index-ports luci-mod-status-index-wifi luci-mod-network-dns luci-mod-network-dhcp luci-mod-network-diagnostics luci-mod-network-config" ;;
	esac
}
level_write() {
	case "$1" in
		readonly) echo "" ;;
		# limited: NO dhcp/dns/network/firewall UCI write.
		limited)  echo "luci-base" ;;
		full)     echo "luci-base luci-mod-network-dns luci-mod-network-dhcp luci-mod-network-config" ;;
	esac
}
in_list() { # needle "a b c"
	case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}
acl_group_allowed() {
	case "$1" in
		luci-base|luci-base-network-status|luci-mod-status-index|\
		luci-mod-status-realtime|luci-mod-status-logs|\
		luci-mod-status-routes|luci-mod-status-index-dhcp|\
		luci-mod-status-index-storage|luci-mod-status-index-ports|\
		luci-mod-status-index-wifi|luci-mod-network-dns|\
		luci-mod-network-dhcp|luci-mod-network-diagnostics|\
		luci-mod-network-config)
			return 0 ;;
		*) return 1 ;;
	esac
}

agent_slugs() {
	uci show agent-switch 2>/dev/null |
		sed -n "s/^agent-switch\.\([a-z0-9][a-z0-9-]*\)=agent$/\1/p"
}
all_agent_sections() {
	uci show agent-switch 2>/dev/null |
		sed -n "s/^agent-switch\.\([^.=]*\)=agent$/\1/p"
}
# M9 recovery: a hand-edited section whose name is not a valid
# slug may still be cut/deleted when the raw name is strictly
# safe to derive agent-<raw> from: short, [A-Za-z0-9_-] only —
# no slash, dot, or shell/UCI metacharacters, never "." or "..".
safe_raw_slug() { # raw
	local n=${#1}
	[ "$n" -ge 1 ] && [ "$n" -le 32 ] || return 1
	case "$1" in *[!A-Za-z0-9_-]*) return 1 ;; esac
	case "$1" in -*|*--) return 1 ;; esac
	return 0
}
# Recovery-operable invalid-slug section: type agent, and its
# recorded username/key_comment are either absent or exactly the
# derived agent-<raw> names (a section pointing at root/muse/
# hatch or any other name is refused, never acted on).
raw_profile_recovery_ok() { # raw
	safe_raw_slug "$1" || return 1
	[ "$(uci -q get "agent-switch.$1")" = "agent" ] || return 1
	case "$(uci_get "$1" username)" in ''|"agent-$1") ;; *) return 1 ;; esac
	case "$(uci_get "$1" key_comment)" in ''|"agent-$1") ;; *) return 1 ;; esac
	return 0
}
manifest_status() { # slug
	[ -f "$(p_manifest "$1")" ] || return 0
	sed -n 's/^status=//p' "$(p_manifest "$1")" | head -1
}
any_grant_active() {
	local now dl slug
	now=$(date +%s)
	dl=$(uci_get state grant_deadline)
	case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
	[ "$dl" -gt "$now" ] && return 0
	for slug in $(all_agent_sections); do
		dl=$(uci_get "$slug" grant_deadline)
		case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
		[ "$dl" -gt "$now" ] && return 0
	done
	return 1
}
normalize_list() { # "a b c" -> sorted space list
	printf '%s\n' $1 | sort | tr '\n' ' ' | sed 's/ *$//'
}
# H1: reconcile every valid profile's rpcd login read/write lists
# to its level lists. A hand-edited or stale login (e.g. extra
# ACL groups added outside the panel) is rewritten to exactly
# the level's groups and its sessions destroyed, so the level is
# the ceiling again. Profiles whose panel is cut (no login) are
# never resurrected. Runs on tick/boot and via `reconcile`.
reconcile_profile_logins() {
	local slug level idx cur_read cur_write want_read want_write user g
	for slug in $(agent_slugs); do
		valid_slug "$slug" || continue
		profile_operable "$slug" || continue
		level=$(uci_get "$slug" level)
		valid_level "$level" || continue
		user=$(p_user "$slug")
		idx=$(login_idx_for "$user")
		[ -n "$idx" ] || continue
		cur_read=$(uci -q get "rpcd.@login[$idx].read")
		cur_write=$(uci -q get "rpcd.@login[$idx].write")
		want_read=$(level_read "$level")
		want_write=$(level_write "$level")
		if [ "$(normalize_list "$cur_read")" = "$(normalize_list "$want_read")" ] &&
		   [ "$(normalize_list "$cur_write")" = "$(normalize_list "$want_write")" ]; then
			continue
		fi
		uci -q delete "rpcd.@login[$idx].read"
		uci -q delete "rpcd.@login[$idx].write"
		for g in $want_read; do
			uci add_list "rpcd.@login[$idx].read=$g" || break
		done
		for g in $want_write; do
			uci add_list "rpcd.@login[$idx].write=$g" || break
		done
		if uci commit rpcd; then
			log "profile $slug login ACL reconciled to level $level (was read=[$cur_read] write=[$cur_write]); sessions destroyed"
			queue_rpcd_user "$user"
		else
			log "WARNING: profile $slug login ACL reconcile failed to commit"
		fi
	done
}
p_manifest() { echo "$PROFILES_DIR/$1.manifest"; }
p_aside() { echo "$PROFILES_DIR/$1.key.aside"; }
p_login_backup() { echo "$PROFILES_DIR/$1.login.backup"; }
p_user() { echo "agent-$1"; }
p_comment() { echo "agent-$1"; }

# Refuse profile ops without both the UCI section and the manifest,
# so a stray section or file alone can never be acted on.
# profile_operable is the quiet check (no stdout) for batch paths
# (master/tick); require_agent_profile adds the CLI error lines.
profile_operable() { # slug
	valid_slug "$1" || return 1
	[ "$(uci -q get "agent-switch.$1")" = "agent" ] || return 1
	# Normal path: manifest present and created. Recovery path: if
	# the manifest was lost (e.g. sysupgrade without /etc/agent-switch
	# in the backup), still allow cut/delete when the UCI section
	# names exactly the derived user/comment for this slug — the
	# owner must never be unable to revoke a profile. Names are
	# always derived from the slug, never taken from the manifest.
	# status=creating (interrupted create) is operable for
	# cut/delete/reconcile so partial state can always be
	# revoked; granting paths refuse it separately.
	if [ -f "$(p_manifest "$1")" ] &&
	   grep -qE '^status=(created|creating)$' "$(p_manifest "$1")" 2>/dev/null; then
		return 0
	fi
	if [ "$(uci_get "$1" username)" = "$(p_user "$1")" ] &&
	   [ "$(uci_get "$1" key_comment)" = "$(p_comment "$1")" ]; then
		return 0
	fi
	return 1
}
require_agent_profile() { # slug
	valid_slug "$1" || { echo "error=bad-slug"; return 1; }
	if profile_operable "$1"; then
		if [ ! -f "$(p_manifest "$1")" ]; then
			log "profile $1 manifest missing; operating on derived names (recovery)"
		fi
		return 0
	fi
	echo "error=profile-not-found"
	return 1
}
manifest_key_body() { # slug
	[ -f "$(p_manifest "$1")" ] || return 0
	sed -n 's/^key_body=//p' "$(p_manifest "$1")" | head -1
}
login_idx_for() { # username
	uci show rpcd 2>/dev/null |
		sed -n "s/^rpcd\.@login\[\([0-9]*\)\]\.username='$1'/\1/p" | head -1
}
key_line_present() { # comment
	[ -f "$AK" ] && grep -q " $1\$" "$AK"
}
p_ssh_actual() { # slug
	# The profile's OWN line is body AND comment together: a
	# foreign key copying the comment, or the owner's line
	# carrying the same body under the owner's comment, must
	# not read as this profile being "on".
	local kb
	kb=$(manifest_key_body "$1")
	if [ -n "$kb" ]; then
		if key_body_comment_present "$kb" "$(p_comment "$1")"; then echo on; else echo off; fi
	elif key_line_present "$(p_comment "$1")"; then echo on; else echo off; fi
}
p_panel_actual() { # slug
	if [ -n "$(login_idx_for "$(p_user "$1")")" ]; then echo on; else echo off; fi
}
p_grant_remaining() { # slug
	local dl now
	dl=$(uci_get "$1" grant_deadline)
	now=$(date +%s)
	case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
	if [ "$dl" -gt "$now" ]; then echo $((dl - now)); else echo 0; fi
}
remove_key_line() { # comment — lines ending in that comment (fallback, no manifest body known)
	# Returns 0 if a line was removed, 2 if none present, 1 on error.
	[ -f "$AK" ] || return 2
	key_line_present "$1" || return 2
	filter_file_out "$AK" "$1" suffix || return 1
	chmod 600 "$AK" 2>/dev/null
	key_line_present "$1" && return 1
	return 0
}
remove_key_body() { # body comment — ONLY the line carrying BOTH
	# Body alone is never enough: the same key body may exist on
	# the owner's own line under the owner's comment, and that
	# line must never be removed by a profile operation.
	# Returns 0 if removed, 2 if the own line is absent, 1 on error.
	local line
	[ -f "$AK" ] || return 2
	line=$(awk -v b="$1" -v c="$2" '
		$NF == c { for (i = 1; i <= NF; i++) if ($i == b) { print; exit } }' "$AK")
	[ -n "$line" ] || return 2
	filter_file_out "$AK" "$line" exact || return 1
	chmod 600 "$AK" 2>/dev/null
	key_body_comment_present "$1" "$2" && return 1
	return 0
}
remove_user_entries() { # username — passwd/shadow/group only
	local f line rc=0
	for f in /etc/passwd /etc/shadow /etc/group; do
		line=$(grep "^$1:" "$f" 2>/dev/null | head -1)
		if [ -n "$line" ]; then
			filter_file_out "$f" "$line" exact || rc=1
		fi
	done
	return $rc
}
remove_login() { # username — every rpcd login with that exact name
	local idx removed=0
	while :; do
		idx=$(login_idx_for "$1")
		[ -n "$idx" ] || break
		uci delete "rpcd.@login[$idx]" || return 1
		removed=1
	done
	if [ "$removed" = "1" ]; then
		uci commit rpcd || return 1
	fi
	[ -z "$(login_idx_for "$1")" ]
}
create_login() { # username level [password]
	local user="$1" level="$2" pw="${3:-\$p\$$1}" g
	uci add rpcd login >/dev/null || return 1
	uci set "rpcd.@login[-1].username=$user" || return 1
	uci set "rpcd.@login[-1].password=$pw" || return 1
	for g in $(level_read "$level"); do
		uci add_list "rpcd.@login[-1].read=$g" || return 1
	done
	for g in $(level_write "$level"); do
		uci add_list "rpcd.@login[-1].write=$g" || return 1
	done
	uci commit rpcd || return 1
	[ -n "$(login_idx_for "$user")" ]
}

profiles() {
	local slugs count slug
	slugs=$(agent_slugs)
	count=0
	for slug in $slugs; do count=$((count + 1)); done
	echo "count=$count"
	echo "profiles_list=$(echo $slugs)"
	for slug in $slugs; do
		echo "profile_${slug}_level=$(uci_get "$slug" level)"
		echo "profile_${slug}_status=$(manifest_status "$slug")"
		echo "profile_${slug}_username=$(uci_get "$slug" username)"
		echo "profile_${slug}_ssh_actual=$(p_ssh_actual "$slug")"
		echo "profile_${slug}_panel_actual=$(p_panel_actual "$slug")"
		echo "profile_${slug}_ssh_desired=$(uci_get "$slug" ssh_desired)"
		echo "profile_${slug}_panel_desired=$(uci_get "$slug" panel_desired)"
		echo "profile_${slug}_has_key=$(uci_get "$slug" has_key)"
		echo "profile_${slug}_grant_remaining=$(p_grant_remaining "$slug")"
		echo "profile_${slug}_master_cut_ssh=$(uci_get "$slug" master_cut_ssh)"
		echo "profile_${slug}_master_cut_panel=$(uci_get "$slug" master_cut_panel)"
		echo "profile_${slug}_created_at=$(uci_get "$slug" created_at)"
	done
}

# Rollback state for profile_create (best effort, reverse order).
RB_SLUG="" RB_USER=0 RB_LOGIN=0 RB_KEY=0 RB_UCI=0 RB_MANIFEST=0 RB_KEY_BODY=""
p_rollback() {
	local user comment
	user=$(p_user "$RB_SLUG")
	comment=$(p_comment "$RB_SLUG")
	[ "$RB_MANIFEST" = "1" ] && rm -f "$(p_manifest "$RB_SLUG")"
	rm -f "$(p_aside "$RB_SLUG")" "$(p_login_backup "$RB_SLUG")"
	if [ "$RB_UCI" = "1" ]; then
		uci -q delete "agent-switch.$RB_SLUG"
		uci commit agent-switch 2>/dev/null
	fi
	if [ "$RB_KEY" = "1" ]; then
		# Body+comment together: never the owner's line.
		if [ -n "$RB_KEY_BODY" ]; then
			remove_key_body "$RB_KEY_BODY" "$comment" && queue_ssh_close
		else
			remove_key_line "$comment" && queue_ssh_close
		fi
	fi
	if [ "$RB_LOGIN" = "1" ]; then
		remove_login "$user"
		rpcd_apply_user "$user"
	fi
	[ "$RB_USER" = "1" ] && remove_user_entries "$user"
	log "profile $RB_SLUG creation failed; partial state rolled back"
}

profile_create() { # slug level pubkey|- [minutes]
	local slug="$1" level="$2" pubkey="$3" minutes="${4:-0}"
	local user comment has_key=0 key_type="" key_body="" key_comment_in=""
	local uid stamp backup="none" created_at muse_before hatch_before count s
	local grant_deadline=0 master_off=0

	# --- validation first: no writes before every check passes ---
	valid_slug "$slug" || { echo "error=bad-slug"; return 1; }
	reserved_slug "$slug" && { echo "error=reserved-slug"; return 1; }
	valid_level "$level" || { echo "error=bad-level"; return 1; }
	user=$(p_user "$slug")
	comment=$(p_comment "$slug")
	case "$minutes" in
		0|1|30|60|120|480) ;;
		*) echo "error=bad-value"; return 1 ;;
	esac
	if [ "$pubkey" != "-" ] && [ -n "$pubkey" ]; then
		# Inline single-line public key, validated field by field.
		# (No temp file: a predictable /tmp path would be a symlink
		# attack surface for a root-running rpcd backend.)
		case "$pubkey" in
			*[!A-Za-z0-9+/=_.@\ -]*) echo "error=bad-pubkey"; return 1 ;;
		esac
		set -- $pubkey
		if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
			echo "error=bad-pubkey"; return 1
		fi
		key_type="$1"; key_body="$2"; key_comment_in="${3:-}"
		case "$key_type" in
			ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ;;
			*) echo "error=bad-pubkey"; return 1 ;;
		esac
		case "$key_body" in
			''|*[!A-Za-z0-9+/=]*) echo "error=bad-pubkey"; return 1 ;;
		esac
		[ "${#key_body}" -ge 40 ] && [ "${#key_body}" -le 2000 ] ||
			{ echo "error=bad-pubkey"; return 1; }
		has_key=1
	fi
	count=0
	for s in $(agent_slugs); do count=$((count + 1)); done
	[ "$count" -lt "$MAX_PROFILES" ] || { echo "error=too-many-profiles"; return 1; }
	# Refuse duplicates of every kind before creating anything.
	if [ -n "$(uci -q get "agent-switch.$slug")" ] ||
	   [ -f "$(p_manifest "$slug")" ] ||
	   grep -q "^$user:" /etc/passwd 2>/dev/null ||
	   grep -q "^$user:" /etc/group 2>/dev/null ||
	   grep -q "^$user:" /etc/shadow 2>/dev/null ||
	   [ -n "$(login_idx_for "$user")" ] ||
	   key_line_present "$comment"; then
		echo "error=profile-exists"; return 1
	fi
	# A key body already present under ANY comment (owner's line
	# included) is refused: sharing a body would make the two
	# lines indistinguishable to SSH and to cut operations.
	if [ "$has_key" = "1" ] && key_body_present "$key_body"; then
		echo "error=duplicate-key"; return 1
	fi

	muse_before=absent
	[ -n "$(login_idx_for muse)" ] && muse_before=present
	hatch_before=absent
	key_line_present hatch && hatch_before=present

	RB_SLUG="$slug" RB_USER=0 RB_LOGIN=0 RB_KEY=0 RB_UCI=0 RB_MANIFEST=0 RB_KEY_BODY="$key_body"
	stamp=$(date +%Y%m%d-%H%M%S)
	created_at=$(date +%s)
	mkdir -p "$PROFILES_DIR" 2>/dev/null || { echo "error=create-failed"; return 1; }
	chmod 700 "$BASE" "$PROFILES_DIR" 2>/dev/null

	# M5: decide the master-cut state BEFORE granting anything
	# (the lock makes it stable for the whole create). Created
	# while master is off: prev/cut recorded up front, and the
	# login/key are never granted at all (key goes to the aside,
	# no rpcd login is created) — creating a profile can never
	# bypass or momentarily pierce a master cut.
	[ "$(uci_get state master)" = "off" ] && master_off=1
	[ "$minutes" != "0" ] && grant_deadline=$((created_at + minutes * 60))

	# H2: record UCI + manifest (status=creating) BEFORE the
	# system user, login or key exist, so an interrupted create
	# leaves a known, cuttable/deletable profile instead of
	# orphan access. Flipped to status=created at the end;
	# rollback removes both records.
	RB_UCI=1
	uci set "agent-switch.$slug=agent" &&
	uci set "agent-switch.$slug.level=$level" &&
	uci set "agent-switch.$slug.username=$user" &&
	uci set "agent-switch.$slug.key_comment=$comment" &&
	uci set "agent-switch.$slug.grant_deadline=$grant_deadline" &&
	uci set "agent-switch.$slug.created_at=$created_at" &&
	uci set "agent-switch.$slug.has_key=$has_key" || {
		p_rollback; echo "error=create-failed"; return 1; }
	if [ "$master_off" = "1" ]; then
		uci set "agent-switch.$slug.ssh_desired=off"
		uci set "agent-switch.$slug.panel_desired=off"
		uci set "agent-switch.$slug.master_prev_ssh=$([ "$has_key" = "1" ] && echo on || echo off)"
		uci set "agent-switch.$slug.master_cut_ssh=1"
		uci set "agent-switch.$slug.master_prev_panel=on"
		uci set "agent-switch.$slug.master_cut_panel=1"
	else
		uci set "agent-switch.$slug.ssh_desired=$([ "$has_key" = "1" ] && echo on || echo off)"
		uci set "agent-switch.$slug.panel_desired=on"
		uci set "agent-switch.$slug.master_cut_ssh=0"
		uci set "agent-switch.$slug.master_cut_panel=0"
	fi
	uci commit agent-switch ||
		{ p_rollback; echo "error=create-failed"; return 1; }
	RB_MANIFEST=1
	{
		echo "status=creating"
		echo "slug=$slug"
		echo "username=$user"
		echo "level=$level"
		echo "rpcd_login=$user"
		echo "key_comment=$comment"
		echo "has_key=$has_key"
		echo "key_type=$key_type"
		echo "key_body=$key_body"
		echo "created_at=$created_at"
		echo "muse_login_before=$muse_before"
		echo "hatch_key_before=$hatch_before"
	} > "$(p_manifest "$slug")" && chmod 600 "$(p_manifest "$slug")" ||
		{ p_rollback; echo "error=create-failed"; return 1; }

	# Backup authorized_keys before appending any key line
	# (only when a line will actually be appended).
	if [ "$has_key" = "1" ] && [ "$master_off" = "0" ]; then
		backup="$BASE/authorized_keys-backup-$slug-$stamp"
		if [ -f "$AK" ]; then
			cp -a "$AK" "$backup" 2>/dev/null && chmod 600 "$backup" ||
				{ echo "error=create-failed"; return 1; }
		else
			backup="$backup.absent"
			: > "$backup" && chmod 600 "$backup" ||
				{ echo "error=create-failed"; return 1; }
			mkdir -p /etc/dropbear 2>/dev/null
			: > "$AK" && chmod 600 "$AK" ||
				{ echo "error=create-failed"; return 1; }
		fi
	fi

	# System user: shell /bin/false, locked password, free uid>=1001.
	uid=1001
	while grep -q ":x:$uid:" /etc/passwd 2>/dev/null ||
	      grep -q ":x:$uid:" /etc/group 2>/dev/null; do
		uid=$((uid + 1))
	done
	RB_USER=1
	echo "$user:x:$uid:$uid:Agent Switch $slug:/nonexistent:/bin/false" >> /etc/passwd &&
	echo "$user:!::0:99999:7:::" >> /etc/shadow &&
	echo "$user:x:$uid:" >> /etc/group &&
	grep -q "^$user:" /etc/passwd ||
		{ p_rollback; echo "error=create-failed"; return 1; }

	# rpcd/LuCI login; password $p$<user> means the system password,
	# which stays locked until the owner sets one (passwd agent-<slug>).
	# The root password is never given to an agent.
	if [ "$master_off" = "0" ]; then
		RB_LOGIN=1
		create_login "$user" "$level" ||
			{ p_rollback; echo "error=create-failed"; return 1; }
	fi

	if [ "$has_key" = "1" ]; then
		RB_KEY=1
		if [ "$master_off" = "1" ]; then
			# Cut from birth: key line lives only in the
			# aside until master on restores it.
			printf '%s %s %s\n' "$key_type" "$key_body" "$comment" \
				> "$(p_aside "$slug")" &&
			chmod 600 "$(p_aside "$slug")" ||
				{ p_rollback; echo "error=create-failed"; return 1; }
		else
			echo "$key_type $key_body $comment" >> "$AK" &&
			chmod 600 "$AK" && key_body_comment_present "$key_body" "$comment" ||
				{ p_rollback; echo "error=create-failed"; return 1; }
		fi
	fi

	# M5: verify the cut actually holds before finishing; if
	# either path is still on, try cutting once, and if it is
	# STILL on, roll the whole create back and error — never
	# report success with access live under a master cut.
	if [ "$master_off" = "1" ]; then
		if [ "$(p_ssh_actual "$slug")" = "on" ] ||
		   [ "$(p_panel_actual "$slug")" = "on" ]; then
			p_ssh_apply "$slug" off
			p_panel_apply "$slug" off
		fi
		if [ "$(p_ssh_actual "$slug")" = "on" ] ||
		   [ "$(p_panel_actual "$slug")" = "on" ]; then
			log "WARNING: profile $slug created while master off but still on; rolling back"
			p_rollback
			echo "error=create-failed"; return 1
		fi
	fi

	# Flip the manifest to status=created (full record).
	{
		echo "status=created"
		echo "slug=$slug"
		echo "username=$user"
		echo "uid=$uid"
		echo "gid=$uid"
		echo "shell=/bin/false"
		echo "level=$level"
		echo "rpcd_login=$user"
		echo "rpcd_read=$(level_read "$level")"
		echo "rpcd_write=$(level_write "$level")"
		echo "key_comment=$comment"
		echo "has_key=$has_key"
		echo "key_type=$key_type"
		echo "key_body=$key_body"
		echo "authorized_keys=$AK"
		echo "authorized_keys_backup=$backup"
		echo "created_at=$created_at"
		echo "muse_login_before=$muse_before"
		echo "hatch_key_before=$hatch_before"
	} > "$(p_manifest "$slug")" && chmod 600 "$(p_manifest "$slug")" ||
		{ p_rollback; echo "error=create-failed"; return 1; }

	# rpcd reload/session handling only after the cut (if any)
	# is verified above.
	rpcd_apply_user "$user"
	log "profile $slug created level=$level username=$user has_key=$has_key grant_minutes=$minutes (real)"
	[ "$master_off" = "1" ] &&
		log "profile $slug created while master off; starts cut (prev recorded, never granted)"
	echo "result=ok"
	echo "slug=$slug"
	echo "username=$user"
	echo "level=$level"
	echo "has_key=$has_key"
	echo "ssh_actual=$(p_ssh_actual "$slug")"
	echo "panel_actual=$(p_panel_actual "$slug")"
}

p_ssh_apply() { # slug on|off — only the agent-<slug> key line
	local slug="$1" comment aside kb line rc
	comment=$(p_comment "$slug")
	aside=$(p_aside "$slug")
	kb=$(manifest_key_body "$slug")
	if [ "$2" = "off" ]; then
		if [ -n "$kb" ]; then
			# Own line = body AND comment. Same body under the
			# owner's comment is the owner's line: untouched,
			# and no sessions are kicked for a no-op cut.
			key_body_comment_present "$kb" "$comment" || return 0
			line=$(awk -v b="$kb" -v c="$comment" '
				$NF == c { for (i = 1; i <= NF; i++) if ($i == b) { print; exit } }' "$AK")
			[ -n "$line" ] || return 1
			mkdir -p "$PROFILES_DIR" 2>/dev/null
			printf '%s\n' "$line" > "$aside" || return 1
			chmod 600 "$aside"
			remove_key_body "$kb" "$comment"
			rc=$?
			[ "$rc" = "0" ] || return 1
			queue_ssh_close
			return 0
		fi
		# Recovery (no manifest body): comment-scoped fallback.
		if key_line_present "$comment"; then
			mkdir -p "$PROFILES_DIR" 2>/dev/null
			grep " $comment\$" "$AK" | head -1 > "$aside" || return 1
			chmod 600 "$aside"
			remove_key_line "$comment"
			rc=$?
			[ "$rc" = "0" ] || return 1
			queue_ssh_close
		fi
		return 0
	else
		local aside_line
		if [ -n "$kb" ]; then
			key_body_comment_present "$kb" "$comment" && return 0
			# Only the profile's own validated line (body AND
			# comment) is restored, never the whole aside file.
			aside_line=$(validated_aside_line "$aside" "$comment" "$kb") ||
				return 1
		else
			key_line_present "$comment" && return 0
			aside_line=$(validated_aside_line "$aside" "$comment") ||
				return 1
		fi
		printf '%s\n' "$aside_line" >> "$AK" || return 1
		chmod 600 "$AK"
		[ "$(p_ssh_actual "$slug")" = "on" ]
	fi
}

p_panel_backup() { # slug — save login before deleting it
	local slug="$1" user idx backup
	user=$(p_user "$slug")
	idx=$(login_idx_for "$user")
	[ -n "$idx" ] || return 0
	backup=$(p_login_backup "$slug")
	{
		echo "username=$(uci -q get "rpcd.@login[$idx].username")"
		echo "password=$(uci -q get "rpcd.@login[$idx].password")"
		echo "read=$(uci -q get "rpcd.@login[$idx].read")"
		echo "write=$(uci -q get "rpcd.@login[$idx].write")"
	} > "$backup" || return 1
	chmod 600 "$backup"
}

p_panel_apply() { # slug on|off — only the agent-<slug> rpcd login
	local slug="$1" user backup pw g level read_groups write_groups n_read n_write
	user=$(p_user "$slug")
	backup=$(p_login_backup "$slug")
	if [ "$2" = "off" ]; then
		if [ -n "$(login_idx_for "$user")" ]; then
			p_panel_backup "$slug" || return 1
			remove_login "$user" || return 1
			queue_rpcd_user "$user"
		fi
		[ -z "$(login_idx_for "$user")" ]
		return
	fi
	[ -n "$(login_idx_for "$user")" ] && return 0
	level=$(uci_get "$slug" level)
	valid_level "$level" || level=readonly
	if [ -f "$backup" ]; then
		# Restore the backup, filtered to THIS profile's own
		# level lists only: a stale/hand-edited backup can never
		# grant more than the level allows (e.g. an old limited
		# backup's dhcp/dns write groups are dropped). If
		# filtering leaves a list empty, fall back to the
		# level's own list.
		read_groups=$(level_read "$level")
		write_groups=$(level_write "$level")
		pw=$(sed -n 's/^password=//p' "$backup" | head -1)
		uci add rpcd login >/dev/null || return 1
		uci set "rpcd.@login[-1].username=$user" || return 1
		uci set "rpcd.@login[-1].password=${pw:-\$p\$$user}" || return 1
		n_read=0
		for g in $(sed -n 's/^read=//p' "$backup" | head -1); do
			if acl_group_allowed "$g" && in_list "$g" "$read_groups"; then
				uci add_list "rpcd.@login[-1].read=$g" && n_read=$((n_read + 1))
			fi
		done
		if [ "$n_read" = "0" ]; then
			for g in $read_groups; do
				uci add_list "rpcd.@login[-1].read=$g"
			done
		fi
		n_write=0
		for g in $(sed -n 's/^write=//p' "$backup" | head -1); do
			if acl_group_allowed "$g" && in_list "$g" "$write_groups"; then
				uci add_list "rpcd.@login[-1].write=$g" && n_write=$((n_write + 1))
			fi
		done
		if [ "$n_write" = "0" ] && [ -n "$write_groups" ]; then
			for g in $write_groups; do
				uci add_list "rpcd.@login[-1].write=$g"
			done
		fi
		uci commit rpcd || return 1
	else
		create_login "$user" "$level" || return 1
	fi
	queue_rpcd_user "$user"
	[ -n "$(login_idx_for "$user")" ]
}

profile_set() { # slug ssh|panel on|off — manual cut stays cut
	local slug="$1" path="$2" state="$3"
	case "$path" in ssh|panel) ;; *) echo "error=unknown-path"; return 1 ;; esac
	case "$state" in on|off) ;; *) echo "error=bad-value"; return 1 ;; esac
	if valid_slug "$slug"; then
		require_agent_profile "$slug" || return 1
		# Incomplete create: cut is allowed, granting is not.
		if [ "$state" = "on" ] &&
		   [ "$(manifest_status "$slug")" = "creating" ]; then
			echo "error=profile-creating"; return 1
		fi
	elif [ "$state" = "off" ] && raw_profile_recovery_ok "$slug"; then
		# M9 recovery cut for an invalid-slug section (derived
		# names only); turning one ON is never allowed.
		log "profile $slug invalid slug; recovery cut $path (derived names)"
	else
		echo "error=bad-slug"; return 1
	fi
	# Manual owner action supersedes any recorded master-cut prev
	# for this path, so a later master on cannot undo it.
	if [ "$path" = "ssh" ]; then
		if [ "$state" = "on" ] && ! p_ssh_apply "$slug" on; then
			echo "error=no-key"; return 1
		fi
		if [ "$state" = "off" ] && ! p_ssh_apply "$slug" off; then
			uci_set "$slug" ssh_desired off
			echo "error=apply-failed"; return 1
		fi
		uci set "agent-switch.$slug.ssh_desired=$state"
		uci set "agent-switch.$slug.master_cut_ssh=0"
		uci set "agent-switch.$slug.master_prev_ssh="
		uci commit agent-switch
	else
		p_panel_apply "$slug" "$state" ||
			{ echo "error=apply-failed"; return 1; }
		uci set "agent-switch.$slug.panel_desired=$state"
		uci set "agent-switch.$slug.master_cut_panel=0"
		uci set "agent-switch.$slug.master_prev_panel="
		uci commit agent-switch
	fi
	log "profile $slug $path -> $state (real, manual)"
	echo "result=ok"
	echo "slug=$slug"
	echo "ssh_actual=$(p_ssh_actual "$slug")"
	echo "panel_actual=$(p_panel_actual "$slug")"
}

profile_grant() { # slug minutes: 0 = cancel timer only
	local slug="$1" minutes="$2" ssh_note=""
	valid_slug "$slug" || { echo "error=bad-slug"; return 1; }
	case "$minutes" in
		0|1|30|60|120|480) ;;
		*) echo "error=bad-value"; return 1 ;;
	esac
	require_agent_profile "$slug" || return 1
	if [ "$minutes" != "0" ] &&
	   [ "$(manifest_status "$slug")" = "creating" ]; then
		echo "error=profile-creating"; return 1
	fi
	if [ "$minutes" = "0" ]; then
		uci_set "$slug" grant_deadline 0
		log "profile $slug temporary access timer -> off (access unchanged)"
	else
		uci_set "$slug" grant_deadline $(( $(date +%s) + minutes * 60 ))
		# SSH only if the profile actually has a key: a keyless
		# profile must never get ssh_desired=on (it would claim
		# access that cannot exist, and master restore would
		# chase it). Panel is still granted; ssh_note surfaces it.
		if [ "$(uci_get "$slug" has_key)" = "1" ]; then
			if p_ssh_apply "$slug" on; then
				uci_set "$slug" ssh_desired on
			else
				uci_set "$slug" ssh_desired off
				ssh_note="ssh_error=no-key"
				log "WARNING: profile $slug grant: has_key=1 but key line/aside missing; ssh stays off"
			fi
		else
			uci_set "$slug" ssh_desired off
			ssh_note="ssh_skipped=no-key"
		fi
		if p_panel_apply "$slug" on; then
			uci_set "$slug" panel_desired on
		else
			uci_set "$slug" panel_desired off
			log "WARNING: profile $slug grant: panel apply failed"
		fi
		# Manual grant supersedes recorded master-cut prev.
		uci set "agent-switch.$slug.master_cut_ssh=0"
		uci set "agent-switch.$slug.master_prev_ssh="
		uci set "agent-switch.$slug.master_cut_panel=0"
		uci set "agent-switch.$slug.master_prev_panel="
		uci commit agent-switch
		log "profile $slug temporary access granted ${minutes}m (real)${ssh_note:+ $ssh_note}"
	fi
	echo "result=ok"
	echo "slug=$slug"
	[ -n "$ssh_note" ] && echo "$ssh_note"
	echo "grant_remaining=$(p_grant_remaining "$slug")"
	echo "ssh_actual=$(p_ssh_actual "$slug")"
	echo "panel_actual=$(p_panel_actual "$slug")"
}

profile_delete() { # slug — remove only manifest/derived items
	local slug="$1" user comment manifest stamp backup rc
	local muse_before hatch_before muse_now hatch_now verified=1 kb key_removed
	if valid_slug "$slug"; then
		require_agent_profile "$slug" || return 1
	elif raw_profile_recovery_ok "$slug"; then
		# M9 recovery delete for an invalid-slug section:
		# derived agent-<raw> names only, strict sanitization
		# in safe_raw_slug/raw_profile_recovery_ok.
		log "profile $slug invalid slug; recovery delete (derived names)"
	else
		echo "error=bad-slug"; return 1
	fi
	user=$(p_user "$slug")
	comment=$(p_comment "$slug")
	manifest=$(p_manifest "$slug")
	# If a manifest exists it must name exactly this profile's own
	# items; anything else is refused rather than guessed at. With
	# no manifest (recovery), derived names were already verified.
	muse_before=unknown; hatch_before=unknown
	if [ -f "$manifest" ]; then
		if [ "$(sed -n 's/^username=//p' "$manifest" | head -1)" != "$user" ] ||
		   [ "$(sed -n 's/^key_comment=//p' "$manifest" | head -1)" != "$comment" ]; then
			echo "error=manifest-mismatch"; return 1
		fi
		muse_before=$(sed -n 's/^muse_login_before=//p' "$manifest" | head -1)
		hatch_before=$(sed -n 's/^hatch_key_before=//p' "$manifest" | head -1)
	fi

	stamp=$(date +%Y%m%d-%H%M%S)
	kb=$(manifest_key_body "$slug")
	key_removed=0
	if [ -f "$AK" ]; then
		backup="$BASE/authorized_keys-backup-$slug-delete-$stamp"
		if ! cp -a "$AK" "$backup" 2>/dev/null || ! chmod 600 "$backup"; then
			# No backup, no removal: fail before touching keys.
			log "WARNING: profile $slug delete aborted; authorized_keys backup failed"
			echo "error=delete-incomplete"
			echo "slug=$slug"
			echo "verified=0"
			return 1
		fi
		if [ -n "$kb" ]; then
			# Body+comment together: an owner's line with the
			# same body is never removed (and then the profile
			# line simply was not present).
			remove_key_body "$kb" "$comment"; rc=$?
		else
			remove_key_line "$comment"; rc=$?
		fi
		case "$rc" in
			0) key_removed=1 ;;
			2) ;;
			*) verified=0 ;;
		esac
	fi
	# Close established sessions only if the key line was
	# actually removed, so a deleted agent cannot keep working
	# through an old login — and a no-op delete kicks nobody.
	[ "$key_removed" = "1" ] && queue_ssh_close
	remove_login "$user" || verified=0
	rpcd_apply_user "$user"
	remove_user_entries "$user" || verified=0

	# Verify BEFORE dropping the records: on any failure the UCI
	# section and manifest are KEPT (profile stays visible and
	# the delete can be retried), never silently half-deleted.
	grep -q "^$user:" /etc/passwd 2>/dev/null && verified=0
	grep -q "^$user:" /etc/group 2>/dev/null && verified=0
	grep -q "^$user:" /etc/shadow 2>/dev/null && verified=0
	[ -n "$(login_idx_for "$user")" ] && verified=0
	if [ -n "$kb" ]; then
		key_body_comment_present "$kb" "$comment" && verified=0
	else
		key_line_present "$comment" && verified=0
	fi
	muse_now=absent
	[ -n "$(login_idx_for muse)" ] && muse_now=present
	hatch_now=absent
	key_line_present hatch && hatch_now=present
	if [ "$verified" = "1" ]; then
		rm -f "$(p_aside "$slug")" "$(p_login_backup "$slug")" ||
			verified=0
	fi
	if [ "$verified" = "1" ]; then
		if uci -q delete "agent-switch.$slug" &&
		   uci commit agent-switch; then
			rm -f "$manifest" || verified=0
		else
			verified=0
		fi
	fi
	log "profile $slug deleted (real); verified=$verified muse_login=$muse_now (before=$muse_before) hatch_key=$hatch_now (before=$hatch_before)"
	if [ "$verified" != "1" ]; then
		log "WARNING: profile $slug delete incomplete; UCI+manifest kept for retry"
		echo "error=delete-incomplete"
		echo "slug=$slug"
		echo "verified=0"
		if [ "$muse_now" = "$muse_before" ]; then echo "muse_untouched=1"; else echo "muse_untouched=0"; fi
		if [ "$hatch_now" = "$hatch_before" ]; then echo "hatch_untouched=1"; else echo "hatch_untouched=0"; fi
		return 1
	fi
	echo "result=ok"
	echo "slug=$slug"
	echo "verified=$verified"
	if [ "$muse_now" = "$muse_before" ]; then echo "muse_untouched=1"; else echo "muse_untouched=0"; fi
	if [ "$hatch_now" = "$hatch_before" ]; then echo "hatch_untouched=1"; else echo "hatch_untouched=0"; fi
}

# Grant expiry per profile: cut ssh+panel for real, stays cut.
# FAIL-CLOSED: grant_deadline is cleared only after the cut is
# verified (key line gone + login gone). Any failure keeps the
# deadline, so the next tick retries; desired state is set off
# immediately either way. Missing manifest uses the recovery path
# (slug-derived names via profile_operable). Session handling is
# aggregated: one flush after the loop, not per profile.
profiles_tick() {
	local slug dl now raw ok
	now=$(date +%s)
	# Hand-edited sections with invalid slugs are never acted on;
	# warn if one carries a grant deadline so it cannot fail open
	# silently.
	for raw in $(all_agent_sections); do
		if ! valid_slug "$raw" && ! raw_profile_recovery_ok "$raw"; then
			dl=$(uci_get "$raw" grant_deadline)
			case "$dl" in ''|0|*[!0-9]*) ;; *)
				log "WARNING: agent section '$raw' has invalid slug; grant expiry cannot be enforced" ;;
			esac
		fi
	done
	DEFER_SESSIONS=1
	for slug in $(all_agent_sections); do
		dl=$(uci_get "$slug" grant_deadline)
		case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
		[ "$dl" != "0" ] && [ "$now" -ge "$dl" ] || continue
		uci set "agent-switch.$slug.ssh_desired=off"
		uci set "agent-switch.$slug.panel_desired=off"
		# Expiry supersedes master-cut prev: master on must not
		# resurrect an expired grant.
		uci set "agent-switch.$slug.master_cut_ssh=0"
		uci set "agent-switch.$slug.master_prev_ssh="
		uci set "agent-switch.$slug.master_cut_panel=0"
		uci set "agent-switch.$slug.master_prev_panel="
		uci commit agent-switch
		if valid_slug "$slug"; then
			if ! profile_operable "$slug"; then
				log "WARNING: profile $slug grant expired but profile not operable (manifest/UCI mismatch); deadline kept, will retry"
				continue
			fi
		elif ! raw_profile_recovery_ok "$slug"; then
			log "WARNING: section $slug grant expired but unsafe/invalid; deadline kept, will retry"
			continue
		fi
		ok=1
		p_ssh_apply "$slug" off || ok=0
		p_panel_apply "$slug" off || ok=0
		[ "$(p_ssh_actual "$slug")" = "off" ] || ok=0
		[ "$(p_panel_actual "$slug")" = "off" ] || ok=0
		if [ "$ok" = "1" ]; then
			uci_set "$slug" grant_deadline 0
			log "profile $slug temporary access expired -> ssh+panel cut (real, stays cut)"
		else
			log "WARNING: profile $slug grant expiry cut failed; deadline kept, will retry next tick"
		fi
	done
	DEFER_SESSIONS=0
	flush_pending_sessions
}

# ---------- tick (cron, every minute) ----------
tick() {
	profiles_tick
	# H1: level is the ACL ceiling — rewrite any drifted login.
	DEFER_SESSIONS=1
	reconcile_profile_logins
	DEFER_SESSIONS=0
	flush_pending_sessions
	now=$(date +%s)
	dl=$(uci_get state grant_deadline)
	case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
	if [ "$dl" != "0" ] && [ "$now" -ge "$dl" ]; then
		uci_set state ssh off
		uci_set state panel off
		# Expiry supersedes master-cut prev for the main paths.
		uci set "agent-switch.state.master_cut_ssh=0"
		uci set "agent-switch.state.master_prev_ssh="
		uci set "agent-switch.state.master_cut_panel=0"
		uci set "agent-switch.state.master_prev_panel="
		uci commit agent-switch
		sync_master
		if is_test && manifest_ok; then
			# Fail-closed like profiles: deadline cleared only
			# after the cut is verified, else retry next tick.
			# An expired grant must STAY cut: never arm any
			# auto-restore here.
			if ssh_apply off && panel_apply off &&
			   [ "$(ssh_actual)" = "off" ] &&
			   [ "$(panel_actual)" = "off" ]; then
				uci_set state grant_minutes 0
				uci_set state grant_deadline 0
				uci_set state restore_deadline 0
				log "temporary access expired -> ssh+panel cut (test profile, real)"
			else
				log "WARNING: temporary access expiry cut failed; deadline kept, will retry next tick"
			fi
		else
			uci_set state grant_minutes 0
			uci_set state grant_deadline 0
			log "temporary access expired (dry-run)"
		fi
	fi
	# No auto-restore: a cut stays cut until the owner turns it on.
	# Clear any legacy restore_deadline left by older versions
	# WITHOUT restoring access.
	rd=$(uci_get state restore_deadline)
	case "$rd" in ''|*[!0-9]*) rd=0 ;; esac
	if [ "$rd" != "0" ]; then
		uci_set state restore_deadline 0
		log "legacy auto-restore deadline cleared; cut stays cut"
	fi
	if [ "$(uci_get settings schedule_enabled)" = "1" ]; then
		st=$(uci_get settings schedule_time)
		cur=$(date +%H:%M)
		today=$(date +%F)
		if [ "$(uci_get settings schedule_last)" != "$today" ] && [ "$cur" = "$st" ]; then
			uci_set settings schedule_last "$today"
			log "daily schedule $st reached ($(mode), simulated)"
		fi
	fi
	# M10 heartbeat: checklist/status warn when a grant is live
	# but ticks have stopped (cron broken = expiry not enforced).
	printf '%s\n' "$(date +%s)" > "$BASE/last-tick.tmp.$$" 2>/dev/null &&
		mv "$BASE/last-tick.tmp.$$" "$BASE/last-tick" 2>/dev/null
	rm -f "$BASE/last-tick.tmp.$$" 2>/dev/null
}

# ---------- boot (dry-run safe) ----------
boot() {
	ap=$(uci_get settings after_power)
	log "boot: after_power=${ap:-restore} mode=$(mode); expiring overdue grants"
	# A grant that expired while powered off must cut at boot, not
	# stay open until the first cron tick. (Clock may still be
	# unsynced at boot; the per-minute tick remains the backstop.)
	# tick also reconciles profile login ACLs (H1) and writes
	# the heartbeat.
	tick
}

trap 'exit 130' INT
trap 'exit 143' TERM
case "$1" in
	status|checklist|profiles|history) ;;
	baseline|set|master|setting|grant|profile_create|profile_set|\
	profile_grant|profile_delete|reconcile|tick|boot)
		acquire_lock || { echo "error=busy"; exit 1; }
		;;
esac

case "$1" in
	status) status ;;
	checklist) checklist ;;
	baseline) baseline_set ;;
	set) set_path "$2" "$3" ;;
	master) master_set "$2" ;;
	setting) setting "$2" "$3" ;;
	grant) grant "$2" ;;
	profiles) profiles ;;
	profile_create) profile_create "$2" "$3" "$4" "$5" ;;
	profile_set) profile_set "$2" "$3" "$4" ;;
	profile_grant) profile_grant "$2" "$3" ;;
	profile_delete) profile_delete "$2" ;;
	reconcile)
		DEFER_SESSIONS=1
		reconcile_profile_logins
		DEFER_SESSIONS=0
		flush_pending_sessions
		echo "result=ok"
		;;
	tick) tick ;;
	boot) boot ;;
	history) tail -n 50 "$LOG" 2>/dev/null ;;
	*) echo "error=usage"; echo "usage=status|checklist|baseline|set <path> <on|off>|master <on|off>|setting <key> <value>|grant <minutes>|profiles|profile_create <slug> <level> <pubkey|-> [minutes]|profile_set <slug> <ssh|panel> <on|off>|profile_grant <slug> <minutes>|profile_delete <slug>|reconcile|tick|boot|history"; exit 1 ;;
esac
