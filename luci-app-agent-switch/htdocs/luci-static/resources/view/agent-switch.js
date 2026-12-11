'use strict';
'require view';
'require rpc';
'require poll';

// Agent Switch — router-only AI agent access control panel.
// Default DRY-RUN for the master switches; mode=test acts for real
// only on the disposable agenttest profile (Tailscale stays
// simulated). Phase 3 per-agent profiles below are REAL in every
// mode. Bilingual EN/FA; OpenWrt/LuCI language is not changed.

var callStatus = rpc.declare({
	object: 'agent-switch', method: 'status', expect: { '': {} }
});
var callChecklist = rpc.declare({
	object: 'agent-switch', method: 'checklist', expect: { '': {} }
});
var callSet = rpc.declare({
	object: 'agent-switch', method: 'set', params: [ 'path', 'state' ]
});
var callMaster = rpc.declare({
	object: 'agent-switch', method: 'master', params: [ 'state' ]
});
var callSetting = rpc.declare({
	object: 'agent-switch', method: 'setting', params: [ 'key', 'value' ],
	expect: { '': {} }
});
var callGrant = rpc.declare({
	object: 'agent-switch', method: 'grant', params: [ 'minutes' ],
	expect: { '': {} }
});
var callBaseline = rpc.declare({
	object: 'agent-switch', method: 'baseline', expect: { '': {} }
});
var callHistory = rpc.declare({
	object: 'agent-switch', method: 'history', expect: { lines: [] }
});
var callProfiles = rpc.declare({
	object: 'agent-switch', method: 'profiles', expect: { '': {} }
});
var callProfileCreate = rpc.declare({
	object: 'agent-switch', method: 'profile_create',
	params: [ 'slug', 'level', 'pubkey', 'minutes' ], expect: { '': {} }
});
var callProfileSet = rpc.declare({
	object: 'agent-switch', method: 'profile_set',
	params: [ 'slug', 'path', 'state' ], expect: { '': {} }
});
var callProfileGrant = rpc.declare({
	object: 'agent-switch', method: 'profile_grant',
	params: [ 'slug', 'minutes' ], expect: { '': {} }
});
var callProfileDelete = rpc.declare({
	object: 'agent-switch', method: 'profile_delete',
	params: [ 'slug' ], expect: { '': {} }
});

var CSS = [
	'.as-wrap{max-width:640px;margin:0 auto}',
	'.as-card{border:1px solid rgba(128,128,128,.35);border-radius:16px;padding:14px 16px;margin-bottom:10px}',
	'.as-head{display:flex;justify-content:space-between;align-items:flex-start;gap:10px}',
	'.as-title{font-size:19px;font-weight:800}',
	'.as-sub{font-size:12.5px;opacity:.75;margin-top:3px;line-height:1.6}',
	'.as-dry{display:inline-block;background:rgba(217,119,6,.15);color:#d97706;border:1px solid rgba(217,119,6,.5);border-radius:999px;padding:2px 10px;font-size:11.5px;font-weight:800;margin-top:7px}',
	'.as-lang{display:flex;border:1px solid rgba(128,128,128,.4);border-radius:999px;overflow:hidden;flex:none}',
	'.as-lang button{border:0;background:transparent;padding:5px 11px;font-size:12px;font-weight:700;cursor:pointer;color:inherit}',
	'.as-lang button.on{background:#16a34a;color:#fff}',
	'.as-master{border:1.5px solid #16a34a}',
	'.as-row{display:flex;align-items:center;gap:12px;padding:11px 2px;border-bottom:1px solid rgba(128,128,128,.25)}',
	'.as-row:last-child{border-bottom:0}',
	'.as-ic{width:38px;height:38px;border-radius:11px;background:rgba(22,163,74,.14);display:flex;align-items:center;justify-content:center;flex:none;color:#16a34a}',
	'.as-ic svg{width:20px;height:20px}',
	'.as-grow{flex:1;min-width:0}',
	'.as-name{font-weight:700;font-size:14.5px}',
	'.as-desc{font-size:12px;opacity:.75;margin-top:2px;line-height:1.5}',
	'.as-dot{width:8px;height:8px;border-radius:50%;background:#22c55e;flex:none}',
	'.as-dot.off{background:#9ca3af}',
	'.as-st{font-size:11.5px;font-weight:700;color:#16a34a;flex:none}',
	'.as-st.off{opacity:.6;color:inherit}',
	'.as-sw{width:50px;height:29px;border-radius:999px;border:0;background:#c7ccd4;position:relative;cursor:pointer;flex:none}',
	'.as-sw::after{content:"";position:absolute;top:3px;inset-inline-start:3px;width:23px;height:23px;border-radius:50%;background:#fff;transition:transform .2s}',
	'.as-sw.on{background:#16a34a}',
	'.as-sw.on::after{transform:translateX(21px)}',
	'[dir="rtl"] .as-sw.on::after{transform:translateX(-21px)}',
	'.as-sum{border-radius:12px;padding:10px 14px;font-size:13px;font-weight:700;text-align:center;margin-bottom:10px;background:rgba(22,163,74,.14);color:#15803d;border:1px solid rgba(22,163,74,.35)}',
	'.as-sum.cut{background:rgba(220,38,38,.1);color:#b91c1c;border-color:rgba(220,38,38,.3)}',
	'.as-sec{font-size:13px;font-weight:800;margin:2px 0 8px}',
	'.as-chips{display:flex;gap:7px;flex-wrap:wrap}',
	'.as-chip{border:1px solid rgba(128,128,128,.4);background:transparent;color:inherit;border-radius:999px;padding:6px 13px;font-size:12.5px;font-weight:600;cursor:pointer}',
	'.as-chip.on{background:#16a34a;border-color:#16a34a;color:#fff}',
	'.as-kill{border:1px solid rgba(220,38,38,.45);color:#b91c1c;background:rgba(220,38,38,.08);border-radius:999px;padding:6px 13px;font-size:12.5px;font-weight:700;cursor:pointer;flex:none}',
	'.as-score{display:flex;align-items:center;gap:12px;margin-bottom:8px}',
	'.as-ring{width:54px;height:54px;border-radius:50%;display:flex;align-items:center;justify-content:center;font-weight:800;font-size:15px;color:#15803d;flex:none}',
	'.as-ring i{width:42px;height:42px;border-radius:50%;background:var(--background-color-high,#fff);display:flex;align-items:center;justify-content:center;font-style:normal}',
	'.as-check{display:flex;gap:9px;align-items:center;font-size:13px;padding:5px 0}',
	'.as-ok{color:#16a34a;font-weight:800}',
	'.as-warn{color:#d97706;font-weight:800}',
	'.as-hist{font-family:monospace;font-size:11.5px;opacity:.8;line-height:1.8;direction:ltr;text-align:left}',
	'.as-btn{border:1px solid rgba(22,163,74,.55);color:#15803d;background:rgba(22,163,74,.1);border-radius:999px;padding:7px 14px;font-size:12.5px;font-weight:700;cursor:pointer;margin-top:9px}',
	'.as-base{font-size:12px;opacity:.8;margin-top:7px;line-height:1.6}',
	'.as-agent{border:1px solid rgba(128,128,128,.3);border-radius:13px;padding:11px 13px;margin-bottom:9px}',
	'.as-badge{display:inline-block;background:rgba(22,163,74,.14);color:#15803d;border:1px solid rgba(22,163,74,.4);border-radius:999px;padding:1px 9px;font-size:11px;font-weight:800;margin-inline-start:8px;vertical-align:middle}',
	'.as-form{border-top:1px solid rgba(128,128,128,.3);margin-top:11px;padding-top:11px}',
	'.as-label{display:block;font-size:12.5px;font-weight:700;margin:11px 0 5px}',
	'.as-input{width:100%;box-sizing:border-box;border:1px solid rgba(128,128,128,.45);border-radius:10px;padding:8px 10px;font-size:13px;background:transparent;color:inherit}',
	'.as-pubkey{font-family:monospace;font-size:11.5px;direction:ltr;text-align:left;resize:vertical}',
	'.as-warnbox{border:1px solid rgba(217,119,6,.55);background:rgba(217,119,6,.12);color:#b45309;border-radius:11px;padding:9px 12px;font-size:12.5px;line-height:1.7;margin-top:11px}',
	'.as-formbtns{display:flex;gap:8px;align-items:center;margin-top:6px}'
].join('\n');

var ICONS = {
	master: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M12 3l7 3v5c0 4.5-3 8.5-7 10-4-1.5-7-5.5-7-10V6z"/><path d="M9 12l2 2 4-4"/></svg>',
	ssh: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="8" cy="15" r="4.5"/><path d="M11.5 11.5L20 3M16 7l3 3M13.5 9.5l2.5 2.5"/></svg>',
	panel: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="8" r="4"/><path d="M4 21c1.5-4 4.5-6 8-6s6.5 2 8 6"/></svg>',
	tailscale: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c2.5 2.6 3.8 5.7 3.8 9S14.5 18.4 12 21c-2.5-2.6-3.8-5.7-3.8-9S9.5 5.6 12 3z"/></svg>',
	sess: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><rect x="3" y="4" width="18" height="14" rx="2"/><path d="M7 9l3 3-3 3M12.5 15H17"/></svg>',
	eye: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12z"/><circle cx="12" cy="12" r="3"/></svg>'
};

var T = {
	en: {
		title: 'Agent Switch — Router Edition',
		sub: 'Your AI assistant access, fully in your hands. Status is read live from this router.',
		dry: 'Dry-run mode — master switches record desired state only; agent profiles below are REAL',
		testMode: 'Test profile mode (agenttest) — master switches act on the test profile only; agent profiles below are REAL; Tailscale stays simulated',
		master: 'Master Switch — Full Cut', masterD: 'Cuts SSH key, panel user and tunnel together',
		ssh: 'SSH Key', sshD: 'Assistant terminal access to this router',
		panel: 'Panel User', panelD: 'Assistant LuCI account',
		tailscale: 'Tailscale Tunnel', tailscaleD: 'Remote access path to your home network', tailscaleSim: 'Remote access path (simulated in test mode)',
		sess: 'Active Sessions', sessD: 'Live SSH / LuCI sessions right now (estimate)', kill: 'Cut all',
		ro: 'Read-only Mode', roD: 'Assistant can look, but cannot change anything',
		online: 'Online', cut: 'Cut', on: 'On', offLabel: 'Off',
		sumOn: 'Agent access paths open: {n} of 3',
		sumCut: 'Agent fully cut — your router, your rules',
		temp: 'Temporary Access', tempD: 'Grant access for a limited time, then it cuts itself',
		off: 'Off', min: 'min', hour: 'hour', remaining: 'remaining',
		sec: 'Router Security Checklist', secSub: '{p} of {t} checks passed',
		c1: 'Root password is set', c2: 'SSH password login is off',
		c3: 'No unknown SSH keys', c3b: 'Unknown-key baseline not set yet',
		c4: 'LuCI HTTPS is enabled', c5: 'No open ports to the internet',
		baselineBtn: 'Set key baseline',
		baselineResetBtn: 'Re-set key baseline',
		baselineInfo: 'Key baseline set on {d} · {n} trusted key(s)',
		baselineLegacy: 'Old comment-only baseline — please re-set it so keys are checked by fingerprint, not just by name.',
		baselineConfirm: 'Record the current SSH keys as trusted?\n\nCurrent keys: {keys}\n\nOnly key names are stored. No key is added or removed, and access does not change. Later, any new unknown key will warn here.',
		hist: 'Connect / disconnect history',
		agents: 'Agents', agentsD: 'Per-agent profiles ({n} of 8). These are REAL in every mode: each agent gets its own user, panel login and optional SSH key, and you can cut or delete it here.',
		noAgents: 'No agent profiles yet. Add your first agent below.',
		addAgent: 'Add Agent', agentName: 'Agent name',
		agentNameHint: 'Lowercase letters, digits and hyphens, 2–24 characters (e.g. my-agent). The user will be agent-<name>.',
		level: 'Panel access level',
		level_readonly: 'Read-only',
		level_readonly_d: 'Can view status in LuCI, cannot change anything. No write access at all.',
		level_limited: 'Limited',
		level_limited_d: 'Can view status and change DHCP/DNS settings in LuCI. No interface, firewall or system access.',
		level_full: 'Full',
		level_full_d: 'Can change interfaces, wireless and firewall rules in LuCI (can disrupt the network or open ports). Still never this panel, SSH keys, cron, packages or flashing.',
		pubkey: 'SSH public key (optional)',
		pubkeyHint: 'Paste one public key line (ssh-ed25519 / ssh-rsa / ecdsa). Leave empty for panel-only access. Never paste a private key.',
		sshWarn: 'Warning: an SSH key means a root terminal on this router, whatever the level above says. The level controls the LuCI panel only. Only add a key for an agent you fully trust, and cut it here the moment you stop trusting it.',
		duration: 'Temporary access duration',
		durationNone: 'No timer (stays as set)',
		passwdNote: 'The panel password starts locked. After creating, set it yourself over SSH with: passwd agent-<name>. Never give an agent your root password.',
		create: 'Create agent', cancel: 'Cancel', del: 'Delete',
		deleteConfirm: 'Delete agent {slug} completely?\n\nIts user ({user}), panel login and SSH key line are removed. Nothing else is touched.',
		agentSshD: 'This agent\'s SSH key (root terminal). Cutting it also closes established SSH sessions; reconnect is rejected until you turn it back on.',
		agentPanelD: 'This agent\'s LuCI account',
		noKey: 'No SSH key for this agent (panel only)',
		created: 'created', err: 'Error',
		createdNote: 'Agent created: {user}\n\nIts panel password is locked. Set it yourself over SSH:\npasswd {user}\n\nNever give an agent your root password.'
	},
	fa: {
		title: 'Agent Switch — نسخه روتر',
		sub: 'دسترسی دستیار هوش مصنوعی، کاملاً دست خودت. وضعیت زنده از همین روتر خونده می‌شه.',
		dry: 'حالت آزمایشی — کلیدهای اصلی فقط وضعیت مطلوب رو ثبت می‌کنن؛ پروفایل‌های دستیار پایین صفحه واقعی‌ان',
		testMode: 'حالت پروفایل تست (agenttest) — کلیدهای اصلی فقط روی پروفایل تست عمل می‌کنن؛ پروفایل‌های دستیار پایین صفحه واقعی‌ان؛ Tailscale شبیه‌سازی می‌مونه',
		master: 'کلید اصلی — قطع کامل', masterD: 'کلید SSH، کاربر پنل و تونل با هم قطع می‌شن',
		ssh: 'کلید SSH', sshD: 'دسترسی ترمینال دستیار به این روتر',
		panel: 'کاربر پنل', panelD: 'حساب LuCI دستیار',
		tailscale: 'تونل Tailscale', tailscaleD: 'مسیر دسترسی از راه دور به شبکه خانه', tailscaleSim: 'مسیر دسترسی از راه دور (در حالت تست شبیه‌سازی)',
		sess: 'جلسه‌های فعال', sessD: 'جلسه‌های زنده SSH و LuCI در همین لحظه (تخمینی)', kill: 'قطع همه',
		ro: 'حالت فقط‌خواندنی', roD: 'دستیار می‌تونه ببینه، ولی چیزی رو تغییر نمی‌ده',
		online: 'آنلاین', cut: 'قطع', on: 'روشن', offLabel: 'خاموش',
		sumOn: 'مسیرهای دسترسی دستیار بازه: {n} از ۳',
		sumCut: 'دستیار کاملاً قطع شد — روتر تو، قانون تو',
		temp: 'دسترسی موقت', tempD: 'برای مدت محدود وصل کن، بعدش خودش قطع می‌شه',
		off: 'خاموش', min: 'دقیقه', hour: 'ساعت', remaining: 'باقی مانده',
		sec: 'چک‌لیست امنیتی روتر', secSub: '{p} از {t} بررسی قبول شد',
		c1: 'رمز root تنظیم شده', c2: 'ورود SSH با رمز خاموشه',
		c3: 'کلید SSH ناشناس نیست', c3b: 'مبنای کلیدهای مجاز هنوز تنظیم نشده',
		c4: 'HTTPS پنل LuCI فعاله', c5: 'پورتی به اینترنت باز نیست',
		baselineBtn: 'ثبت خط مبنای کلیدها',
		baselineResetBtn: 'ثبت دوباره خط مبنای کلیدها',
		baselineInfo: 'خط مبنای کلیدها در {d} ثبت شده · {n} کلید مورد اعتماد',
		baselineLegacy: 'خط مبنای قدیمی فقط بر اساس اسم کلیده — دوباره ثبتش کن تا کلیدها با اثر انگشت بررسی بشن، نه فقط اسم.',
		baselineConfirm: 'کلیدهای SSH فعلی به‌عنوان مورد اعتماد ثبت بشن؟\n\nکلیدهای فعلی: {keys}\n\nفقط اسم کلیدها ذخیره می‌شه. هیچ کلیدی اضافه یا حذف نمی‌شه و دسترسی کسی عوض نمی‌شه. بعد از این، هر کلید ناشناس جدید اینجا هشدار می‌ده.',
		hist: 'تاریخچه قطع و وصل',
		agents: 'دستیارها', agentsD: 'پروفایل جدا برای هر دستیار ({n} از ۸). این‌ها در همه حالت‌ها واقعی‌ان: هر دستیار کاربر، ورود پنل و کلید SSH اختیاری خودش رو داره و از همین‌جا می‌تونی قطع یا حذفش کنی.',
		noAgents: 'هنوز پروفایل دستیاری نیست. اولین دستیار رو پایین اضافه کن.',
		addAgent: 'افزودن دستیار', agentName: 'اسم دستیار',
		agentNameHint: 'حروف کوچک انگلیسی، عدد و خط تیره، ۲ تا ۲۴ حرف (مثلاً my-agent). اسم کاربر می‌شه agent-<name>.',
		level: 'سطح دسترسی پنل',
		level_readonly: 'فقط‌خواندنی',
		level_readonly_d: 'فقط می‌تونه وضعیت رو در LuCI ببینه و هیچ چیزی رو تغییر نمی‌ده. اصلاً دسترسی نوشتن نداره.',
		level_limited: 'محدود',
		level_limited_d: 'می‌تونه وضعیت رو ببینه و تنظیمات DHCP و DNS رو در LuCI تغییر بده. به اینترفیس، فایروال و سیستم دسترسی نداره.',
		level_full: 'کامل',
		level_full_d: 'می‌تونه اینترفیس‌ها، وایرلس و قوانین فایروال رو در LuCI تغییر بده (می‌تونه شبکه رو مختل یا پورت باز کنه). ولی هرگز به این پنل، کلیدهای SSH، کرون، نصب پکیج یا فلش دسترسی نداره.',
		pubkey: 'کلید عمومی SSH (اختیاری)',
		pubkeyHint: 'یک خط کلید عمومی بچسبون (ssh-ed25519 / ssh-rsa / ecdsa). برای دسترسی فقط‌پنل خالی بذار. هرگز کلید خصوصی نچسبون.',
		sshWarn: 'هشدار: کلید SSH یعنی ترمینال root روی این روتر، هر سطحی که بالا انتخاب کرده باشی. سطح فقط پنل LuCI رو کنترل می‌کنه. فقط برای دستیاری کلید بذار که کاملاً بهش اعتماد داری و هر وقت اعتماد تموم شد از همین‌جا قطعش کن.',
		duration: 'مدت دسترسی موقت',
		durationNone: 'بدون تایمر (همین‌طور می‌مونه)',
		passwdNote: 'رمز پنل اول قفله. بعد از ساختن، خودت با SSH تنظیمش کن: passwd agent-<name>. هرگز رمز root رو به هیچ دستیاری نده.',
		create: 'ساختن دستیار', cancel: 'لغو', del: 'حذف',
		deleteConfirm: 'دستیار {slug} کامل حذف بشه؟\n\nکاربرش ({user})، ورود پنل و خط کلید SSH اش حذف می‌شن. به هیچ چیز دیگه‌ای دست نمی‌خوره.',
		agentSshD: 'کلید SSH این دستیار (ترمینال root). قطع کردنش جلسه‌های برقرار SSH رو هم می‌بنده و تا دوباره روشنش نکنی، وصل شدن دوباره رد می‌شه.',
		agentPanelD: 'حساب LuCI این دستیار',
		noKey: 'این دستیار کلید SSH نداره (فقط پنل)',
		created: 'ساخته شد', err: 'خطا',
		createdNote: 'دستیار ساخته شد: {user}\n\nرمز پنلش قفله. خودت با SSH تنظیمش کن:\npasswd {user}\n\nهرگز رمز root رو به هیچ دستیاری نده.'
	}
};

return view.extend({
	load: function() {
		return Promise.all([ callStatus(), callChecklist(), callHistory(), callProfiles() ]);
	},

	refresh: function() {
		var self = this;
		return Promise.all([ callStatus(), callChecklist(), callHistory(), callProfiles() ])
			.then(function(data) {
				self.status = data[0] || {};
				self.checklist = data[1] || {};
				self.history = data[2] || [];
				self.profiles = data[3] || {};
				self.update();
			});
	},

	icon: function(name) {
		var span = E('span', { 'class': 'as-ic' });
		span.innerHTML = ICONS[name];
		return span;
	},

	toggleRow: function(key, icon, name, desc, on, handler, labels) {
		var t = T[this.lang];
		return E('div', { 'class': 'as-row' }, [
			this.icon(icon),
			E('div', { 'class': 'as-grow' }, [
				E('div', { 'class': 'as-name' }, [ name ]),
				E('div', { 'class': 'as-desc' }, [ desc ])
			]),
			E('span', { 'class': 'as-dot' + (on ? '' : ' off') }),
			E('span', { 'class': 'as-st' + (on ? '' : ' off') }, [ labels ? (on ? labels[0] : labels[1]) : (on ? t.online : t.cut) ]),
			E('button', {
				'class': 'as-sw' + (on ? ' on' : ''),
				'click': handler
			}, [])
		]);
	},

	buildAgents: function(t) {
		var self = this;
		var pr = this.profiles || {};
		var slugs = (pr.profiles_list || '').trim().split(/\s+/)
			.filter(function(s) { return s.length > 0; });
		var fs = this.formState;

		function check(res) {
			if (res && res.error) {
				window.alert(t.err + ': ' + res.error);
				return false;
			}
			return true;
		}
		function levelLabel(level) {
			return t['level_' + level] || level;
		}

		var cards = slugs.map(function(slug) {
			var p = function(k) { return pr['profile_' + slug + '_' + k]; };
			var level = p('level') || 'readonly';
			var sshOn = p('ssh_actual') === 'on';
			var panelOn = p('panel_actual') === 'on';
			var hasKey = p('has_key') === '1';
			var remaining = parseInt(p('grant_remaining') || '0', 10);
			var bucket = remaining <= 0 ? '0'
				: remaining <= 1800 ? '30'
				: remaining <= 3600 ? '60'
				: remaining <= 7200 ? '120' : '480';
			var grantChips = [ [ '0', t.off ], [ '30', '30 ' + t.min ],
				[ '60', '1 ' + t.hour ], [ '120', '2 ' + t.hour ],
				[ '480', '8 ' + t.hour ] ].map(function(c) {
				return E('button', {
					'class': 'as-chip' + (bucket === c[0] ? ' on' : ''),
					'click': function() {
						callProfileGrant(slug, c[0]).then(function(res) {
							check(res);
							return self.refresh();
						});
					}
				}, [ c[1] ]);
			});
			var created = parseInt(p('created_at') || '0', 10);
			var createdTxt = created > 0
				? ' · ' + t.created + ' ' +
					new Date(created * 1000).toLocaleDateString()
				: '';

			return E('div', { 'class': 'as-agent' }, [
				E('div', { 'class': 'as-head' }, [
					E('div', {}, [
						E('span', { 'class': 'as-name' }, [ slug ]),
						E('span', { 'class': 'as-badge' }, [ levelLabel(level) ]),
						E('div', { 'class': 'as-desc' },
							[ (p('username') || ('agent-' + slug)) + createdTxt ])
					]),
					E('button', {
						'class': 'as-kill',
						'click': function() {
							if (!window.confirm(t.deleteConfirm
								.replace('{slug}', slug)
								.replace('{user}', p('username') || ('agent-' + slug))))
								return;
							callProfileDelete(slug).then(function(res) {
								check(res);
								return self.refresh();
							});
						}
					}, [ t.del ])
				]),
				self.toggleRow('ssh', 'ssh', t.ssh,
					hasKey ? t.agentSshD : t.noKey, sshOn, function() {
						if (!hasKey) {
							window.alert(t.noKey);
							return;
						}
						callProfileSet(slug, 'ssh', sshOn ? 'off' : 'on')
							.then(function(res) {
								check(res);
								return self.refresh();
							});
					}),
				self.toggleRow('panel', 'panel', t.panel, t.agentPanelD,
					panelOn, function() {
						callProfileSet(slug, 'panel', panelOn ? 'off' : 'on')
							.then(function(res) {
								check(res);
								return self.refresh();
							});
					}),
				E('div', { 'class': 'as-desc', 'style': 'margin:8px 0 7px' }, [
					t.temp + (remaining > 0
						? ' · ' + Math.ceil(remaining / 60) + ' ' + t.min +
							' ' + t.remaining
						: '')
				]),
				E('div', { 'class': 'as-chips' }, grantChips)
			]);
		});

		var children = [
			E('div', { 'class': 'as-sec' }, [ t.agents ]),
			E('div', { 'class': 'as-desc', 'style': 'margin-bottom:9px' },
				[ t.agentsD.replace('{n}', String(slugs.length)) ])
		];
		if (slugs.length === 0)
			children.push(E('div', { 'class': 'as-desc' }, [ t.noAgents ]));
		children = children.concat(cards);

		if (!this.wizardOpen) {
			children.push(E('button', {
				'class': 'as-btn',
				'click': function() {
					self.wizardOpen = true;
					self.update();
				}
			}, [ t.addAgent ]));
			return E('div', { 'class': 'as-card' }, children);
		}

		// Wizard form. Values live in this.formState (updated on every
		// input event) and polling pauses while the form is open, so a
		// refresh can never wipe what the owner is typing.
		var levelOptions = [ 'readonly', 'limited', 'full' ].map(function(l) {
			var attrs = { 'value': l };
			if (fs.level === l)
				attrs.selected = 'selected';
			return E('option', attrs, [ levelLabel(l) ]);
		});
		var durationOptions = [ [ '0', t.durationNone ],
			[ '30', '30 ' + t.min ], [ '60', '1 ' + t.hour ],
			[ '120', '2 ' + t.hour ], [ '480', '8 ' + t.hour ] ]
			.map(function(c) {
				var attrs = { 'value': c[0] };
				if (fs.duration === c[0])
					attrs.selected = 'selected';
				return E('option', attrs, [ c[1] ]);
			});

		children.push(E('div', { 'class': 'as-form' }, [
			E('div', { 'class': 'as-sec' }, [ t.addAgent ]),
			E('label', { 'class': 'as-label' }, [ t.agentName ]),
			E('input', {
				'class': 'as-input', 'type': 'text', 'value': fs.slug,
				'placeholder': 'my-agent', 'autocomplete': 'off',
				'input': function(ev) { fs.slug = ev.target.value; }
			}),
			E('div', { 'class': 'as-desc' }, [ t.agentNameHint ]),
			E('label', { 'class': 'as-label' }, [ t.level ]),
			E('select', {
				'class': 'as-input',
				'change': function(ev) {
					fs.level = ev.target.value;
					self.update();
				}
			}, levelOptions),
			E('div', { 'class': 'as-desc' }, [ t['level_' + fs.level + '_d'] ]),
			E('label', { 'class': 'as-label' }, [ t.pubkey ]),
			E('textarea', {
				'class': 'as-input as-pubkey', 'rows': '3',
				'placeholder': 'ssh-ed25519 AAAA…',
				'input': function(ev) { fs.pubkey = ev.target.value; }
			}, [ fs.pubkey ]),
			E('div', { 'class': 'as-desc' }, [ t.pubkeyHint ]),
			E('div', { 'class': 'as-warnbox' }, [ t.sshWarn ]),
			E('label', { 'class': 'as-label' }, [ t.duration ]),
			E('select', {
				'class': 'as-input',
				'change': function(ev) { fs.duration = ev.target.value; }
			}, durationOptions),
			E('div', { 'class': 'as-desc' }, [ t.passwdNote ]),
			E('div', { 'class': 'as-formbtns' }, [
				E('button', {
					'class': 'as-btn',
					'click': function() {
						var slug = (fs.slug || '').trim();
						var pubkey = (fs.pubkey || '').trim();
						if (!/^[a-z0-9][a-z0-9-]{1,23}$/.test(slug) ||
						    [ 'muse', 'hatch', 'root', 'agenttest', 'admin',
						      'agent-switch', 'settings', 'state', 'profile' ]
							.indexOf(slug) >= 0) {
							window.alert(t.err + ': bad-slug\n' + t.agentNameHint);
							return;
						}
						// Duration is passed into create itself, so
						// the timer exists from the first moment
						// (no fail-open window between two calls).
						callProfileCreate(slug, fs.level, pubkey, fs.duration)
							.then(function(res) {
								if (!check(res))
									return self.refresh();
								self.formState = { slug: '', level: 'readonly',
									pubkey: '', duration: '0' };
								self.wizardOpen = false;
								window.alert(t.createdNote
									.replace('{user}', 'agent-' + slug));
								return self.refresh();
							});
					}
				}, [ t.create ]),
				E('button', {
					'class': 'as-chip',
					'click': function() {
						self.wizardOpen = false;
						self.update();
					}
				}, [ t.cancel ])
			])
		]));
		return E('div', { 'class': 'as-card' }, children);
	},

	update: function() {
		var self = this;
		var st = this.status || {};
		var cl = this.checklist || {};
		this.lang = (st.language === 'fa') ? 'fa' : 'en';
		var t = T[this.lang];

		var testMode = st.mode === 'test';
		var paths = {
			ssh: testMode ? st.ssh_actual === 'on' : st.ssh_desired === 'on',
			panel: testMode ? st.panel_actual === 'on' : st.panel_desired === 'on',
			tailscale: st.tailscale_desired === 'on'
		};
		var n = (paths.ssh ? 1 : 0) + (paths.panel ? 1 : 0) + (paths.tailscale ? 1 : 0);
		var masterOn = st.master_desired === 'on';

		function setPath(path) {
			return function() {
				callSet(path, paths[path] ? 'off' : 'on')
					.then(function() { return self.refresh(); });
			};
		}

		var langBtn = function(code, label) {
			return E('button', {
				'class': self.lang === code ? 'on' : '',
				'click': function() {
					callSetting('language', code)
						.then(function() { return self.refresh(); });
				}
			}, [ label ]);
		};

		var chips = [ [ '0', t.off ], [ '30', '30 ' + t.min ],
			[ '60', '1 ' + t.hour ], [ '120', '2 ' + t.hour ],
			[ '480', '8 ' + t.hour ] ].map(function(c) {
			return E('button', {
				'class': 'as-chip' + (String(st.grant_minutes || '0') === c[0] ? ' on' : ''),
				'click': function() {
					callGrant(c[0]).then(function() { return self.refresh(); });
				}
			}, [ c[1] ]);
		});

		var remaining = parseInt(st.grant_remaining || '0', 10);
		var tempNote = remaining > 0
			? ' · ' + Math.ceil(remaining / 60) + ' ' + t.min + ' ' + t.remaining
			: '';

		var score = parseInt(cl.score || '0', 10);
		var checks = [
			[ cl.root_password === '1', t.c1 ],
			[ cl.ssh_password_off === '1', t.c2 ],
			[ cl.unknown_keys === 'none',
			  cl.unknown_keys === 'baseline_not_set' ? t.c3b : t.c3 ],
			[ cl.luci_https === '1', t.c4 ],
			[ cl.wan_open_ports === '0', t.c5 ]
		];

		var hist = (this.history || []).slice(-10).reverse();

		var nodes = [
			E('div', { 'class': 'as-card' }, [
				E('div', { 'class': 'as-head' }, [
					E('div', {}, [
						E('div', { 'class': 'as-title' }, [ t.title ]),
						E('div', { 'class': 'as-sub' }, [ t.sub ]),
						E('span', { 'class': 'as-dry' }, [ testMode ? t.testMode : t.dry ])
					]),
					E('div', { 'class': 'as-lang' }, [
						langBtn('en', 'EN'), langBtn('fa', 'فا')
					])
				])
			]),
			E('div', { 'class': 'as-card as-master' }, [
				this.toggleRow('master', 'master', t.master, t.masterD, masterOn,
					function() {
						callMaster(masterOn ? 'off' : 'on')
							.then(function() { return self.refresh(); });
					})
			]),
			E('div', { 'class': 'as-card' }, [
				this.toggleRow('ssh', 'ssh', t.ssh, t.sshD, paths.ssh, setPath('ssh')),
				this.toggleRow('panel', 'panel', t.panel, t.panelD, paths.panel, setPath('panel')),
				this.toggleRow('tailscale', 'tailscale', t.tailscale, testMode ? t.tailscaleSim : t.tailscaleD,
					paths.tailscale, setPath('tailscale')),
				E('div', { 'class': 'as-row' }, [
					this.icon('sess'),
					E('div', { 'class': 'as-grow' }, [
						E('div', { 'class': 'as-name' },
							[ t.sess + ' · ' + (st.sessions || '0') ]),
						E('div', { 'class': 'as-desc' }, [ t.sessD ])
					]),
					E('button', {
						'class': 'as-kill',
						'click': function() {
							// Master cut (real for test profile in test mode).
							callMaster('off').then(function() { return self.refresh(); });
						}
					}, [ t.kill ])
				]),
				this.toggleRow('readonly', 'eye', t.ro, t.roD, st.readonly === '1',
					function() {
						callSetting('readonly', st.readonly === '1' ? '0' : '1')
							.then(function() { return self.refresh(); });
					}, [ t.on, t.offLabel ])
			]),
			E('div', { 'class': 'as-sum' + (n === 0 ? ' cut' : '') }, [
				n === 0 ? t.sumCut : t.sumOn.replace('{n}', String(n))
			]),
			this.buildAgents(t),
			E('div', { 'class': 'as-card' }, [
				E('div', { 'class': 'as-sec' }, [ t.temp ]),
				E('div', { 'class': 'as-desc', 'style': 'margin-bottom:9px' },
					[ t.tempD + tempNote ]),
				E('div', { 'class': 'as-chips' }, chips)
			]),
			E('div', { 'class': 'as-card' }, [
				E('div', { 'class': 'as-score' }, [
					E('div', {
						'class': 'as-ring',
						'style': 'background:conic-gradient(#16a34a 0 ' + score +
							'%,rgba(128,128,128,.3) ' + score + '% 100%)'
					}, [ E('i', {}, [ String(score) ]) ]),
					E('div', {}, [
						E('div', { 'class': 'as-sec', 'style': 'margin:0' }, [ t.sec ]),
						E('div', { 'class': 'as-desc' }, [
							t.secSub.replace('{p}', cl.checklist_pass || '0')
								.replace('{t}', cl.checklist_total || '0')
						])
					])
				])
			].concat(checks.map(function(c) {
				return E('div', { 'class': 'as-check' }, [
					E('span', { 'class': c[0] ? 'as-ok' : 'as-warn' },
						[ c[0] ? '✓' : '!' ]),
					c[1]
				]);
			})).concat([
				cl.baseline_set === '1'
					? E('div', { 'class': 'as-base' }, [
						t.baselineInfo
							.replace('{d}', cl.baseline_set_at || '')
							.replace('{n}', cl.baseline_key_count || '0') +
						(cl.baseline_legacy === '1' ? ' ' + t.baselineLegacy : '')
					])
					: E('div', {}),
				E('button', {
					'class': 'as-btn',
					'click': function() {
						var keys = (cl.authorized_keys_comments || '').trim();
						if (!window.confirm(t.baselineConfirm.replace('{keys}', keys || '—')))
							return;
						callBaseline().then(function() { return self.refresh(); });
					}
				}, [ cl.baseline_set === '1' ? t.baselineResetBtn : t.baselineBtn ])
			])),
			E('div', { 'class': 'as-card' }, [
				E('div', { 'class': 'as-sec' }, [ t.hist ]),
				E('div', { 'class': 'as-hist' },
					hist.map(function(l) { return E('div', {}, [ l ]); }))
			])
		];

		this.container.innerHTML = '';
		this.container.setAttribute('dir', this.lang === 'fa' ? 'rtl' : 'ltr');
		nodes.forEach(function(node) { self.container.appendChild(node); });
	},

	render: function(data) {
		this.status = data[0] || {};
		this.checklist = data[1] || {};
		this.history = data[2] || [];
		this.profiles = data[3] || {};
		this.wizardOpen = false;
		this.formState = { slug: '', level: 'readonly', pubkey: '', duration: '0' };
		this.lang = (this.status.language === 'fa') ? 'fa' : 'en';
		this.container = E('div', { 'class': 'as-wrap' });
		var root = E('div', {}, [
			E('style', {}, [ CSS ]),
			this.container
		]);
		this.update();
		var self = this;
		poll.add(function() {
			// Never re-render under the owner's fingers in the wizard.
			if (self.wizardOpen)
				return Promise.resolve();
			return self.refresh();
		}, 10);
		return root;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
