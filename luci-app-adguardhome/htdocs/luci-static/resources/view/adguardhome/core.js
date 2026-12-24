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
	params: [ 'action', 'version', 'update_time' ],
	expect: { '': {} },
	reject: true,
});

const ACTIONS = new Map([
	[ 'check', _('Check for updates') ],
	[ 'install', _('Core verification or installation') ],
	[ 'rollback', _('Roll back') ],
	[ 'recover', _('Recovery') ],
	[ 'auto_on', _('Save daily checks') ],
	[ 'auto_off', _('Disable schedule') ],
	[ 'auto_update', _('Save automatic updates') ],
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
	[ 'snapshot', _('Rollback snapshot verification failed. Check the original persistent directory and the plugin log.') ],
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
const TIME = /^(?:[01]\d|2[0-3]):[0-5]\d$/;

function validVersion(value) {
	return typeof value === 'string' && (value === '' || /^(0|[1-9]\d{0,8})(\.(0|[1-9]\d{0,8})){2}$/.test(value));
}

function savedPolicy(state) {
	return !state ? '' : state.auto_update ? 'auto_update' : state.auto_check ? 'auto_on' : 'auto_off';
}

function scheduleMatches(state, policy, time) {
	return savedPolicy(state) === policy && (policy === 'auto_off' || state.update_time === time);
}

async function readCoreState() {
	const state = await callGetCoreState();
	if (state?.error || typeof state?.busy !== 'boolean' || typeof state.auto_check !== 'boolean' ||
	    typeof state.auto_update !== 'boolean' || (state.auto_update && !state.auto_check) ||
	    typeof state.scheduler_ready !== 'boolean' || !validVersion(state.held_version) ||
	    typeof state.update_time !== 'string' || !TIME.test(state.update_time) ||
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

function operationLabel(state, working, action) {
	if (state.busy || working) {
		const current = state.busy ? state.action : action;
		if (current?.startsWith('auto_'))
			return _('Saving schedule…');
		if (state.busy && PHASES.has(state.phase))
			return PHASES.get(state.phase);
		return current === 'check' ? PHASES.get('checking') : _('In progress');
	}
	if (!state.action && !state.result)
		return _('None');
	return [ ACTIONS.get(state.action), RESULTS.get(state.result) || _('Unknown') ].filter(Boolean).join(' · ');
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
		this.scheduleDirty = false;
		this.values = {};
		const row = (label, name) => {
			this.values[name] = E('dd', {
				class: name === 'installed' ? 'adguardhome-primary-value' : null,
				'aria-live': name === 'operation' ? 'polite' : null,
			});
			return E('div', {}, [ E('dt', {}, [ label ]), this.values[name] ]);
		};
		const button = (label, style, click) => E('button', {
			type: 'button', class: 'cbi-button adguardhome-action-button cbi-button-' + style, click,
		}, [ label ]);
		this.notice = E('p', { class: 'adguardhome-warning', role: 'status', hidden: true });
		this.check = button(_('Check now'), 'action', () => this.run('check'));
		this.install = button(_('Install'), 'positive', () => this.confirmChange('install'));
		this.rollback = button(_('Roll back'), 'negative', () => this.confirmChange('rollback'));
		this.refresh = button(_('Refresh status'), 'neutral', () => this.run());
		const onEdit = () => {
			if (!operation.isPageActive(pageScope) || this.working)
				return;
			this.dismissConfirmation?.();
			this.updateSchedule();
		};
		this.policy = E('select', {
			id: 'agh-policy', class: 'cbi-input-select', change: onEdit,
		}, [
			E('option', { value: 'auto_off' }, [ _('Off') ]),
			E('option', { value: 'auto_on' }, [ _('Daily checks only') ]),
			E('option', { value: 'auto_update' }, [ _('Check and update daily') ]),
		]);
		this.updateTime = E('input', {
			id: 'agh-time', class: 'cbi-input-text', type: 'time', step: '60', required: true,
			input: onEdit, change: onEdit,
		});
		this.saveSchedule = button(_('Save schedule'), 'action', () => {
			if (this.policy.value === 'auto_update' && !this.state?.auto_update)
				return this.confirmChange('auto_update');
			return this.run(this.policy.value);
		});
		this.scheduleWarning = E('p', { class: 'adguardhome-warning', role: 'status' });
		this.updateHelp = E('p', { class: 'adguardhome-help' }, [
			_('Updates can start within one hour of the scheduled time. Only an installed, verified core is updated. A running service restarts briefly. A stopped service stays stopped.'),
		]);
		this.scheduleMessage = E('span', { role: 'status' });

		const root = E('div', { class: 'adguardhome-view' }, [
			E('link', { rel: 'stylesheet', href: operation.stylesheet() }),
			E('h2', {}, [ _('AdGuard Home') ]),
			E('div', { class: 'cbi-map-descr' }, [
				_('The plugin manages /usr/libexec/agh-manager/AdGuardHome using official stable releases from GitHub. Keep any separately packaged AdGuard Home service disabled.'),
			]),
			E('section', { class: 'cbi-section adguardhome-core' }, [
				E('h3', {}, [ _('Core Management') ]),
				E('dl', { class: 'adguardhome-status-grid' }, [
					row(_('Installed version'), 'installed'),
					row(_('Service status'), 'running'),
					row(_('Architecture'), 'arch'),
					row(_('Latest stable version'), 'latest'),
					row(_('Rollback version'), 'previous'),
					row(_('Last check (browser time)'), 'checked'),
					row(_('Check result'), 'checkResult'),
					row(_('Last operation'), 'operation'),
				]),
				E('div', { class: 'adguardhome-actions' }, [
					this.check, this.install, this.rollback, this.refresh,
				]),
				this.notice,
			]),
			E('section', { class: 'cbi-section adguardhome-core adguardhome-schedule' }, [
				E('h3', {}, [ _('Core schedule') ]),
				E('dl', { class: 'adguardhome-status-grid' }, [
					E('div', {}, [
						E('dt', {}, [ E('label', { for: 'agh-policy' }, [ _('Update policy') ]) ]),
						E('dd', {}, [ this.policy ]),
					]),
					E('div', {}, [
						E('dt', {}, [ E('label', { for: 'agh-time' }, [ _('Router local time') ]) ]),
						E('dd', {}, [
							this.updateTime,
							E('p', { class: 'adguardhome-help' }, [
								_('System cron runs this schedule even when AdGuard Home is disabled.'),
							]),
							this.updateHelp,
						]),
					]),
				]),
				E('div', { class: 'adguardhome-actions' }, [ this.saveSchedule, this.scheduleMessage ]),
				this.scheduleWarning,
			]),
		]);
		pageScope.attach(root, () => this.dismissConfirmation?.());
		this.update(state);
		if (state?.busy)
			this.run();
		return root;
	},

	updateSchedule(action) {
		const state = this.state;
		const policy = this.policy.value;
		const off = policy === 'auto_off';
		const unavailable = state?.auto_check && !state.scheduler_ready;
		const notes = [];
		if (state) {
			if (!this.working)
				this.scheduleDirty = !scheduleMatches(state, policy, this.updateTime.value);
			if (unavailable)
				notes.push(_('The schedule is inactive. Check the system cron service and save the schedule again.'));
			if (state.auto_update && state.held_version && (!state.latest || state.latest === state.held_version))
				notes.push(_('Automatic updates skip version %s after a rollback or failure. You can install it manually.').format(state.held_version));
		}
		this.scheduleWarning.hidden = !notes.length;
		this.scheduleWarning.textContent = notes.join(' ');
		this.policy.disabled = this.check.disabled;
		this.updateTime.disabled = this.policy.disabled || off;
		const invalidTime = !this.updateTime.disabled && !TIME.test(this.updateTime.value);
		this.saveSchedule.disabled = this.policy.disabled || invalidTime || (!this.scheduleDirty && !unavailable);
		this.updateHelp.hidden = policy !== 'auto_update';
		this.scheduleMessage.className = 'adguardhome-draft';
		this.scheduleMessage.textContent = action?.startsWith('auto_') ? _('Saving schedule…')
			: invalidTime ? _('Enter a valid time (HH:MM).')
			: this.scheduleDirty ? _('Unsaved changes') : '';
		this.pageScope.setDraft(this.scheduleDirty);
	},

	update(state, warning, action) {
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
			if (unmanaged && !warning)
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
			cells.operation.textContent = operationLabel(state, this.working, action);
		}

		const locked = !state || this.working || state.busy || state.recovery_pending === true || !L.hasViewPermission();
		this.check.disabled = locked;
		// Refreshes and in-flight snapshots must not replace an unsaved policy.
		if (!this.scheduleDirty) {
			this.policy.value = savedPolicy(state);
			this.updateTime.value = state?.update_time || '';
		}
		this.updateSchedule(state?.busy ? state.action : action);
		this.install.textContent = unmanaged ? _('Verify and adopt') : state?.installed === '' ? _('Install') : _('Update');
		this.install.disabled = locked || !state.available || !state.latest || !state.arch || state.check_result !== 'ok';
		this.rollback.disabled = locked || unmanaged || !state.installed || !state.previous;
		this.refresh.disabled = this.working;
		this.notice.hidden = !warning;
		this.notice.textContent = warning || '';
	},

	confirmChange(action) {
		const automatic = action === 'auto_update';
		const rollback = action === 'rollback';
		const button = automatic ? this.saveSchedule : rollback ? this.rollback : this.install;
		if (button.disabled || !L.hasViewPermission() || !operation.isPageActive(this.pageScope))
			return;
		this.dismissConfirmation?.();
		const version = automatic ? '' : rollback ? this.state.previous : this.state.latest;
		const title = automatic ? _('Enable automatic updates') : button.textContent;
		const adopt = !automatic && this.state.installed === 'unknown';
		let text;
		if (automatic)
			text = _('Automatically install new stable releases starting at %s each day (router local time)?').format(this.updateTime.value);
		else if (rollback)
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
		const schedule = action?.startsWith('auto_');
		if (action && (!L.hasViewPermission() || !this.state || this.state.busy || this.state.recovery_pending === true ||
		    (schedule && (this.saveSchedule.disabled || this.policy.value !== action)) ||
		    (action === 'install' && (this.install.disabled || version !== this.state.latest)) ||
		    (action === 'rollback' && (this.rollback.disabled || version !== this.state.previous))))
			return;

		this.dismissConfirmation?.();
		// Disabling preserves the saved clock for next time. Ignore any pending time edit.
		const time = !schedule ? '' : action === 'auto_off' ? this.state.update_time : this.updateTime.value;
		this.working = true;
		this.update(this.state, null, action);
		let warning, state, token, outcome;
		try {
			if (action) {
				const reply = await operation.requestActive(() => callCoreAction(action, version, time), scope);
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
			// Cron may already have replaced the last operation. Use the save
			// receipt only for this request, leaving the new job's result intact.
			const receipt = schedule && token && state?.saved_schedule_token === token;
			outcome = receipt ? 'ok' : state?.result;
			if (token && !receipt && (state?.token !== token || state.action !== action))
				warning = UNCONFIRMED;
			else if (token && outcome === 'busy')
				warning = RESULTS.get('busy');
			else if (token && schedule && outcome === 'ok' && !scheduleMatches(state, action, time))
				warning = _('The saved schedule differs from your request. Check the current settings.');
		} catch (error) {
			if (operation.isPageInactiveError(error))
				return;
			if (!warning && (action || this.state?.busy))
				warning = UNCONFIRMED;
			state = null;
		}
		if (operation.isPageActive(scope)) {
			this.working = false;
			if (schedule && state)
				this.scheduleDirty = false;
			this.update(state, schedule ? null : warning);
			if (schedule) {
				// Mobile users can be a full screen away from the operation row.
				const saved = !warning && outcome === 'ok';
				this.scheduleMessage.className = saved ? 'adguardhome-help' : 'adguardhome-draft';
				this.scheduleMessage.textContent = saved ? _('Schedule saved.')
					: warning || RESULTS.get(outcome) || UNCONFIRMED;
			}
		}
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null,
});
