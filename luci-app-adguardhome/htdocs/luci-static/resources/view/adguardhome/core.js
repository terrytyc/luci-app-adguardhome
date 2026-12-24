// SPDX-License-Identifier: Apache-2.0

'use strict';

'require adguardhome.operation as operation';
'require rpc';
'require ui';
'require view';

const callGetCoreState = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_core_state',
	expect: { '': {} },
	reject: true,
});

const callCoreAction = rpc.declare({
	object: 'luci.adguardhome',
	method: 'core_action',
	params: [ 'action', 'version' ],
	expect: { '': {} },
	reject: true,
});

const ACTIONS = new Map([
	[ 'check', _('Check for updates') ],
	[ 'install', _('Core verification or installation') ],
	[ 'rollback', _('Roll back') ],
	[ 'recover', _('Recovery') ],
	[ 'auto_on', _('Enable daily checks') ],
	[ 'auto_off', _('Disable daily checks') ],
]);

const PHASES = new Map([
	[ 'checking', _('Checking for updates…') ],
	[ 'downloading', _('Downloading the core…') ],
	[ 'verifying', _('Verifying the download…') ],
	[ 'preparing', _('Preparing the core…') ],
	[ 'switching', _('Switching core versions…') ],
	[ 'starting', _('Starting AdGuard Home…') ],
	[ 'restoring', _('Restoring the previous state…') ],
]);

const RESULTS = new Map([
	[ 'ok', _('Succeeded') ],
	[ 'busy', _('Another operation is in progress. Try again shortly.') ],
	[ 'network', _('Could not fetch the release. Check network access to GitHub.') ],
	[ 'unsupported', _('No supported build for this architecture.') ],
	[ 'signature', _('Release verification failed.') ],
	[ 'space', _('Insufficient free space.') ],
	[ 'stale', _('The selected version has changed. Check for updates again.') ],
	[ 'config', _('Configuration validation failed. Check the plugin log.') ],
	[ 'failed', _('Operation failed. Check the plugin log.') ],
	[ 'recovered', _('Operation failed. The previous state was restored.') ],
	[ 'recovery_required', _('Recovery is incomplete. Check the plugin log before making changes.') ],
	[ 'interrupted', _('Operation interrupted. Check the plugin log.') ],
	[ 'unmanaged', _('The plugin could not adopt the existing core. The file was left unchanged. If it differs from the official release, back up and remove it before installing.') ],
	[ 'pending', _('Apply or revert pending UCI changes first.') ],
	[ 'unavailable', _('Unavailable') ],
]);

const UNCONFIRMED = _('The operation may still be running. Refresh the status before trying again.');

function validVersion(value) {
	return typeof value === 'string' && (value === '' || /^(0|[1-9]\d{0,8})(\.(0|[1-9]\d{0,8})){2}$/.test(value));
}

async function readCoreState() {
	const state = await callGetCoreState();
	if (state?.error || typeof state?.busy !== 'boolean' || typeof state.auto_check !== 'boolean' ||
	    typeof state.available !== 'boolean' || !Number.isSafeInteger(state.checked) ||
	    state.checked < 0 || state.checked > 8640000000000 ||
	    !validVersion(state.latest) || !validVersion(state.previous) ||
	    (state.installed !== 'unknown' && !validVersion(state.installed)) ||
	    typeof state.arch !== 'string' || typeof state.result !== 'string' ||
	    typeof state.check_result !== 'string' || typeof state.action !== 'string' ||
	    typeof state.phase !== 'string')
		throw new Error(_('Core status is unavailable. Refresh the status to try again.'));
	return state;
}

function checkResult(state) {
	if (!state.check_result)
		return state.checked ? _('Unknown') : _('Not checked yet');
	if (state.check_result === 'ok' && state.latest) {
		if (state.installed === 'unknown' && state.available)
			return _('Ready to verify');
		if (state.available)
			return state.installed ? _('Update available') : _('Ready to install');
		if (state.installed === state.latest)
			return _('Up to date');
	}
	return RESULTS.get(state.check_result) || _('Unknown');
}

return view.extend({
	async load() {
		const pageScope = operation.createPageScope();
		try {
			return { pageScope, state: await operation.requestActive(readCoreState, pageScope) };
		} catch (error) {
			if (operation.isPageInactiveError(error))
				return operation.abandonInactiveLoad(error);
			return { pageScope, state: null };
		}
	},

	render({ pageScope, state }) {
		if (!operation.isPageActive(pageScope))
			return operation.abandonInactiveLoad(operation.pageInactiveError());

		this.pageScope = pageScope;
		this.working = false;
		this.values = {};
		const row = (label, name) => {
			this.values[name] = E('dd', { class: name === 'installed' ? 'adguardhome-primary-value' : null });
			return E('div', {}, [ E('dt', {}, [ label ]), this.values[name] ]);
		};
		const button = (label, style, click) => E('button', {
			type: 'button', class: 'cbi-button adguardhome-action-button cbi-button-' + style, click,
		}, [ label ]);
		this.notice = E('p', { role: 'status', hidden: true });
		this.check = button(_('Check now'), 'action', () => this.run('check'));
		this.install = button(_('Install'), 'positive', () => this.confirmChange('install'));
		this.rollback = button(_('Roll back'), 'negative', () => this.confirmChange('rollback'));
		this.refresh = button(_('Refresh status'), 'neutral', () => this.run());
		this.daily = E('input', {
			type: 'checkbox',
			change: () => this.run(this.daily.checked ? 'auto_on' : 'auto_off'),
		});

		const root = E('div', { class: 'adguardhome-view' }, [
			E('link', { rel: 'stylesheet', href: operation.stylesheet() }),
			E('h2', {}, [ _('AdGuard Home') ]),
			E('div', { class: 'cbi-map-descr' }, [
				_('The plugin manages /usr/libexec/agh-manager/AdGuardHome using official stable releases from GitHub. Installation and updates require confirmation. Keep any separately packaged AdGuard Home service disabled.'),
			]),
			E('section', { class: 'cbi-section adguardhome-core' }, [
				E('h3', {}, [ _('Core Management') ]),
				E('dl', { class: 'adguardhome-status-grid' }, [
					row(_('Installed version'), 'installed'),
					row(_('Service status'), 'running'),
					row(_('Architecture'), 'arch'),
					row(_('Latest stable version'), 'latest'),
					row(_('Rollback version'), 'previous'),
					row(_('Last check (local time)'), 'checked'),
					row(_('Check result'), 'checkResult'),
					row(_('Last operation'), 'operation'),
					E('div', {}, [
						E('dt', {}, [ _('Automatic checks') ]),
						E('dd', {}, [ E('label', {}, [ this.daily, _('Check once a day') ]) ]),
					]),
				]),
				this.notice,
				E('div', { class: 'adguardhome-actions' }, [
					this.check, this.install, this.rollback, this.refresh,
				]),
			]),
		]);
		pageScope.attach(root, () => this.dismissConfirmation?.());
		this.update(state);
		if (state?.busy)
			this.run();
		return root;
	},

	update(state, warning) {
		this.state = state;
		const unmanaged = state?.installed === 'unknown';
		const cells = this.values;
		if (!state) {
			for (const cell of Object.values(cells))
				cell.textContent = _('Unavailable');
			if (!warning && !this.working)
				warning = _('Core status is unavailable. Refresh the status to try again.');
		} else {
			cells.installed.textContent = unmanaged ? _('Unrecognized core') : state.installed || _('Not installed');
			if (unmanaged && !warning && !this.working)
				warning = _('The plugin will neither run nor overwrite the unrecognized file at /usr/libexec/agh-manager/AdGuardHome. Check for updates to verify it against the official stable release.');
			cells.running.textContent = state.running === true ? _('Running') : state.running === false
				? state.installed && !unmanaged && state.action === 'install' && state.result === 'ok'
					? _('Installed. Start the service to verify operation.') : _('Not running')
				: _('Unknown');
			cells.arch.textContent = state.arch || _('Unknown');
			cells.latest.textContent = state.latest || _('Unknown');
			cells.previous.textContent = state.previous || _('None');
			cells.checked.textContent = state.checked ? new Date(state.checked * 1000).toLocaleString() : _('Not checked yet');
			cells.checkResult.textContent = checkResult(state);
			cells.operation.textContent = state.busy ? _('In progress') : !state.action && !state.result ? _('None')
				: [ ACTIONS.get(state.action), RESULTS.get(state.result) || _('Unknown') ].filter(Boolean).join(' · ');
		}

		const locked = !state || this.working || state.busy || state.recovery_pending === true || !L.hasViewPermission();
		this.daily.indeterminate = !state;
		this.daily.checked = state?.auto_check === true;
		this.daily.disabled = this.check.disabled = locked;
		this.install.textContent = unmanaged ? _('Verify and adopt') : state?.installed === '' ? _('Install') : _('Update');
		this.install.disabled = locked || !state.available || !state.latest || !state.arch || state.check_result !== 'ok';
		this.rollback.disabled = locked || unmanaged || !state.installed || !state.previous;
		this.refresh.disabled = this.working;
		this.notice.hidden = !warning && !this.working;
		this.notice.className = warning ? 'alert-message warning' : 'alert-message notice spinning';
		this.notice.textContent = warning || (this.working ? PHASES.get(state?.phase) || _('In progress') : '');
	},

	confirmChange(action) {
		const rollback = action === 'rollback';
		const button = rollback ? this.rollback : this.install;
		if (button.disabled || !L.hasViewPermission() || !operation.isPageActive(this.pageScope))
			return;
		this.dismissConfirmation?.();
		const version = rollback ? this.state.previous : this.state.latest;
		const title = button.textContent;
		const adopt = this.state.installed === 'unknown';
		let text;
		if (rollback)
			text = _('Roll back to %s and restore its saved AdGuardHome.yaml and data directory? All configuration changes and data added since that backup will be lost.').format(version);
		else if (adopt)
			text = _('Compare /usr/libexec/agh-manager/AdGuardHome with the verified official release %s from GitHub? The plugin will register the existing file only if it matches byte for byte.').format(version);
		else
			text = _('Download and install AdGuard Home %s from GitHub?').format(version);
		const dismiss = () => {
			if (this.dismissConfirmation !== dismiss)
				return false;
			this.dismissConfirmation = null;
			const visible = accept.isConnected && (!accept.closest('#modal_overlay') || accept.closest('.modal-overlay-active'));
			if (visible)
				ui.hideModal();
			return visible;
		};
		const accept = E('button', {
			type: 'button', class: rollback ? 'cbi-button cbi-button-negative' : 'cbi-button cbi-button-positive',
			click: () => { if (dismiss()) return this.run(action, version); },
		}, [ title ]);
		this.dismissConfirmation = dismiss;
		ui.showModal(title, [
			E('p', {}, [ text ]),
			E('p', {}, [ adopt ? _('Verification will not change or start the existing core. If it differs, it will remain unmanaged.')
				: _('DNS service may be interrupted briefly. Back up your configuration and data first.') ]),
			E('div', { class: 'right' }, [
				E('button', { type: 'button', class: 'cbi-button', click: dismiss }, [ _('Cancel') ]),
				' ', accept,
			]),
		]);
	},

	async run(action, version = '') {
		const scope = this.pageScope;
		if (this.working || !operation.isPageActive(scope))
			return;
		if (action && (!L.hasViewPermission() || !this.state || this.state.busy || this.state.recovery_pending === true ||
		    (action === 'install' && (this.install.disabled || version !== this.state.latest)) ||
		    (action === 'rollback' && (this.rollback.disabled || version !== this.state.previous))))
			return;

		this.dismissConfirmation?.();
		this.working = true;
		this.update(this.state);
		let warning, state, token;
		try {
			if (action) {
				const reply = await operation.requestActive(() => callCoreAction(action, version), scope);
				if (typeof reply?.error === 'string' && reply.error)
					warning = RESULTS.get(reply.error) || _(reply.error);
				else if (reply?.accepted !== true || !/^[0-9a-f]{32}$/.test(reply.token || ''))
					throw new Error(UNCONFIRMED);
				else
					token = reply.token;
			}

			// The server serializes core jobs. Read the recorded outcome instead
			// of inferring it from acceptance or repeating a lost request.
			if ((!action && !this.state?.busy) || warning)
				state = await operation.requestActive(readCoreState, scope);
			if (!state || state.busy) {
				const result = await operation.waitForJob(async () => {
					const next = await readCoreState();
					if (next.busy && operation.isPageActive(scope))
						this.update(next);
					return next.busy ? { state: 'running' } : { state: 'done', ok: next.result === 'ok', snapshot: next };
				}, null, scope, { unknown: UNCONFIRMED, unavailable: UNCONFIRMED, pending: UNCONFIRMED },
				undefined, [ action ? 500 : 2000 ]);
				state = result.snapshot;
			}
			if (token && (state?.token !== token || state.action !== action))
				warning = UNCONFIRMED;
			else if (token && state.result === 'busy')
				warning = RESULTS.get('busy');
		} catch (error) {
			if (operation.isPageInactiveError(error))
				return;
			if (!warning && (action || this.state?.busy))
				warning = UNCONFIRMED;
			state = null;
		}
		if (operation.isPageActive(scope)) {
			this.working = false;
			this.update(state, warning);
		}
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null,
});
