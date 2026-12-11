'use strict';

// Agent Switch rpcd backend.
// Thin wrapper around /usr/libexec/agent-switch.sh (all logic lives there).
// Access is gated by the luci-app-agent-switch ACL group, which is granted
// to root only; the agent's own LuCI user must never hold this group.
// Default dry-run; mode=test acts for real only on the agenttest profile.
// Phase 3 per-agent profiles are real and scoped per profile in any mode.

import { popen } from 'fs';

function shellquote(s) {
	return `'${replace(s, "'", "'\\''")}'`;
}

function run(cmd) {
	let fd = popen(cmd + ' 2>/dev/null');
	if (!fd)
		return '';
	let out = fd.read('all');
	fd.close();
	return out || '';
}

function kv(out) {
	let o = {};
	for (let line in split(out, '\n')) {
		// Keys may contain digits and hyphens (profile_<slug>_level).
		let m = match(line, /^([a-z0-9_-]+)=(.*)$/);
		if (m)
			o[m[1]] = m[2];
	}
	return o;
}

const CORE = '/usr/libexec/agent-switch.sh';

function validSlug(s) {
	if (type(s) != 'string')
		return false;
	if (!match(s, /^[a-z0-9][a-z0-9-]{1,23}$/))
		return false;
	if (s in [ 'muse', 'hatch', 'root', 'agenttest', 'admin',
	           'agent-switch', 'settings', 'state', 'profile' ])
		return false;
	return true;
}

// One single-line public key: allowed type, base64 body, optional
// comment. Anything else (newlines, shell metacharacters, private
// key material) is rejected before it reaches a file or the core.
function validPubkey(s) {
	if (type(s) != 'string' || length(s) > 2000)
		return false;
	return !!match(s, /^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) [A-Za-z0-9+\/=]{40,}( [A-Za-z0-9_.@-]+)?$/);
}

const methods = {
	status: {
		call: function(request) {
			return kv(run(CORE + ' status'));
		}
	},

	checklist: {
		call: function(request) {
			return kv(run(CORE + ' checklist'));
		}
	},

	baseline: {
		call: function(request) {
			return kv(run(CORE + ' baseline'));
		}
	},

	set: {
		args: { path: 'path', state: 'state' },
		call: function(request) {
			let p = request.args.path;
			let s = request.args.state;
			if (!(p in [ 'ssh', 'panel', 'tailscale' ]) || !(s in [ 'on', 'off' ]))
				return { error: 'invalid arguments' };
			return kv(run(`${CORE} set ${p} ${s}`));
		}
	},

	master: {
		args: { state: 'state' },
		call: function(request) {
			let s = request.args.state;
			if (!(s in [ 'on', 'off' ]))
				return { error: 'invalid arguments' };
			return kv(run(`${CORE} master ${s}`));
		}
	},

	setting: {
		args: { key: 'key', value: 'value' },
		call: function(request) {
			let k = request.args.key;
			if (!(k in [ 'readonly', 'language', 'after_power',
			             'schedule_time', 'schedule_enabled',
			             'baseline_key_comments' ]))
				return { error: 'invalid arguments' };
			if (type(request.args.value) != 'string' ||
			    length(request.args.value) > 512)
				return { error: 'invalid arguments' };
			let out = run(CORE + ' setting ' +
				shellquote(k) + ' ' + shellquote(request.args.value));
			return kv(out);
		}
	},

	grant: {
		args: { minutes: 'minutes' },
		call: function(request) {
			let m = '' + request.args.minutes;
			if (!(m in [ '0', '1', '30', '60', '120', '480' ]))
				return { error: 'invalid arguments' };
			let out = run(`${CORE} grant ${m}`);
			return kv(out);
		}
	},

	profiles: {
		call: function(request) {
			return kv(run(CORE + ' profiles'));
		}
	},

	profile_create: {
		args: { slug: 'slug', level: 'level', pubkey: 'pubkey', minutes: 'minutes' },
		call: function(request) {
			let slug = request.args.slug;
			let level = request.args.level;
			let pubkey = request.args.pubkey;
			let minutes = '' + (request.args.minutes ?? '0');
			if (!validSlug(slug))
				return { error: 'bad-slug' };
			if (!(level in [ 'readonly', 'limited', 'full' ]))
				return { error: 'bad-level' };
			if (!(minutes in [ '0', '1', '30', '60', '120', '480' ]))
				return { error: 'bad-value' };
			// The public key is passed inline, shell-quoted, after
			// strict regex validation. No temp file: a predictable
			// /tmp path would let a local user plant a symlink and
			// have root truncate/write through it. The grant timer
			// is set inside profile_create so creation+duration are
			// atomic (no fail-open window if a second call failed).
			let keyarg = '-';
			if (pubkey != null && pubkey !== '') {
				if (!validPubkey(pubkey))
					return { error: 'bad-pubkey' };
				keyarg = shellquote(trim(pubkey));
			}
			return kv(run(`${CORE} profile_create ${slug} ${level} ${keyarg} ${minutes}`));
		}
	},

	profile_set: {
		args: { slug: 'slug', path: 'path', state: 'state' },
		call: function(request) {
			let slug = request.args.slug;
			let p = request.args.path;
			let s = request.args.state;
			if (!validSlug(slug))
				return { error: 'bad-slug' };
			if (!(p in [ 'ssh', 'panel' ]) || !(s in [ 'on', 'off' ]))
				return { error: 'invalid arguments' };
			return kv(run(`${CORE} profile_set ${slug} ${p} ${s}`));
		}
	},

	profile_grant: {
		args: { slug: 'slug', minutes: 'minutes' },
		call: function(request) {
			let slug = request.args.slug;
			let m = '' + request.args.minutes;
			if (!validSlug(slug))
				return { error: 'bad-slug' };
			if (!(m in [ '0', '1', '30', '60', '120', '480' ]))
				return { error: 'bad-value' };
			return kv(run(`${CORE} profile_grant ${slug} ${m}`));
		}
	},

	profile_delete: {
		args: { slug: 'slug' },
		call: function(request) {
			let slug = request.args.slug;
			if (!validSlug(slug))
				return { error: 'bad-slug' };
			return kv(run(`${CORE} profile_delete ${slug}`));
		}
	},

	history: {
		call: function(request) {
			let out = trim(run(CORE + ' history'));
			return { lines: filter(split(out, '\n'), function(l) { return length(trim(l)) > 0; }) };
		}
	}
};

return { 'agent-switch': methods };
