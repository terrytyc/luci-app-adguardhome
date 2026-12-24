// SPDX-License-Identifier: Apache-2.0

'use strict';

'require adguardhome.operation as operation';
'require dom';
'require form';
'require poll';
'require rpc';
'require ui';
'require view';

const CORE_SECTION_NAME = 'config';
const LUCI_SECTION_NAME = 'luci';

const DEFAULT_WORK_DIR = '/etc/AdGuardHome';
const DEFAULT_MEMORY_WRITEBACK_INTERVAL = 60;
const MAX_MEMORY_WRITEBACK_INTERVAL = 10080;
const MAX_WORK_DIR_LENGTH = 4040;
const MAX_WORK_DIR_COMPONENT_LENGTH = 255;

const POLL_INTERVAL = 10;
const SAFE_PATH_RE = /^\/[A-Za-z0-9_./+@%:,=-]+$/;
const USERNAME_RE = /^[A-Za-z0-9][A-Za-z0-9._@+-]{0,63}$/;

const callGetOverview = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_overview',
	params: [ 'poll' ],
	expect: { '': { status: {}, config: {} } },
	reject: true,
});

const callGetVersions = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_version',
	expect: { '': { version: null, plugin_version: null } },
});

const callGetSettings = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_settings',
	expect: { '': {} },
	reject: true,
});

const callSetSettings = rpc.declare({
	object: 'luci.adguardhome',
	method: 'set_settings',
	params: [
		'enabled',
		'work_dir',
		'verbose',
		'redirect',
		'run_from_memory',
		'memory_writeback_interval',
		'revision',
		'force_restart',
		'passwall_sync',
	],
	expect: { '': {} },
	reject: true,
});

const callGetSettingsUpdate = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_settings_update',
	params: [ 'token' ],
	expect: { '': { state: '', ok: false, revision: '' } },
	reject: true,
});

const callMemoryWriteback = rpc.declare({
	object: 'luci.adguardhome',
	method: 'memory_writeback',
	params: [ 'revision' ],
	expect: { '': {} },
	reject: true,
});

const callGetMemoryWriteback = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_memory_writeback',
	params: [ 'token' ],
	expect: { '': { state: '', ok: false } },
	reject: true,
});

const callGetCredentials = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_credentials',
	expect: { '': { available: false, username: '', sha256: '' } },
	reject: true,
});

const callSetCredentials = rpc.declare({
	object: 'luci.adguardhome',
	method: 'set_credentials',
	params: [ 'username', 'password_hash', 'sha256' ],
	expect: { '': {} },
	reject: true,
});

const callGetYamlUpdate = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_yaml_update',
	params: [ 'token' ],
	expect: { '': { state: '', ok: false, sha256: '', restarted: false } },
	reject: true,
});

function errorMessage(error) {
	return String(error?.message ?? error ?? _('Unknown error'));
}

function uncertainSettingsUpdateError(message) {
	const error = new Error(message);
	error.settingsUpdateUncertain = true;
	return error;
}

function uncertainCredentialUpdateError(message) {
	const error = new Error(message);
	error.credentialUpdateUncertain = true;
	return error;
}

function uncertainMemoryWritebackError(message = _('The memory write-back outcome is unknown.')) {
	const error = new Error(message);
	error.memoryWritebackUncertain = true;
	return error;
}

function waitForYamlUpdate(token, scope) {
	return operation.waitForJob(callGetYamlUpdate, token, scope, {
		unknown: _('The credential update returned an unknown job state.'),
		unavailable: _('The credential update is still running, but its status is temporarily unavailable: %s. Do not submit it again; reload this page later.'),
		pending: _('The credential update is still running. Do not submit it again; reload this page later.'),
	}, uncertainCredentialUpdateError, operation.yamlChangeDelays);
}

function waitForSettingsUpdate(token, scope, forceRestart) {
	// A reused core can be ready in a few hundred milliseconds. Restart
	// has a longer mandatory stability window. Only poll for this one job.
	const delays = forceRestart ? [ 1000 ] : [ 200, 300, 500 ];
	// Add one status check around the usual restart completion time.
	// Keep the same total delay before falling back to normal polling.
	delays.push(1000, 600, 350, 350, 500, 600, 1000, 1000);
	return operation.waitForJob(callGetSettingsUpdate, token, scope, {
		unknown: _('The settings update returned an unknown job state.'),
		unavailable: _('The settings update is still running, but its status is temporarily unavailable: %s. Do not submit it again; reload this page later.'),
		pending: _('The settings update is still running. Do not submit it again; reload this page later.'),
	}, uncertainSettingsUpdateError, delays);
}

async function getOverview(scope, poll = false) {
	try {
		const result = await operation.requestActive(() => callGetOverview(poll), scope);
		const persistent = result?.status?.persistent_work_dir;
		const active = result?.status?.active_work_dir;
		const memory = result?.status?.memory_active;
		const persistentDir = typeof persistent === 'string' && validateWorkDir(null, persistent, true) === true
			? persistent : null;
		const verified = result?.status?.running === true && persistentDir != null &&
			typeof active === 'string' && validateWorkDir(null, active, true) === true &&
			typeof memory === 'boolean' && memory === (active !== persistentDir);
		return {
			status: {
				running: typeof result?.status?.running === 'boolean' ? result.status.running : null,
				pendingUci: result?.status?.pending_uci === true,
				monitorUnavailable: result?.status?.monitor_unavailable === true,
				querylogPaused: result?.status?.querylog_paused === true,
				memoryRequested: result?.status?.memory_requested === true,
				memoryActive: verified && memory,
				persistentDir,
				activeDir: verified ? active : null,
				dnsIntegration: result?.status?.passwall_pending === true ? 'passwall_pending'
					: [ 'ready', 'pending', 'none', 'disabled' ].includes(result?.status?.dns_integration)
					? result.status.dns_integration : 'unknown',
			},
			config: normalizeConfigInfo(result?.config),
		};
	} catch (error) {
		if (operation.isPageInactiveError(error))
			throw error;
		console.error('Unable to query the AdGuard Home overview:', error);
		return {
			status: { running: null, memoryRequested: false, memoryActive: false, dnsIntegration: 'unknown' },
			config: { dnsPort: null, web: null },
		};
	}
}

async function getVersions(scope) {
	try {
		const result = await operation.requestActive(callGetVersions, scope);
		return {
			// The localized label already names the field. Keep the version and build suffix.
			core: String(result?.version ?? '').trim().replace(/^AdGuard Home, version (?=v?\d)/, '') || _('Unknown'),
			plugin: String(result?.plugin_version ?? '').trim() || _('Unknown'),
		};
	} catch (error) {
		if (operation.isPageInactiveError(error))
			throw error;
		console.error('Unable to query AdGuard Home version:', error);
		return { core: _('Unknown'), plugin: _('Unknown') };
	}
}

function normalizePort(value) {
	if (typeof value !== 'number' && (typeof value !== 'string' || !/^[0-9]{1,5}$/.test(value)))
		return null;
	const port = Number(value);
	return Number.isInteger(port) && port >= 1 && port <= 65535 ? port : null;
}

function normalizeConfigInfo(result) {
	const dnsPort = normalizePort(result?.dns_port);
	const rawWeb = result?.web;
	let web = null;

	if (rawWeb && (rawWeb.scheme === 'http' || rawWeb.scheme === 'https')) {
		const port = normalizePort(rawWeb.port);
		const host = rawWeb.host ?? null;
		const httpHostIsValid = rawWeb.scheme === 'http' && host == null;
		const httpsHostIsValid = rawWeb.scheme === 'https' && typeof host === 'string' &&
			/^[A-Za-z0-9.-]+$/.test(host) && !host.includes('..');

		if (port != null && (httpHostIsValid || httpsHostIsValid))
			web = { scheme: rawWeb.scheme, host, port };
	}

	return { dnsPort, web };
}

function renderServiceStatus(running, querylogPaused) {
	if (running && querylogPaused)
		return E('span', { class: 'label warning' }, _('Running, query log protection paused. Reapply settings to recover.'));
	if (running == null)
		return E('span', {}, _('Unavailable'));
	return E('span', {
		style: `color: ${running
			? 'var(--success-color-high, var(--success, #2e7d32))'
			: 'var(--error-color-high, var(--danger, #c62828))'}; font-weight: bold`,
	}, running ? _('Running') : _('Not running'));
}

function renderStorageStatus(mode) {
	if (mode === 'unknown')
		return E('span', {}, _('Unavailable'));
	if (mode === 'memory')
		return E('span', { style: 'color: var(--success-color-high, var(--success, #2e7d32)); font-weight: bold' }, _('Memory'));
	if (mode === 'fallback')
		return E('span', { style: 'color: var(--warn-color-high, var(--warning, #b26a00)); font-weight: bold' }, _('Local storage (memory fallback)'));
	if (mode === 'pending')
		return E('span', {}, _('Memory (next start)'));
	return E('span', {}, _('Local storage'));
}

function renderDnsIntegration(status) {
	if (status === 'passwall_pending')
		return E('span', { class: 'label warning' }, _('PassWall direct DNS refresh pending. If this persists, reapply settings.'));
	return E('span', {}, status === 'ready' ? _('Ready')
		: status === 'pending' ? _('Not ready')
		: status === 'disabled' ? _('Disabled, DNS not managed')
		: status === 'none' ? _('Not required') : _('Unavailable'));
}

function buildManagementURL(endpoint) {
	if (!endpoint)
		return null;

	const url = new URL(window.location.href);
	url.protocol = `${endpoint.scheme}:`;
	url.username = '';
	url.password = '';
	if (endpoint.scheme === 'https') {
		const expectedHost = endpoint.host.toLowerCase().replace(/\.$/, '');
		try {
			url.hostname = endpoint.host;
		} catch (error) {
			return null;
		}
		const assignedHost = url.hostname.toLowerCase().replace(/\.$/, '');
		if (assignedHost !== expectedHost)
			return null;
	}
	url.port = String(endpoint.port);
	url.pathname = '/';
	url.search = '';
	url.hash = '';

	return url.toString();
}

function overviewDisplayValues({ status, config }) {
	return {
		running: status.running,
		pendingUci: status.pendingUci === true,
		monitorUnavailable: status.monitorUnavailable === true,
		querylogPaused: status.querylogPaused === true,
		storage: status.running == null || (status.running && !status.activeDir) ? 'unknown' : status.memoryActive ? 'memory'
			: status.memoryRequested ? (status.running ? 'fallback' : 'pending') : 'persistent',
		persistentDir: status.persistentDir ?? _('Unavailable'),
		activeDir: status.running === false ? _('Not running') : status.activeDir ?? _('Unavailable'),
		canWriteBack: status.running === true && status.memoryActive && status.memoryRequested,
		dnsPort: String(config.dnsPort ?? _('Unavailable')),
		dnsIntegration: status.dnsIntegration,
		management: status.running ? buildManagementURL(config.web) : null,
	};
}

function renderManagementLink(url) {
	if (!url) {
		return E('button', {
			class: 'cbi-button cbi-button-action adguardhome-action-button',
			type: 'button',
			disabled: 'disabled',
		}, _('Open Web Interface'));
	}

	return E('a', {
		class: 'cbi-button cbi-button-action adguardhome-action-button',
		href: url,
		target: '_blank',
		rel: 'noopener noreferrer',
		referrerpolicy: 'no-referrer',
	}, _('Open Web Interface'));
}

function validateWorkDir(_sectionId, value, saved = false) {
	if (value == null || value === '')
		return _('This field is required.');

	value = String(value);
	if (value.length > MAX_WORK_DIR_LENGTH)
		return _('Path must not exceed 4040 characters.');

	if (!value.startsWith('/'))
		return _('Path must be absolute.');

	if (value === '/')
		return _('The working directory must not be the filesystem root.');

	if (value.includes('//'))
		return _('Path must not contain repeated slashes.');

	if (value.endsWith('/'))
		return _('Path must not end with a slash.');

	if (!SAFE_PATH_RE.test(value))
		return _('Path contains characters that are unsafe for the current service script.');

	const segments = value.split('/');
	if (segments.some(segment => segment.length > MAX_WORK_DIR_COMPONENT_LENGTH))
		return _('Each path component must not exceed 255 characters.');
	if (segments.includes('.') || segments.includes('..'))
		return _('Path must not contain "." or ".." components.');

	if (/^\/(bin|boot|dev|etc|lib|lib64|mnt|overlay|proc|rom|root|run|sbin|sys|tmp|usr|var)$/.test(value) ||
	    /^\/(etc|tmp\/run|var\/run)\/luci-app-adguardhome-core(\/|$)/.test(value))
		return _('Choose a dedicated working directory, not a system directory.');

	if (saved !== true && /^\/(?:bin|boot|dev|lib|lib64|overlay|proc|rom|sbin|sys|usr|etc\/(?:config|init\.d|rc\.d|uci-defaults|ssl|acme|apk|hotplug\.d)|root\/\.luci-app-adguardhome)(?:\/|$)/.test(value))
		return _('Choose a dedicated working directory, not a system directory.');

	return true;
}

function validateMemoryWritebackInterval(_sectionId, value) {
	if (value == null || value === '')
		return _('This field is required.');

	value = String(value);
	if (!/^(0|[1-9][0-9]*)$/.test(value))
		return _('Enter 0 to disable periodic write-back, or a whole number from 1 to 10080.');

	const interval = Number(value);
	if (!Number.isSafeInteger(interval) || interval > MAX_MEMORY_WRITEBACK_INTERVAL)
		return _('Enter 0 to disable periodic write-back, or a whole number from 1 to 10080.');

	return true;
}

function normalizeSettings(result) {
	if (typeof result?.error === 'string' && result.error)
		throw new Error(_(result.error));

	const workDir = typeof result?.work_dir === 'string'
		? result.work_dir
		: '';
	const interval = result?.memory_writeback_interval;
	if (typeof result?.enabled !== 'boolean' ||
	    typeof result?.verbose !== 'boolean' ||
	    typeof result?.run_from_memory !== 'boolean' ||
	    (result.passwall_sync !== undefined && typeof result.passwall_sync !== 'boolean') ||
	    validateWorkDir(null, workDir, true) !== true ||
	    ![ 'none', 'dnsmasq-upstream', 'redirect' ].includes(result?.redirect) ||
	    !Number.isInteger(interval) || interval < 0 ||
	    interval > MAX_MEMORY_WRITEBACK_INTERVAL ||
	    typeof result?.revision !== 'string' ||
	    !/^[0-9a-f]{64}$/.test(result.revision))
		throw new Error(_('The settings returned by the service are invalid.'));

	return {
		enabled: result.enabled,
		workDir,
		verbose: result.verbose,
		redirect: result.redirect,
		passwallSync: result.passwall_sync ?? true,
		runFromMemory: result.run_from_memory,
		memoryWritebackInterval: interval,
		revision: result.revision,
	};
}

async function getSettings(scope) {
	return normalizeSettings(await operation.requestActive(callGetSettings, scope));
}

function settingsMapData(settings) {
	return {
		_status: {},
		config: {
			enabled: settings.enabled ? '1' : '0',
			work_dir: settings.workDir,
			verbose: settings.verbose ? '1' : '0',
		},
		luci: {
			redirect: settings.redirect,
			passwall_sync: settings.passwallSync ? '1' : '0',
			run_from_memory: settings.runFromMemory ? '1' : '0',
			memory_writeback_interval: String(settings.memoryWritebackInterval),
		},
	};
}

function settingsFromMap(map, committed) {
	const get = (section, option) => map.data.get('json', section, option);
	const workDir = String(get(CORE_SECTION_NAME, 'work_dir') ?? '');
	const intervalValue = get(LUCI_SECTION_NAME, 'memory_writeback_interval');
	const interval = Number(intervalValue ?? committed.memoryWritebackInterval);
	// A user can uncheck sync and switch modes in one Apply. LuCI skips
	// parsing hidden controls, but this preference also governs withdrawal.
	const sync = map.lookupOption?.('passwall_sync', CORE_SECTION_NAME)?.[0]
		?.getUIElement(CORE_SECTION_NAME)?.getValue() ?? get(LUCI_SECTION_NAME, 'passwall_sync');
	if (!Number.isInteger(interval) || interval < 0 ||
	    interval > MAX_MEMORY_WRITEBACK_INTERVAL)
		throw new Error(_('The memory write-back interval is invalid.'));

	return {
		enabled: get(CORE_SECTION_NAME, 'enabled') === '1',
		workDir,
		verbose: get(CORE_SECTION_NAME, 'verbose') === '1',
		redirect: String(get(LUCI_SECTION_NAME, 'redirect') ?? ''),
		passwallSync: sync == null ? committed.passwallSync : sync === '1',
		runFromMemory: get(LUCI_SECTION_NAME, 'run_from_memory') === '1',
		memoryWritebackInterval: interval,
		revision: committed.revision,
	};
}

function updateSettingsMap(map, settings) {
	const data = settingsMapData(settings);
	for (const section of [ CORE_SECTION_NAME, LUCI_SECTION_NAME ])
		for (const option in data[section])
			map.data.set('json', section, option, data[section][option]);
}

function hasSettingsDraft(map, committed) {
	// JSONMap only updates its data on parse. Compare the live controls,
	// including retained options, without validating or modifying the map.
	const saved = settingsMapData(committed);
	return Object.entries({ ...saved.config, ...saved.luci }).some(([key, value]) => {
		const field = map.lookupOption(key, CORE_SECTION_NAME)?.[0]?.getUIElement(CORE_SECTION_NAME);
		return field && field.getValue() !== value;
	});
}

async function reloadSettingsMap(map, settings, scope) {
	updateSettingsMap(map, settings);
	// JSONMap options cache their cfgvalue during load().  Merely replacing the
	// JSON data and calling reset() would redraw the old cached values.
	await map.load();
	if (operation.isPageActive(scope))
		return map.reset();
}

function credentialField(title, input) {
	return E('label', {
		class: 'adguardhome-credential-field',
		style: 'display: block; width: 100%; margin: .75rem 0; box-sizing: border-box',
	}, [
		E('span', {
			class: 'adguardhome-credential-title',
			style: 'display: block; margin-bottom: .25rem; text-align: left; line-height: 1.4',
		}, title),
		input,
	]);
}

return view.extend({
	async load() {
		const pageScope = operation.createPageScope();
		this.pageScope = pageScope;
		try {
			let settingsError = null;
			const result = await Promise.all([
				getSettings(pageScope).catch(error => {
					if (operation.isPageInactiveError(error))
						throw error;
					settingsError = errorMessage(error);
					return null;
				}),
				getOverview(pageScope),
				getVersions(pageScope),
			]);
			return [ ...result, pageScope, settingsError ];
		} catch (error) {
			return operation.abandonInactiveLoad(error);
		}
	},

	async render([settings, overview, versions, pageScope, settingsError]) {
		if (!operation.isPageActive(pageScope))
			return operation.abandonInactiveLoad(operation.pageInactiveError());

		let displayed = overviewDisplayValues(overview);
		this.memoryWritebackAvailable = displayed.canWriteBack;
		const map = new form.JSONMap(
			settings ? settingsMapData(settings) : { _status: {} },
			_('AdGuard Home'),
			_('Use Core Management to install or update AdGuard Home. The default web username and password are both admin.'),
		);
		// JSONMap deliberately skips the UCI ACL probe performed by form.Map.
		// Derive its read-only state from the menu ACL so read-only sessions do
		// not receive editable controls or enabled page action buttons.
		map.readonly = !settings || !L.hasViewPermission();

		const statusContainer = E('span', {}, renderServiceStatus(displayed.running, displayed.querylogPaused));
		const storageContainer = E('span', {}, renderStorageStatus(displayed.storage));
		const persistentContainer = E('span', {}, [ displayed.persistentDir ]);
		const activeContainer = E('span', {}, [ displayed.activeDir ]);
		const dnsPortContainer = E('span', { class: 'adguardhome-primary-value' }, displayed.dnsPort);
		const dnsIntegrationContainer = E('span', {}, renderDnsIntegration(displayed.dnsIntegration));
		const managementContainer = E('span', { class: 'adguardhome-management' },
			renderManagementLink(displayed.management));
		const pendingNotice = E('p', { class: 'adguardhome-warning' },
			_('Pending UCI changes detected. This page uses committed settings. DNS status may be unavailable until pending changes are applied or reverted.'));
		pendingNotice.hidden = !displayed.pendingUci;
		const monitorNotice = E('p', { class: 'adguardhome-warning', role: 'status' },
			_('Service monitoring is impaired. Automatic DNS fallback or query log protection may be unavailable. Check the system log.'));
		monitorNotice.hidden = !displayed.monitorUnavailable;

		const statusSection = map.section(form.TypedSection, '_status', _('Overview'));
		statusSection.anonymous = true;
		statusSection.addremove = false;
		statusSection.cfgsections = () => [ '_status' ];

		statusSection.render = () => E('section', { class: 'cbi-section adguardhome-overview' }, [
			E('h3', {}, _('Overview')),
			E('dl', { class: 'adguardhome-status-grid' }, [
				[ _('Service status'), statusContainer ],
				[ _('Storage mode'), storageContainer ],
				[ _('Persistent directory'), persistentContainer ],
				[ _('Active working directory'), activeContainer ],
				[ _('Listening port'), dnsPortContainer ],
				[ _('DNS integration'), dnsIntegrationContainer ],
				[ '', managementContainer ],
			].map(([label, value]) => E('div', {}, [
				E('dt', {}, label), E('dd', {}, value),
			]))),
			monitorNotice,
			pendingNotice,
			...(settings ? [] : [ E('div', { class: 'adguardhome-warning' }, [
				E('p', {}, _('Settings unavailable. Saving is disabled.')),
				E('p', {}, [ settingsError ]),
				E('button', {
					class: 'cbi-button cbi-button-action',
					type: 'button',
					click: () => window.location.reload(),
				}, _('Retry')),
			]) ]),
		]);

		this.settingsMap = settings ? map : null;
		this.committedSettings = settings;
		if (settings)
			this.addSettingsSection(map);

		const rendered = await map.render();
		if (!operation.isPageActive(pageScope))
			return operation.abandonInactiveLoad(operation.pageInactiveError());

		if (typeof this.statusPollCallback === 'function')
			poll.remove(this.statusPollCallback);

		let statusRequestId = 0;
		// load() supplied this render. Starting an idle LuCI poll queue
		// can invoke the callback synchronously inside poll.add().
		let statusPending = true;
		let refreshDeferred = false;
		const onVisibilityChange = () => {
			if (!document.hidden && refreshDeferred)
				this.refreshOverviewStatus(pageScope);
		};
		const removeStatusPoll = () => {
			document.removeEventListener?.('visibilitychange', onVisibilityChange);
			if (this.statusPollCallback === statusPollCallback) {
				poll.remove(statusPollCallback);
				this.statusPollCallback = null;
			}
		};
		const statusPollCallback = async (force = false) => {
			if (!operation.isPageActive(pageScope)) {
				removeStatusPoll();
				return;
			}
			if (force === true && document.hidden) {
				// Never let a pre-write poll replace status after a backgrounded
				// operation. Recheck uncached once the page is visible again.
				statusRequestId++;
				statusPending = false;
				refreshDeferred = true;
				document.addEventListener?.('visibilitychange', onVisibilityChange);
			}
			if (document.hidden || this.settingsSubmission || this.memoryWritebackBusy || this.credentialsPreparing)
				return;
			// A completion refresh can supersede an earlier poll. A timer
			// tick must never supersede that fresh, uncached measurement.
			if (statusPending && force !== true)
				return;

			if (refreshDeferred) {
				document.removeEventListener?.('visibilitychange', onVisibilityChange);
				refreshDeferred = false;
				force = true;
			}
			const requestId = ++statusRequestId;
			statusPending = true;
			let current = null;
			try {
				current = await getOverview(pageScope, force !== true);
			} catch (error) {
				if (operation.isPageInactiveError(error)) {
					removeStatusPoll();
					return;
				}
				throw error;
			} finally {
				if (requestId === statusRequestId)
					statusPending = false;
			}
			if (!operation.isPageActive(pageScope)) {
				removeStatusPoll();
				return;
			}
			if (this.settingsSubmission || this.memoryWritebackBusy || this.credentialsPreparing || requestId !== statusRequestId)
				return;

			const next = overviewDisplayValues(current);
			pendingNotice.hidden = !next.pendingUci;
			monitorNotice.hidden = !next.monitorUnavailable;
			if (next.running !== displayed.running || next.querylogPaused !== displayed.querylogPaused)
				dom.content(statusContainer, renderServiceStatus(next.running, next.querylogPaused));
			if (next.storage !== displayed.storage)
				dom.content(storageContainer, renderStorageStatus(next.storage));
			if (next.persistentDir !== displayed.persistentDir)
				persistentContainer.textContent = next.persistentDir;
			if (next.activeDir !== displayed.activeDir)
				activeContainer.textContent = next.activeDir;
			if (next.dnsPort !== displayed.dnsPort)
				dom.content(dnsPortContainer, next.dnsPort);
			if (next.dnsIntegration !== displayed.dnsIntegration)
				dom.content(dnsIntegrationContainer, renderDnsIntegration(next.dnsIntegration));
			if (next.management !== displayed.management)
				dom.content(managementContainer, renderManagementLink(next.management));
			displayed = next;
			this.memoryWritebackAvailable = next.canWriteBack;
			this.updateMemoryWritebackButton();
		};
		this.statusPollCallback = statusPollCallback;
		poll.add(statusPollCallback, POLL_INTERVAL);
		statusPending = false;

		this.settingsFeedback = E('div', { class: 'adguardhome-feedback', role: 'status' });
		this.settingsDraft = E('span', { class: 'adguardhome-draft', role: 'status', hidden: true }, _('Unsaved changes'));
		const onEdit = () => {
			if (!map.readonly && this.committedSettings && operation.isPageActive(pageScope))
				this.setSettingsDraft(hasSettingsDraft(map, this.committedSettings));
		};
		return pageScope.attach(E('div', { class: 'adguardhome-view', input: onEdit, change: onEdit }, [
			E('link', { rel: 'stylesheet', href: operation.stylesheet() }),
			rendered,
			E('p', { class: 'adguardhome-version adguardhome-help' }, [
				`${_('Plugin version')}: ${versions.plugin} · ${_('Core version')}: ${versions.core} `, this.settingsDraft ]),
			this.settingsFeedback,
		]), () => {
			removeStatusPoll();
			this.dismissCredentialsDialog?.();
		});
	},

	setSettingsDraft(dirty) {
		if (this.settingsDraft) {
			this.settingsDraft.hidden = !dirty;
			this.pageScope.setDraft(dirty);
		}
	},

	addSettingsSection(map) {
		const coreSection = map.section(
			form.NamedSection,
			CORE_SECTION_NAME,
			CORE_SECTION_NAME,
			_('Settings'),
		);
		coreSection.addremove = false;

		const enable = coreSection.option(form.Flag, 'enabled', _('Enable'));
		let option = enable;
		option.default = '0';
		option.rmempty = false;

		option = coreSection.option(
			form.Value,
			'work_dir',
			_('Persistent directory'),
			_('Both modes keep AdGuardHome.yaml and the persistent data directory here.'),
		);
		option.default = DEFAULT_WORK_DIR;
		option.placeholder = DEFAULT_WORK_DIR;
		option.rmempty = false;
		const directory = option;
		directory.validate = (section, value) => validateWorkDir(section, value,
			enable.formvalue(section) === '0' && value === this.committedSettings?.workDir);
		enable.onchange = (_event, section) => directory.triggerValidation(section);

		option = coreSection.option(form.Flag, 'verbose', _('Verbose logging'));
		option.default = '0';
		option.rmempty = false;

		option = coreSection.option(
			form.ListValue,
			'redirect',
			_('DNS integration mode'),
			_('The port comes from YAML. PassWall and PassWall2 direct DNS sync works only in upstream mode. When leaving it with sync enabled, the plugin may refresh the previous route once. Redirecting port 53 may bypass DNS routing or AdGuard Home, depending on rule order.'),
		);
		option.ucisection = LUCI_SECTION_NAME;
		option.value('none', _('None'));
		option.value('dnsmasq-upstream', _('Upstream for dnsmasq'));
		option.value('redirect', _('Redirect port 53'));
		option.default = 'dnsmasq-upstream';
		option.rmempty = false;

		option = coreSection.option(
			form.Flag,
			'passwall_sync',
			_('PassWall direct DNS sync'),
			_('Sync direct DNS only when set to Automatic in PassWall or PassWall2. Manual settings stay unchanged. Turning this off disables all switch and fallback notifications. If a service keeps using an inactive port, restart it manually to refresh its DNS.'),
		);
		option.ucisection = LUCI_SECTION_NAME;
		option.default = '1';
		option.rmempty = false;
		option.retain = true;
		option.depends(`${map.config}.${CORE_SECTION_NAME}.redirect`, 'dnsmasq-upstream');

		option = coreSection.option(
			form.ListValue,
			'run_from_memory',
			_('Storage mode'),
			_('Local mode uses the persistent directory directly. Memory mode copies data to a separate working directory in RAM. Live write-back keeps the service running. Concurrent changes or power loss can cause data loss.'),
		);
		option.ucisection = LUCI_SECTION_NAME;
		option.value('0', _('Local storage'));
		option.value('1', _('Memory'));
		option.default = '0';
		option.rmempty = false;

		option = coreSection.option(
			form.Value,
			'memory_writeback_interval',
			_('Memory write-back interval (minutes)'),
			_('0 disables scheduled write-back. A normal stop or restart still writes data back. Use 60 minutes or longer to reduce flash wear.'),
		);
		option.ucisection = LUCI_SECTION_NAME;
		option.default = String(DEFAULT_MEMORY_WRITEBACK_INTERVAL);
		option.placeholder = String(DEFAULT_MEMORY_WRITEBACK_INTERVAL);
		option.rmempty = false;
		option.retain = true;
		option.validate = validateMemoryWritebackInterval;
		option.depends(`${map.config}.${CORE_SECTION_NAME}.run_from_memory`, '1');

		option = coreSection.option(form.DummyValue, '_memory_writeback', ' ',
			_('Writes back only the currently running data; unsaved settings are not applied.'));
		option.depends(`${map.config}.${CORE_SECTION_NAME}.run_from_memory`, '1');
		option.renderWidget = () => {
			this.memoryWritebackButton = E('button', {
				class: 'cbi-button cbi-button-action adguardhome-action-button',
				type: 'button',
				click: this.handleMemoryWriteback.bind(this),
			}, _('Write back now'));
			this.updateMemoryWritebackButton();
			return this.memoryWritebackButton;
		};

		option = coreSection.option(form.DummyValue, '_change_credentials', ' ');
		option.renderWidget = () => {
			this.credentialsButton = E('button', {
				class: 'cbi-button cbi-button-action adguardhome-action-button',
				type: 'button',
				click: ui.createHandlerFn(this, 'openCredentialsDialog'),
			}, _('Change Username and Password'));
			this.updateMemoryWritebackButton();
			return this.credentialsButton;
		};
	},

	canChangeCredentials() {
		return !!this.committedSettings && !this.credentialsPreparing && !this.settingsSubmission &&
			!this.memoryWritebackBusy && !this.memoryWritebackUncertain &&
			!this.credentialsUncertain && L.hasViewPermission();
	},

	updateMemoryWritebackButton() {
		if (this.memoryWritebackButton)
			this.memoryWritebackButton.disabled = !this.memoryWritebackAvailable ||
				!!this.memoryWritebackBusy || !!this.settingsSubmission || !!this.credentialsPreparing ||
				!!this.memoryWritebackUncertain || !!this.credentialsUncertain ||
				!this.committedSettings || !L.hasViewPermission();
		if (this.credentialsButton)
			this.credentialsButton.disabled = !this.canChangeCredentials();
	},

	async handleMemoryWriteback() {
		const scope = this.pageScope;
		if (!this.memoryWritebackAvailable || this.memoryWritebackBusy || this.settingsSubmission || this.credentialsPreparing ||
		    this.memoryWritebackUncertain || this.credentialsUncertain ||
		    !L.hasViewPermission() || !operation.isPageActive(scope))
			return;

		const revision = this.committedSettings?.revision;
		if (typeof revision !== 'string' || !/^[0-9a-f]{64}$/.test(revision)) {
			operation.failure(_('The current settings state is unknown. Reload this page before writing back memory data.'));
			return;
		}

		this.memoryWritebackBusy = true;
		this.updateMemoryWritebackButton();
		const operationTicket = operation.start(_('Writing memory data back…'));
		try {
			const response = await operation.requestActive(() => callMemoryWriteback(revision), scope)
				.catch(error => {
					if (operation.isPageInactiveError(error))
						throw error;
					throw uncertainMemoryWritebackError();
				});
			if (typeof response?.error === 'string' && response.error)
				throw new Error(_(response.error));
			if (response?.accepted === false)
				throw new Error(_('The server did not accept the memory write-back job.'));
			if (response?.accepted !== true || typeof response.token !== 'string' || !/^[0-9a-f]{32}$/.test(response.token))
				throw uncertainMemoryWritebackError();

			const result = await operation.waitForJob(callGetMemoryWriteback, response.token, scope, {
				unknown: _('The memory write-back returned an unknown job state.'),
				unavailable: _('The memory write-back status is temporarily unavailable: %s'),
				pending: _('The memory write-back is still running.'),
			}, uncertainMemoryWritebackError, operation.writeDelays);
			if (result?.indeterminate === true)
				throw uncertainMemoryWritebackError(typeof result?.error === 'string' && result.error
					? _(result.error) : undefined);
			if (result?.ok !== true)
				throw new Error(typeof result?.error === 'string' && result.error
					? _(result.error) : _('The server rejected the memory write-back.'));
			operation.success(_('Memory data written back.'), operationTicket, this.settingsFeedback);
		} catch (error) {
			if (operation.isPageInactiveError(error) || !operation.isPageActive(scope))
				return;
			if (error?.memoryWritebackUncertain === true)
				this.memoryWritebackUncertain = true;
			operation.failure(_('Unable to write back memory data: %s').format(errorMessage(error)) +
				(error?.memoryWritebackUncertain === true ? ' ' + _('Reload this page before trying again.') : ''),
				operationTicket);
		} finally {
			if (operation.isPageActive(scope)) {
				this.memoryWritebackBusy = false;
				this.updateMemoryWritebackButton();
				this.refreshOverviewStatus(scope);
			}
		}
	},

	refreshOverviewStatus(scope) {
		if (!operation.isPageActive(scope) || typeof this.statusPollCallback !== 'function')
			return;
		this.statusPollCallback(true).catch(error => {
			if (!operation.isPageInactiveError(error) && operation.isPageActive(scope))
				console.error('Unable to refresh AdGuard Home status after an operation:', error);
		});
	},

	async openCredentialsDialog() {
		const scope = this.pageScope;
		if (!this.canChangeCredentials() || !operation.isPageActive(scope))
			return;

		this.dismissCredentialsDialog?.();
		this.credentialsPreparing = true;
		this.updateMemoryWritebackButton();
		const operationTicket = operation.start(_('Preparing account change…'));
		let info = null;
		try {
			info = await operation.requestActive(callGetCredentials, scope);
			if (typeof info?.error === 'string' && info.error)
				throw new Error(_(info.error));
			if (info?.available !== true || typeof info.username !== 'string' ||
			    !USERNAME_RE.test(info.username) ||
			    typeof info.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(info.sha256))
				throw new Error(_('The YAML user account is unavailable or ambiguous. Use the YAML editor to review the users section.'));
		} catch (error) {
			if (operation.isPageInactiveError(error))
				return;
			operation.failure(
				_('Unable to prepare the username or password change: %s').format(errorMessage(error)),
				operationTicket,
			);
			return;
		} finally {
			if (operation.isPageActive(scope)) {
				this.credentialsPreparing = false;
				this.updateMemoryWritebackButton();
			}
		}

		// Older RPC versions omit can_rename. The server always validates the account again.
		const usernameInput = info.can_rename === false ? null : E('input', {
			class: 'cbi-input-text',
			type: 'text',
			autocomplete: 'username',
			maxlength: '64',
			placeholder: _('Leave empty to keep the current username'),
			style: 'width: 100%; max-width: 100%; min-width: 0; box-sizing: border-box',
		});
		const passwordInput = E('input', {
			class: 'cbi-input-password',
			type: 'password',
			autocomplete: 'new-password',
			maxlength: '256',
			style: 'width: 100%; max-width: 100%; min-width: 0; box-sizing: border-box',
		});
		const confirmationInput = E('input', {
			class: 'cbi-input-password',
			type: 'password',
			autocomplete: 'new-password',
			maxlength: '256',
			style: 'width: 100%; max-width: 100%; min-width: 0; box-sizing: border-box',
		});
		const status = E('p', { role: 'alert', style: 'display: none; color: var(--error-color-high, var(--danger, #b42318))' });
		const submitButton = E('button', {
			class: 'cbi-button cbi-button-positive',
			type: 'button',
		}, usernameInput ? _('Change Username and Password') : _('Change Password'));
		const dismiss = () => {
			if (this.dismissCredentialsDialog !== dismiss)
				return;
			this.dismissCredentialsDialog = null;
			if (usernameInput)
				usernameInput.value = '';
			passwordInput.value = '';
			confirmationInput.value = '';
			// LuCI reuses one overlay. A newer dialog must remain visible.
			const current = submitButton.isConnected !== false;
			buttons.remove?.();
			if (current)
				ui.hideModal();
		};
		const buttons = E('div', { class: 'right' }, [
			E('button', { class: 'cbi-button', type: 'button', click: dismiss }, _('Cancel')),
			' ', submitButton,
		]);
		this.dismissCredentialsDialog = dismiss;
		submitButton.addEventListener('click', ui.createHandlerFn(this, () => {
			if (this.dismissCredentialsDialog === dismiss && submitButton.isConnected !== false)
				return this.changeCredentials(info, usernameInput, passwordInput, confirmationInput, status);
		}));

		ui.showModal(_('Change AdGuard Home Account'), [
			E('p', {}, [
				`${_('Current username')}: `,
				E('strong', {}, [ info.username ]),
			]),
			...(typeof info.path === 'string' && info.path
				? [ E('p', { style: 'overflow-wrap: anywhere' }, [ E('code', {}, [ info.path ]) ]) ] : []),
			E('p', {}, _('Changes apply to the saved YAML file. Unsaved settings are ignored.')),
			E('p', {}, _('Saving account changes restarts a running service and may briefly interrupt DNS.')),
			E('p', {}, usernameInput
				? _('Leave either field empty to keep it unchanged. A new password must contain at least 8 characters and no more than 72 UTF-8 bytes.')
				: _('Multiple accounts are configured. Only the admin password can be changed here. Enter at least 8 characters and no more than 72 UTF-8 bytes.')),
			...(usernameInput ? [ credentialField(_('New username'), usernameInput) ] : []),
			credentialField(_('New password'), passwordInput),
			credentialField(_('Confirm password'), confirmationInput),
			status,
			buttons,
		]);
		window.setTimeout(() => {
			if (this.dismissCredentialsDialog === dismiss && submitButton.isConnected !== false && operation.isPageActive(scope))
				(usernameInput ?? passwordInput).focus();
		}, 0);
	},

	async changeCredentials(info, usernameInput, passwordInput, confirmationInput, status) {
		const scope = this.pageScope;
		if (!this.canChangeCredentials() || !operation.isPageActive(scope))
			return;
		let username = String(usernameInput?.value ?? '');
		let password = String(passwordInput.value ?? '');
		let confirmation = String(confirmationInput.value ?? '');
		const showError = message => {
			status.style.display = '';
			status.textContent = message;
		};

		if (!username && !password && !confirmation) {
			showError(usernameInput ? _('Enter a new username, a new password, or both.') : _('Enter a new password.'));
			return;
		}
		if (username && !USERNAME_RE.test(username)) {
			showError(_('The username must be 1 to 64 characters and may contain only letters, numbers, dot, underscore, at sign, plus sign, or hyphen. It must start with a letter or number.'));
			return;
		}
		if (username === info.username && !password && !confirmation) {
			showError(_('The username is unchanged and no new password was entered.'));
			return;
		}
		if (password !== confirmation) {
			showError(_('The two passwords do not match.'));
			return;
		}
		if (password && Array.from(password).length < 8) {
			showError(_('The password must contain at least 8 characters.'));
			return;
		}
		if (password && new TextEncoder().encode(password).length > 72) {
			showError(_('The password exceeds the 72-byte BCrypt limit.'));
			return;
		}
		confirmation = null;

		this.credentialsPreparing = true;
		this.updateMemoryWritebackButton();
		this.dismissCredentialsDialog?.();
		const operationTicket = operation.start();
		try {
			let passwordHash = '';
			if (password) {
				const bcrypt = await operation.requestActive(() => L.require('adguardhome.bcrypt'), scope);
				passwordHash = await bcrypt.hash(password);
			}
			if (!operation.isPageActive(scope))
				return;
			password = null;
			const response = await operation.requestActive(
				() => callSetCredentials(username, passwordHash, info.sha256),
				scope,
			).catch(error => {
				if (operation.isPageInactiveError(error))
					throw error;
				throw uncertainCredentialUpdateError(
					_('The username or password update outcome is unknown. The request may have reached the router, but its response could not be read: %s. Reload this page before making any other change.').format(errorMessage(error)),
				);
			});
			if (typeof response?.error === 'string' && response.error)
				throw new Error(_(response.error));
			if (response?.accepted === false)
				throw new Error(_('The server did not accept the credential update job.'));
			if (response?.accepted !== true)
				throw uncertainCredentialUpdateError(
					_('The username or password update outcome is unknown. Reload this page before making any other change.'));
			if (typeof response.token !== 'string' ||
			    !/^[0-9a-f]{32}$/.test(response.token))
				throw uncertainCredentialUpdateError(
					_('The username or password update outcome is unknown. The server accepted the update job but did not return a valid status token. Reload this page before making any other change.'),
				);

			const result = await waitForYamlUpdate(response.token, scope);
			if (result?.indeterminate === true)
				throw uncertainCredentialUpdateError(typeof result?.error === 'string' && result.error
					? _(result.error)
					: _('The username or password update outcome is unknown. Reload this page before making any other change.'));
			if (result?.ok !== true)
				throw new Error(typeof result?.error === 'string' && result.error
					? _(result.error)
					: _('The server rejected the credential update.'));

			operation.success(undefined, operationTicket, this.settingsFeedback);
		} catch (error) {
			if (operation.isPageInactiveError(error) || !operation.isPageActive(scope))
				return;
			if (error?.credentialUpdateUncertain === true) {
				this.credentialsUncertain = true;
				this.updateMemoryWritebackButton();
			}
			operation.failure(error?.credentialUpdateUncertain === true
				? errorMessage(error)
				: _('Unable to change the username or password: %s').format(errorMessage(error)),
			operationTicket);
		} finally {
			username = null;
			password = null;
			confirmation = null;
			if (operation.isPageActive(scope)) {
				this.credentialsPreparing = false;
				this.updateMemoryWritebackButton();
				this.refreshOverviewStatus(scope);
			}
		}
	},

	// Only local rejections return false. Once a write may have reached
	// rpcd, refresh the service state even if its reply was lost.
	async submitSettings(forceRestart = false) {
		const scope = this.pageScope;
		const map = this.settingsMap;
		if (!map || !operation.isPageActive(scope) || !L.hasViewPermission())
			return false;
		const revision = this.committedSettings?.revision;
		if (typeof revision !== 'string' || !/^[0-9a-f]{64}$/.test(revision)) {
			const operationTicket = operation.start();
			operation.failure(
				_('The current settings state is unknown. Reload this page before applying settings again.'),
				operationTicket,
			);
			return false;
		}

		let candidate;
		try {
			// Value and ListValue write only changes relative to their loaded
			// cfgvalue. Discard any partial parse from an earlier failed attempt
			// without resetting the controls or overwriting the user's draft.
			updateSettingsMap(map, this.committedSettings);
			map.checkDepends();
			await map.parse();
			candidate = settingsFromMap(map, this.committedSettings);
		} catch (error) {
			// JSONMap.parse(), unlike map.save(), does not display its rejected
			// promise. Surface validation errors even when the field is offscreen.
			if (operation.isPageActive(scope))
				operation.failure(_('Unable to apply settings: %s').format(errorMessage(error)));
			return false;
		}
		if (!operation.isPageActive(scope))
			return false;

		const operationTicket = operation.start();
		try {
			let response = null;
			try {
				response = await operation.requestActive(() => callSetSettings(
					candidate.enabled,
					candidate.workDir,
					candidate.verbose,
					candidate.redirect,
					candidate.runFromMemory,
					candidate.memoryWritebackInterval,
					candidate.revision,
					forceRestart,
					candidate.passwallSync,
				), scope);
			} catch (error) {
				if (operation.isPageInactiveError(error) || !operation.isPageActive(scope))
					throw operation.pageInactiveError();
				throw uncertainSettingsUpdateError(
					_('The settings update request may have reached the router, but its result could not be read: %s. Reload this page before applying settings again.').format(errorMessage(error)),
				);
			}
			if (typeof response?.error === 'string' && response.error)
				throw new Error(_(response.error));
			if (response?.accepted === false)
				throw new Error(_('The server did not accept the settings update job.'));
			if (response?.accepted !== true)
				throw uncertainSettingsUpdateError(
					_('The settings update outcome is unknown. Reload this page before applying settings again.'));

			if (typeof response.token !== 'string' ||
			    !/^[0-9a-f]{32}$/.test(response.token))
				throw uncertainSettingsUpdateError(
					_('The server accepted the settings update job but did not return a valid status token. Reload this page before applying settings again.'),
				);
			const result = await waitForSettingsUpdate(response.token, scope, forceRestart);
			if (result?.indeterminate === true)
				throw uncertainSettingsUpdateError(typeof result?.error === 'string' && result.error
					? _(result.error)
					: _('The settings update outcome is unknown. Reload this page before applying settings again.'));
			if (result?.ok === true &&
			    (typeof result.revision !== 'string' ||
			     !/^[0-9a-f]{64}$/.test(result.revision)))
				throw uncertainSettingsUpdateError(
					_('The settings update succeeded, but its result could not be verified. Reload this page before applying settings again.'),
				);
			if (result?.ok !== true)
				throw new Error(typeof result?.error === 'string' && result.error
					? _(result.error)
					: _('The server rejected the settings update.'));

			let committed = null;
			try {
				committed = { ...candidate, revision: result.revision };
				await reloadSettingsMap(map, committed, scope);
				if (!operation.isPageActive(scope))
					throw operation.pageInactiveError();
			} catch (error) {
				if (operation.isPageInactiveError(error) || !operation.isPageActive(scope))
					throw operation.pageInactiveError();
				throw uncertainSettingsUpdateError(
					_('The settings update finished, but the page could not reload its result: %s. Reload this page before applying settings again.').format(errorMessage(error)),
				);
			}
			this.committedSettings = committed;
			this.setSettingsDraft(false);
			operation.success(undefined, operationTicket, this.settingsFeedback);
		} catch (error) {
			if (operation.isPageInactiveError(error) || !operation.isPageActive(scope))
				return;
			if (error?.settingsUpdateUncertain === true) {
				this.committedSettings = null;
				this.setSettingsDraft(false);
				map.readonly = true;
				try { await map.reset(); }
				catch (resetError) { }
				if (!operation.isPageActive(scope))
					return;
			}
			operation.failure(
				_('Unable to apply settings: %s').format(errorMessage(error)),
				operationTicket,
			);
		}
	},

	handleSave: null,

	handleSaveApply(ev, mode) {
		if (!operation.isPageActive(this.pageScope))
			return Promise.resolve();
		if (this.settingsSubmission)
			return this.settingsSubmission;
		if (this.memoryWritebackBusy || this.credentialsPreparing)
			return Promise.resolve();
		if (this.credentialsUncertain) {
			operation.failure(_('The username or password update outcome is unknown. Reload this page before making any other change.'));
			return Promise.resolve();
		}
		if (this.memoryWritebackUncertain) {
			operation.failure(_('The memory write-back outcome is unknown. Reload this page before trying again.'));
			return Promise.resolve();
		}

		// LuCI keeps the ComboButton selection across form redraws. Consume
		// a forced restart once, even if validation or the job fails.
		const forceButton = mode === '1' ? ev?.currentTarget : null;
		return this.trackSettingsAction(this.submitSettings(mode === '1'), true, forceButton);
	},

	async trackSettingsAction(submission, refresh, forceButton) {
		const scope = this.pageScope;
		// The LuCI modal does not trap keyboard focus. Keep fields out of
		// the tab order until the map has finished replacing its controls.
		const root = this.settingsMap?.root;
		if (root)
			root.inert = true;
		this.settingsSubmission = submission;
		this.updateMemoryWritebackButton();
		try {
			const result = await submission;
			if (result === false)
				refresh = false;
			return result;
		} finally {
			if (this.settingsSubmission === submission) {
				this.settingsSubmission = null;
				if (root)
					root.inert = false;
				if (operation.isPageActive(scope)) {
					this.updateMemoryWritebackButton();
					if (refresh)
						this.refreshOverviewStatus(scope);
					if (forceButton?.isConnected)
						dom.callClassMethod(forceButton, 'setValue', '0');
				}
			}
		}
	},

	handleReset() {
		const scope = this.pageScope;
		const map = this.settingsMap;
		if (!map || !this.committedSettings || this.settingsSubmission ||
		    this.memoryWritebackBusy || this.credentialsPreparing || !operation.isPageActive(scope))
			return Promise.resolve();
		// Reset explicitly discards the draft. A CLI edit may have changed both
		// the committed values and their revision since the page was loaded.
		const reset = getSettings(scope).then(async settings => {
			if (!operation.isPageActive(scope))
				return;
			await reloadSettingsMap(map, settings, scope);
			if (operation.isPageActive(scope)) {
				this.committedSettings = settings;
				this.setSettingsDraft(false);
			}
		}).catch(error => {
			if (!operation.isPageInactiveError(error) && operation.isPageActive(scope))
				operation.failure(_('Unable to reset the settings form: %s').format(errorMessage(error)));
		});
		return this.trackSettingsAction(reset, false);
	},
});
