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
#
# Commands: status | checklist | baseline | set <path> <on|off> |
#           master <on|off> | setting <key> <value> | grant <minutes> |
#           profiles | profile_create <slug> <level> <pubkey|-> [minutes] |
#           profile_set <slug> <ssh|panel> <on|off> |
#           profile_grant <slug> <minutes> | profile_delete <slug> |
#           tick | boot | history
# All output is key=value lines for the rpcd ucode wrapper.
# POSIX sh / BusyBox ash compatible: no bashisms.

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
trap '' HUP

log() {
	echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG" 2>/dev/null
	tail -n 200 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
}

# Serialize mutating commands (panel, cron tick, boot) so concurrent
# calls cannot race on authorized_keys / rpcd logins / UCI state.
# mkdir is atomic; a lock older than 60s is considered stale (crashed
# holder) and broken so the owner is never locked out of the panel.
LOCKDIR=$BASE/.lock
acquire_lock() {
	local i=0
	while ! mkdir "$LOCKDIR" 2>/dev/null; do
		i=$((i + 1))
		if [ "$i" -gt 10 ]; then
			# Break only a clearly stale lock.
			local age=0 now mtime
			now=$(date +%s)
			mtime=$(date -r "$LOCKDIR" +%s 2>/dev/null || echo 0)
			case "$mtime" in ''|*[!0-9]*) mtime=0 ;; esac
			age=$((now - mtime))
			if [ "$age" -gt 60 ]; then
				rmdir "$LOCKDIR" 2>/dev/null
				i=0
				continue
			fi
			return 1
		fi
		sleep 1
	done
	trap 'rmdir "$LOCKDIR" 2>/dev/null' EXIT INT TERM
	return 0
}

# Atomically rewrite $1 keeping only lines NOT matching fixed string
# $2 (exact whole line when $3=exact, else lines ending in " $2").
# Temp files live in the same directory; rename is atomic, so a power
# cut cannot leave a truncated authorized_keys/passwd behind.
filter_file_out() { # file needle [exact]
	local file="$1" needle="$2" mode="${3:-suffix}" dir tmp content
	[ -f "$file" ] || return 0
	dir=$(dirname "$file")
	tmp="$dir/.agent-switch.tmp.$$"
	content="$dir/.agent-switch.content.$$"
	cp -a "$file" "$tmp" 2>/dev/null || return 1
	if [ "$mode" = "exact" ]; then
		grep -vxF -- "$needle" "$file" > "$content" || true
	else
		grep -v -- " $needle\$" "$file" > "$content" || true
	fi
	cat "$content" > "$tmp" && mv "$tmp" "$file"
	local rc=$?
	rm -f "$tmp" "$content"
	return $rc
}

# Print "type body comment" for every real key line in authorized_keys
# (skips blanks/comments; tolerates an options prefix before the type).
ak_keys() {
	[ -f "$AK" ] || return 0
	awk '
		/^[[:space:]]*($|#)/ { next }
		{
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521)$/ && i < NF) {
					c = (NF > i + 1) ? $NF : "-"
					print $i, $(i + 1), c
					next
				}
			}
			print "INVALID", "-", $NF
		}' "$AK" 2>/dev/null
}
key_fingerprint() { # type body — stable id, never the key itself in UI
	if command -v sha256sum >/dev/null 2>&1; then
		printf '%s %s' "$1" "$2" | sha256sum | awk '{print "sha256:" $1}'
	elif command -v md5sum >/dev/null 2>&1; then
		printf '%s %s' "$1" "$2" | md5sum | awk '{print "md5:" $1}'
	else
		echo "body:$2"
	fi
}
key_body_present() { # body
	ak_keys | awk -v b="$1" '$2 == b { f = 1 } END { exit !f }'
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
	# Delayed so the rpcd response that triggered us can return first.
	( sleep 1; /etc/init.d/rpcd restart ) >/dev/null 2>&1 &
}
ppid_of() { # pid -> parent pid (comm may contain spaces/parens)
	local rest
	rest=$(sed -n 's/^.*) //p' "/proc/$1/stat" 2>/dev/null)
	set -- $rest
	echo "${2:-0}"
}
close_ssh_sessions() {
	# Called ONLY after the cut key line has already been removed
	# from authorized_keys, so any reconnect attempt is rejected.
	# Dropbear sessions land as root and cannot be reliably
	# attributed to a specific key (the auth log rotates and PIDs
	# are reused), so this is deliberately blunt: terminate every
	# dropbear session child of the listener(s). The listener
	# itself, LuCI/rpcd and every still-valid key are untouched,
	# so the owner and legitimate key holders reconnect at once.
	# The ancestor chain of this process is spared so a cut issued
	# from an SSH CLI cannot kill its own caller mid-operation;
	# a panel (rpcd) cut has no SSH ancestor and closes them all.
	# Detached and delayed so the triggering response returns and
	# all state is already committed before any session dies.
	local listeners="" f p keep=" $$ " guard=0
	for f in /var/run/dropbear*.pid; do
		[ -f "$f" ] && listeners="$listeners $(cat "$f" 2>/dev/null)"
	done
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
				kill -$sig "$pid" 2>/dev/null
			done
			sleep 1
		done
	) >/dev/null 2>&1 &
	log "established SSH sessions closed (all dropbear sessions; cut key already removed, reconnect rejected)"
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
			grep " $KEY_COMMENT\$" "$AK" | head -1 > "$KEY_ASIDE"
			chmod 600 "$KEY_ASIDE"
			# Remove exactly the line we set aside, nothing else.
			filter_file_out "$AK" "$(cat "$KEY_ASIDE")" exact
			chmod 600 "$AK"
		fi
		# Key line is gone first; now close established sessions
		# so the cut is immediate, not just for new connections.
		close_ssh_sessions
	else
		if [ "$(ssh_actual)" = "off" ] && [ -s "$KEY_ASIDE" ]; then
			cat "$KEY_ASIDE" >> "$AK"
			chmod 600 "$AK"
		fi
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
			panel_backup
			uci delete "rpcd.@login[$idx]"
			uci commit rpcd
			rpcd_restart_soon
		fi
	else
		if [ -z "$(panel_idx)" ] && [ -f "$LOGIN_BACKUP" ]; then
			pw=$(sed -n 's/^password=//p' "$LOGIN_BACKUP" | head -1)
			uci add rpcd login >/dev/null
			uci set "rpcd.@login[-1].username=$PROFILE_USER"
			uci set "rpcd.@login[-1].password=${pw:-\$p\$$PROFILE_USER}"
			uci commit rpcd
			panel_apply_readonly
			rpcd_restart_soon
		fi
	fi
}

# ---------- status ----------
status() {
	echo "now=$(date +%s)"
	echo "mode=$(mode)"
	if is_test; then echo "dry_run=0"; else echo "dry_run=1"; fi
	echo "profile_user=$PROFILE_USER"
	if manifest_ok; then echo "profile_present=1"; else echo "profile_present=0"; fi
	echo "profiles_count=$(agent_slugs | wc -w)"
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
	echo "sessions=$(session_count)"
}

# ---------- security checklist (read-only) ----------
checklist() {
	pass=0
	total=0

	# 1. root password set?
	total=$((total + 1))
	rootpw=$(awk -F: '$1=="root"{print $2}' /etc/shadow 2>/dev/null)
	case "$rootpw" in
		''|'!'*|'*'|'x') echo "root_password=0" ;;
		*) echo "root_password=1"; pass=$((pass + 1)) ;;
	esac

	# 2. SSH password authentication off?
	total=$((total + 1))
	# Every dropbear instance must have password auth off; checking
	# only the first section would miss a second listening instance.
	pa=off; rpa=off; db_sections=0
	for s in $(uci show dropbear 2>/dev/null | sed -n "s/^dropbear\.\([^.=]*\)=dropbear$/\1/p"); do
		db_sections=$((db_sections + 1))
		[ "$(uci -q get "dropbear.$s.PasswordAuth")" = "off" ] || pa=on
		[ "$(uci -q get "dropbear.$s.RootPasswordAuth")" = "off" ] || rpa=on
	done
	[ "$db_sections" = "0" ] && { pa=unset; rpa=unset; }
	echo "ssh_password_auth=$pa"
	echo "ssh_root_password_auth=$rpa"
	if [ "$pa" = "off" ] && [ "$rpa" = "off" ]; then
		echo "ssh_password_off=1"; pass=$((pass + 1))
	else
		echo "ssh_password_off=0"
	fi

	# 3. authorized_keys: presence, count, comments only (never key material)
	if [ -f "$AK" ]; then
		echo "authorized_keys_present=1"
		count=$(grep -cve '^[[:space:]]*$' "$AK" 2>/dev/null)
		comments=$(awk 'NF{print $NF}' "$AK" 2>/dev/null | tr '\n' ' ')
		echo "authorized_keys_count=${count:-0}"
		echo "authorized_keys_comments=$comments"
	else
		echo "authorized_keys_present=0"
		echo "authorized_keys_count=0"
		echo "authorized_keys_comments="
		comments=""
	fi

	# 4. unknown keys vs owner-approved baseline. The baseline stores
	# key FINGERPRINTS (hash of type+body), not just comments: a key
	# that merely copies a trusted comment (e.g. "hatch") is still
	# unknown. Legacy comment-only baselines are honoured but flagged
	# baseline_legacy=1 so the owner re-sets them. Scored out of 5:
	# an unset baseline is a failed check, not excluded from total.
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
			while read -r kt kb kc; do
				[ -n "$kt" ] || continue
				if [ "$kt" = "INVALID" ]; then
					unknown="$unknown $kc"
					continue
				fi
				fp=$(key_fingerprint "$kt" "$kb")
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

	# 5. LuCI HTTPS?
	total=$((total + 1))
	https=$(uci -q get uhttpd.main.listen_https)
	redirect=$(uci -q get uhttpd.main.redirect_https)
	if [ -n "$https" ]; then echo "luci_https=1"; pass=$((pass + 1)); else echo "luci_https=0"; fi
	echo "luci_redirect_https=${redirect:-0}"

	# 6. WAN exposure check. Stock OpenWrt allow rules (DHCP renew,
	# DHCPv6, ICMP/ICMPv6, IGMP/MLD, IPsec ESP/ISAKMP, ping) are NOT
	# open ports and must not warn. Flag only real exposure:
	# non-standard ACCEPT rules from wan, wan port forwards
	# (redirects), and a wan zone whose input policy is ACCEPT.
	total=$((total + 1))
	wan_rules=0
	wan_standard=0
	wan_accept=0
	for s in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(@rule\[[0-9]*\]\)\.src='wan'/\1/p"); do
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
	# Port forwards from wan are real exposure.
	wan_redirects=0
	for s in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(@redirect\[[0-9]*\]\)\.src='wan'/\1/p"); do
		[ "$(uci -q get "firewall.$s.enabled")" = "0" ] && continue
		wan_redirects=$((wan_redirects + 1))
	done
	# A wan zone accepting input by default exposes every service.
	wan_zone_accept=0
	for s in $(uci show firewall 2>/dev/null | sed -n "s/^firewall\.\(@zone\[[0-9]*\]\)\.name='wan'/\1/p"); do
		if [ "$(uci -q get "firewall.$s.input")" = "ACCEPT" ]; then
			wan_zone_accept=1
		fi
	done
	wan_open_ports=$((wan_accept + wan_redirects + wan_zone_accept))
	echo "wan_rules=$wan_rules"
	echo "wan_standard_rules=$wan_standard"
	echo "wan_redirects=$wan_redirects"
	echo "wan_zone_input_accept=$wan_zone_accept"
	echo "wan_open_ports=$wan_open_ports"
	if [ "$wan_open_ports" = "0" ]; then pass=$((pass + 1)); fi

	# 7. Tailscale present (informational, not scored)
	if ts_installed; then echo "tailscale_present=1"; else echo "tailscale_present=0"; fi
	if ts_running; then echo "tailscale_running=1"; else echo "tailscale_running=0"; fi

	echo "checklist_pass=$pass"
	echo "checklist_total=$total"
	if [ "$total" -gt 0 ]; then
		echo "score=$((pass * 100 / total))"
	else
		echo "score=0"
	fi
}

# ---------- key baseline (owner action, comments only) ----------
baseline_set() {
	# Records the CURRENT authorized_keys as owner-approved: comments
	# for display plus a fingerprint (hash of type+body) per key for
	# unknown-key detection. Never adds/removes keys, and is only
	# ever run when the owner presses the panel button (root-only ACL).
	if [ ! -f "$AK" ]; then
		echo "error=no-authorized-keys"
		return 1
	fi
	comments=""
	fps=""
	count=0
	while read -r kt kb kc; do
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
		fp=$(key_fingerprint "$kt" "$kb")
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
	sync_master
	if is_test && [ "$1" = "ssh" ]; then ssh_apply "$2"; fi
	if is_test && [ "$1" = "panel" ]; then panel_apply "$2"; fi
	if is_test && [ "$1" != "tailscale" ]; then
		if [ "$2" = "off" ]; then arm_restore; else clear_restore_if_on; fi
		log "$1 -> $2 (test profile, real)"
	else
		log "$1 -> $2 ($(mode), simulated)"
	fi
	echo "result=ok"
	echo "mode=$(mode)"
}

master_set() { # on|off — ssh+panel real in test mode, tailscale simulated
	case "$1" in
		on|off) ;;
		*) echo "error=bad-value"; return 1 ;;
	esac
	require_profile || return 1
	uci_set state ssh "$1"
	uci_set state panel "$1"
	uci_set state tailscale "$1"
	uci_set state master "$1"
	if is_test; then
		ssh_apply "$1"
		panel_apply "$1"
		if [ "$1" = "off" ]; then arm_restore; else uci_set state restore_deadline 0; fi
		log "master -> $1 (test profile, real; tailscale simulated)"
	else
		log "master -> $1 (dry-run)"
	fi
	echo "result=ok"
	echo "mode=$(mode)"
}

setting() { # key value
	case "$1" in
		readonly)
			case "$2" in 0|1) ;; *) echo "error=bad-value"; return 1 ;; esac
			require_profile || return 1
			uci_set state readonly "$2"
			if is_test; then
				panel_apply_readonly
				[ -n "$(panel_idx)" ] && rpcd_restart_soon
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
			case "$2" in [0-2][0-9]:[0-5][0-9]) uci_set settings schedule_time "$2" ;; *) echo "error=bad-value"; return 1 ;; esac
			log "setting schedule_time=$2 ($(mode))"
			;;
		schedule_enabled)
			case "$2" in 0|1) uci_set settings schedule_enabled "$2" ;; *) echo "error=bad-value"; return 1 ;; esac
			log "setting schedule_enabled=$2 ($(mode))"
			;;
		baseline_key_comments)
			case "$2" in *[!A-Za-z0-9_.@\ -]*) echo "error=bad-value"; return 1 ;; esac
			uci_set profile baseline_key_comments "$2"
			log "setting baseline_key_comments updated ($(mode))"
			;;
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
		sync_master
		if is_test; then
			ssh_apply on
			panel_apply on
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
reserved_slug() {
	case "$1" in
		muse|hatch|root|agenttest|admin|agent-switch|settings|state|profile)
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
#   limited:  + DHCP/DNS settings and diagnostics.
#   full:     + network-config (interfaces/wireless/firewall UCI,
#             ifup/ifdown/wifi). Can disrupt the network or open
#             ports, but cannot reach this panel, SSH keys, cron,
#             packages, flashing or the root password.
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
		limited)  echo "luci-base luci-mod-network-dns luci-mod-network-dhcp" ;;
		full)     echo "luci-base luci-mod-network-dns luci-mod-network-dhcp luci-mod-network-config" ;;
	esac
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
p_manifest() { echo "$PROFILES_DIR/$1.manifest"; }
p_aside() { echo "$PROFILES_DIR/$1.key.aside"; }
p_login_backup() { echo "$PROFILES_DIR/$1.login.backup"; }
p_user() { echo "agent-$1"; }
p_comment() { echo "agent-$1"; }

# Refuse profile ops without both the UCI section and the manifest,
# so a stray section or file alone can never be acted on.
require_agent_profile() { # slug
	valid_slug "$1" || { echo "error=bad-slug"; return 1; }
	if [ "$(uci -q get "agent-switch.$1")" != "agent" ]; then
		echo "error=profile-not-found"
		return 1
	fi
	# Normal path: manifest present and created. Recovery path: if
	# the manifest was lost (e.g. sysupgrade without /etc/agent-switch
	# in the backup), still allow cut/delete when the UCI section
	# names exactly the derived user/comment for this slug — the
	# owner must never be unable to revoke a profile. Names are
	# always derived from the slug, never taken from the manifest.
	if [ -f "$(p_manifest "$1")" ] &&
	   grep -q '^status=created' "$(p_manifest "$1")" 2>/dev/null; then
		return 0
	fi
	if [ "$(uci_get "$1" username)" = "$(p_user "$1")" ] &&
	   [ "$(uci_get "$1" key_comment)" = "$(p_comment "$1")" ]; then
		log "profile $1 manifest missing; operating on derived names (recovery)"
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
	# Prefer the exact key body from the manifest: a foreign key
	# that merely copies the comment must not read as "on".
	local kb
	kb=$(manifest_key_body "$1")
	if [ -n "$kb" ]; then
		if key_body_present "$kb"; then echo on; else echo off; fi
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
remove_key_line() { # comment — lines ending in that comment (fallback)
	[ -f "$AK" ] || return 0
	filter_file_out "$AK" "$1" suffix
	chmod 600 "$AK" 2>/dev/null
}
remove_key_body() { # body — exactly the line(s) carrying this key body
	local line
	[ -f "$AK" ] || return 0
	line=$(awk -v b="$1" '{ for (i = 1; i <= NF; i++) if ($i == b) { print; exit } }' "$AK")
	[ -n "$line" ] || return 0
	filter_file_out "$AK" "$line" exact
	chmod 600 "$AK" 2>/dev/null
}
remove_user_entries() { # username — passwd/shadow/group only
	local f line
	for f in /etc/passwd /etc/shadow /etc/group; do
		line=$(grep "^$1:" "$f" 2>/dev/null | head -1)
		[ -n "$line" ] && filter_file_out "$f" "$line" exact
	done
}
remove_login() { # username — every rpcd login with that exact name
	local idx removed=0
	while :; do
		idx=$(login_idx_for "$1")
		[ -n "$idx" ] || break
		uci delete "rpcd.@login[$idx]" || break
		removed=1
	done
	[ "$removed" = "1" ] && uci commit rpcd
	return 0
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
		echo "profile_${slug}_username=$(uci_get "$slug" username)"
		echo "profile_${slug}_ssh_actual=$(p_ssh_actual "$slug")"
		echo "profile_${slug}_panel_actual=$(p_panel_actual "$slug")"
		echo "profile_${slug}_ssh_desired=$(uci_get "$slug" ssh_desired)"
		echo "profile_${slug}_panel_desired=$(uci_get "$slug" panel_desired)"
		echo "profile_${slug}_has_key=$(uci_get "$slug" has_key)"
		echo "profile_${slug}_grant_remaining=$(p_grant_remaining "$slug")"
		echo "profile_${slug}_created_at=$(uci_get "$slug" created_at)"
	done
}

# Rollback state for profile_create (best effort, reverse order).
RB_SLUG="" RB_USER=0 RB_LOGIN=0 RB_KEY=0 RB_UCI=0 RB_MANIFEST=0
p_rollback() {
	local user comment
	user=$(p_user "$RB_SLUG")
	comment=$(p_comment "$RB_SLUG")
	[ "$RB_MANIFEST" = "1" ] && rm -f "$(p_manifest "$RB_SLUG")"
	if [ "$RB_UCI" = "1" ]; then
		uci -q delete "agent-switch.$RB_SLUG"
		uci commit agent-switch 2>/dev/null
	fi
	[ "$RB_KEY" = "1" ] && remove_key_line "$comment"
	if [ "$RB_LOGIN" = "1" ]; then
		remove_login "$user"
		rpcd_restart_soon
	fi
	[ "$RB_USER" = "1" ] && remove_user_entries "$user"
	log "profile $RB_SLUG creation failed; partial state rolled back"
}

profile_create() { # slug level pubkey|- [minutes]
	local slug="$1" level="$2" pubkey="$3" minutes="${4:-0}"
	local user comment has_key=0 key_type="" key_body="" key_comment_in=""
	local uid stamp backup="none" created_at muse_before hatch_before count s
	local grant_deadline=0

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
	   [ -n "$(login_idx_for "$user")" ] ||
	   key_line_present "$comment"; then
		echo "error=profile-exists"; return 1
	fi

	muse_before=absent
	[ -n "$(login_idx_for muse)" ] && muse_before=present
	hatch_before=absent
	key_line_present hatch && hatch_before=present

	RB_SLUG="$slug" RB_USER=0 RB_LOGIN=0 RB_KEY=0 RB_UCI=0 RB_MANIFEST=0
	stamp=$(date +%Y%m%d-%H%M%S)
	created_at=$(date +%s)
	mkdir -p "$PROFILES_DIR" 2>/dev/null || { echo "error=create-failed"; return 1; }
	chmod 700 "$BASE" "$PROFILES_DIR" 2>/dev/null

	# Backup authorized_keys before appending any key line.
	if [ "$has_key" = "1" ]; then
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
	RB_LOGIN=1
	create_login "$user" "$level" ||
		{ p_rollback; echo "error=create-failed"; return 1; }

	if [ "$has_key" = "1" ]; then
		RB_KEY=1
		echo "$key_type $key_body $comment" >> "$AK" &&
		chmod 600 "$AK" && key_line_present "$comment" ||
			{ p_rollback; echo "error=create-failed"; return 1; }
	fi

	[ "$minutes" != "0" ] && grant_deadline=$((created_at + minutes * 60))
	RB_UCI=1
	uci set "agent-switch.$slug=agent" &&
	uci set "agent-switch.$slug.level=$level" &&
	uci set "agent-switch.$slug.username=$user" &&
	uci set "agent-switch.$slug.key_comment=$comment" &&
	uci set "agent-switch.$slug.ssh_desired=$([ "$has_key" = "1" ] && echo on || echo off)" &&
	uci set "agent-switch.$slug.panel_desired=on" &&
	uci set "agent-switch.$slug.grant_deadline=$grant_deadline" &&
	uci set "agent-switch.$slug.created_at=$created_at" &&
	uci set "agent-switch.$slug.has_key=$has_key" &&
	uci commit agent-switch ||
		{ p_rollback; echo "error=create-failed"; return 1; }

	RB_MANIFEST=1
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

	rpcd_restart_soon
	log "profile $slug created level=$level username=$user has_key=$has_key grant_minutes=$minutes (real)"
	echo "result=ok"
	echo "slug=$slug"
	echo "username=$user"
	echo "level=$level"
	echo "has_key=$has_key"
	echo "ssh_actual=$(p_ssh_actual "$slug")"
	echo "panel_actual=$(p_panel_actual "$slug")"
}

p_ssh_apply() { # slug on|off — only the agent-<slug> key line
	local slug="$1" comment aside kb line
	comment=$(p_comment "$slug")
	aside=$(p_aside "$slug")
	kb=$(manifest_key_body "$slug")
	if [ "$2" = "off" ]; then
		if [ -n "$kb" ] && key_body_present "$kb"; then
			line=$(awk -v b="$kb" '{ for (i = 1; i <= NF; i++) if ($i == b) { print; exit } }' "$AK")
			printf '%s\n' "$line" > "$aside" || return 1
			chmod 600 "$aside"
			filter_file_out "$AK" "$line" exact
			chmod 600 "$AK"
		elif [ -z "$kb" ] && key_line_present "$comment"; then
			grep " $comment\$" "$AK" | head -1 > "$aside" || return 1
			chmod 600 "$aside"
			remove_key_line "$comment"
		fi
		# Key line is gone first; now close established sessions
		# so the cut is immediate, not just for new connections.
		close_ssh_sessions
		return 0
	else
		key_line_present "$comment" && return 0
		[ -s "$aside" ] || return 1
		cat "$aside" >> "$AK" || return 1
		chmod 600 "$AK"
		key_line_present "$comment"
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
	local slug="$1" user backup pw g level
	user=$(p_user "$slug")
	backup=$(p_login_backup "$slug")
	if [ "$2" = "off" ]; then
		if [ -n "$(login_idx_for "$user")" ]; then
			p_panel_backup "$slug" || return 1
			remove_login "$user"
			rpcd_restart_soon
		fi
		return 0
	fi
	[ -n "$(login_idx_for "$user")" ] && return 0
	level=$(uci_get "$slug" level)
	valid_level "$level" || level=readonly
	if [ -f "$backup" ]; then
		# Restore exactly what was backed up, but never a group
		# outside the allowed level groups.
		pw=$(sed -n 's/^password=//p' "$backup" | head -1)
		uci add rpcd login >/dev/null || return 1
		uci set "rpcd.@login[-1].username=$user" || return 1
		uci set "rpcd.@login[-1].password=${pw:-\$p\$$user}" || return 1
		for g in $(sed -n 's/^read=//p' "$backup" | head -1); do
			acl_group_allowed "$g" &&
				uci add_list "rpcd.@login[-1].read=$g"
		done
		for g in $(sed -n 's/^write=//p' "$backup" | head -1); do
			acl_group_allowed "$g" &&
				uci add_list "rpcd.@login[-1].write=$g"
		done
		uci commit rpcd || return 1
	else
		create_login "$user" "$level" || return 1
	fi
	rpcd_restart_soon
	[ -n "$(login_idx_for "$user")" ]
}

profile_set() { # slug ssh|panel on|off — manual cut stays cut
	local slug="$1" path="$2" state="$3"
	valid_slug "$slug" || { echo "error=bad-slug"; return 1; }
	case "$path" in ssh|panel) ;; *) echo "error=unknown-path"; return 1 ;; esac
	case "$state" in on|off) ;; *) echo "error=bad-value"; return 1 ;; esac
	require_agent_profile "$slug" || return 1
	if [ "$path" = "ssh" ]; then
		if [ "$state" = "on" ] && ! p_ssh_apply "$slug" on; then
			echo "error=no-key"; return 1
		fi
		[ "$state" = "off" ] && p_ssh_apply "$slug" off
		uci_set "$slug" ssh_desired "$state"
	else
		p_panel_apply "$slug" "$state" ||
			{ echo "error=apply-failed"; return 1; }
		uci_set "$slug" panel_desired "$state"
	fi
	log "profile $slug $path -> $state (real, manual)"
	echo "result=ok"
	echo "slug=$slug"
	echo "ssh_actual=$(p_ssh_actual "$slug")"
	echo "panel_actual=$(p_panel_actual "$slug")"
}

profile_grant() { # slug minutes: 0 = cancel timer only
	local slug="$1" minutes="$2"
	valid_slug "$slug" || { echo "error=bad-slug"; return 1; }
	case "$minutes" in
		0|1|30|60|120|480) ;;
		*) echo "error=bad-value"; return 1 ;;
	esac
	require_agent_profile "$slug" || return 1
	if [ "$minutes" = "0" ]; then
		uci_set "$slug" grant_deadline 0
		log "profile $slug temporary access timer -> off (access unchanged)"
	else
		uci_set "$slug" grant_deadline $(( $(date +%s) + minutes * 60 ))
		uci_set "$slug" ssh_desired on
		uci_set "$slug" panel_desired on
		# SSH can only come back if the profile has a key line/aside.
		p_ssh_apply "$slug" on
		p_panel_apply "$slug" on
		log "profile $slug temporary access granted ${minutes}m (real)"
	fi
	echo "result=ok"
	echo "slug=$slug"
	echo "grant_remaining=$(p_grant_remaining "$slug")"
	echo "ssh_actual=$(p_ssh_actual "$slug")"
	echo "panel_actual=$(p_panel_actual "$slug")"
}

profile_delete() { # slug — remove only manifest items
	local slug="$1" user comment manifest stamp backup
	local muse_before hatch_before muse_now hatch_now verified=1 kb
	valid_slug "$slug" || { echo "error=bad-slug"; return 1; }
	require_agent_profile "$slug" || return 1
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
	if [ -f "$AK" ]; then
		backup="$BASE/authorized_keys-backup-$slug-delete-$stamp"
		cp -a "$AK" "$backup" 2>/dev/null && chmod 600 "$backup"
		kb=$(manifest_key_body "$slug")
		if [ -n "$kb" ]; then
			remove_key_body "$kb"
		else
			remove_key_line "$comment"
		fi
	fi
	# Key line already removed above; close established sessions
	# so a deleted agent cannot keep working through an old login.
	close_ssh_sessions
	rm -f "$(p_aside "$slug")" "$(p_login_backup "$slug")"
	remove_login "$user"
	rpcd_restart_soon
	remove_user_entries "$user"
	uci -q delete "agent-switch.$slug"
	uci commit agent-switch
	rm -f "$manifest"

	grep -q "^$user:" /etc/passwd 2>/dev/null && verified=0
	[ -n "$(login_idx_for "$user")" ] && verified=0
	if [ -n "$kb" ]; then
		key_body_present "$kb" && verified=0
	else
		key_line_present "$comment" && verified=0
	fi
	muse_now=absent
	[ -n "$(login_idx_for muse)" ] && muse_now=present
	hatch_now=absent
	key_line_present hatch && hatch_now=present
	log "profile $slug deleted (real); verified=$verified muse_login=$muse_now (before=$muse_before) hatch_key=$hatch_now (before=$hatch_before)"
	echo "result=ok"
	echo "slug=$slug"
	echo "verified=$verified"
	if [ "$muse_now" = "$muse_before" ]; then echo "muse_untouched=1"; else echo "muse_untouched=0"; fi
	if [ "$hatch_now" = "$hatch_before" ]; then echo "hatch_untouched=1"; else echo "hatch_untouched=0"; fi
}

# Grant expiry per profile: cut ssh+panel for real, stays cut.
profiles_tick() {
	local slug dl now raw
	now=$(date +%s)
	# Hand-edited sections with invalid slugs are never acted on;
	# warn if one carries a grant deadline so it cannot fail open
	# silently.
	for raw in $(uci show agent-switch 2>/dev/null | sed -n "s/^agent-switch\.\([^.]*\)=agent$/\1/p"); do
		if ! valid_slug "$raw"; then
			dl=$(uci_get "$raw" grant_deadline)
			case "$dl" in ''|0|*[!0-9]*) ;; *)
				log "WARNING: agent section '$raw' has invalid slug; grant expiry cannot be enforced" ;;
			esac
		fi
	done
	for slug in $(agent_slugs); do
		dl=$(uci_get "$slug" grant_deadline)
		case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
		if [ "$dl" != "0" ] && [ "$now" -ge "$dl" ]; then
			uci_set "$slug" grant_deadline 0
			uci_set "$slug" ssh_desired off
			uci_set "$slug" panel_desired off
			if [ -f "$(p_manifest "$slug")" ]; then
				p_ssh_apply "$slug" off
				p_panel_apply "$slug" off
				log "profile $slug temporary access expired -> ssh+panel cut (real, stays cut)"
			else
				log "profile $slug grant expired but manifest missing; desired state cut only"
			fi
		fi
	done
}

# ---------- tick (cron, every minute) ----------
tick() {
	profiles_tick
	now=$(date +%s)
	dl=$(uci_get state grant_deadline)
	case "$dl" in ''|*[!0-9]*) dl=0 ;; esac
	if [ "$dl" != "0" ] && [ "$now" -ge "$dl" ]; then
		uci_set state grant_minutes 0
		uci_set state grant_deadline 0
		uci_set state ssh off
		uci_set state panel off
		sync_master
		if is_test && manifest_ok; then
			ssh_apply off
			panel_apply off
			# An expired grant must STAY cut: never arm the safety
			# auto-restore here, or access would silently return
			# 15 minutes after the temporary window ends.
			uci_set state restore_deadline 0
			log "temporary access expired -> ssh+panel cut (test profile, real)"
		else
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
}

# ---------- boot (dry-run safe) ----------
boot() {
	ap=$(uci_get settings after_power)
	log "boot: after_power=${ap:-restore} mode=$(mode); expiring overdue grants"
	# A grant that expired while powered off must cut at boot, not
	# stay open until the first cron tick. (Clock may still be
	# unsynced at boot; the per-minute tick remains the backstop.)
	tick
}

case "$1" in
	status|checklist|profiles|history) ;;
	baseline|set|master|setting|grant|profile_create|profile_set|\
	profile_grant|profile_delete|tick|boot)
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
	tick) tick ;;
	boot) boot ;;
	history) tail -n 50 "$LOG" 2>/dev/null ;;
	*) echo "error=usage"; echo "usage=status|checklist|baseline|set <path> <on|off>|master <on|off>|setting <key> <value>|grant <minutes>|profiles|profile_create <slug> <level> <pubkey|-> [minutes]|profile_set <slug> <ssh|panel> <on|off>|profile_grant <slug> <minutes>|profile_delete <slug>|tick|boot|history"; exit 1 ;;
esac
