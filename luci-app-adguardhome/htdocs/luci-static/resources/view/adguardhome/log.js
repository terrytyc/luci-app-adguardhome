// SPDX-License-Identifier: Apache-2.0

'use strict';

'require adguardhome.operation as operation';
'require rpc';
'require ui';
'require view';

const DEFAULT_LINES = 100;
const VALID_LINE_COUNTS = [ 100, 300, 500 ];
const LOG_SOURCES = [ 'core', 'plugin' ];

const callGetLog = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_log',
	params: [ 'source', 'lines' ],
	expect: { '': {} },
	reject: true,
});

function normalizeLineCount(value) {
	const lines = Number(value);
	return VALID_LINE_COUNTS.includes(lines) ? lines : DEFAULT_LINES;
}

function normalizeLog(result) {
	if (typeof result?.error === 'string' && result.error)
		throw new Error(result.error);
	if (typeof result?.log !== 'string' || !Number.isInteger(result.lines) || result.lines < 0)
		throw new Error(_('The log source response was invalid.'));
	return { log: result.log, lines: result.lines, source: result.source };
}

function errorMessage(error) {
	return String(error?.message ?? error ?? _('Unknown error'));
}

function sourceErrorMessage(source, error) {
	const reason = _(errorMessage(error));
	return source === 'plugin'
		? _('Unable to read the plugin runtime log: %s').format(reason)
		: _('Unable to read the AdGuard Home core log: %s').format(reason);
}

async function fetchLogs(lines, scope) {
	let reply;
	try {
		reply = await operation.requestActive(() => callGetLog('both', lines), scope);
	} catch (error) {
		if (operation.isPageInactiveError(error))
			throw error;
		reply = { error: errorMessage(error) };
	}
	const logs = {};
	for (const source of LOG_SOURCES) {
		try {
			if (reply?.error)
				throw new Error(reply.error);
			// Only near the ubus size ceiling do we need a second call.
			const value = reply?.[source]?.retry === true
				? await operation.requestActive(() => callGetLog(source, lines), scope)
				: reply?.[source];
			if (!value || (!value.error && value.source !== source))
				throw new Error(_('The log source response was invalid.'));
			logs[source] = normalizeLog(value);
		} catch (error) {
			if (operation.isPageInactiveError(error))
				throw error;
			logs[source] = { log: '', lines: 0, source, error };
		}
	}
	return logs;
}

function logOutput(result) {
	const output = E('textarea', {
		class: 'cbi-input-textarea adguardhome-log-output',
		'aria-label': result.source === 'plugin' ? _('Plugin Runtime Log') : _('AdGuard Home Core Log'),
		readonly: 'readonly',
		rows: result.log ? 20 : 1,
		spellcheck: 'false',
		wrap: 'off',
	});
	output.value = result.error ? '' : result.log || _('No log output.');
	return output;
}

function logSummary(lines, result) {
	return E('span', { 'aria-live': 'polite', class: result.error ? 'label warning' : null },
		result.error ? _('Unable to read the system log')
			: _('Showing up to %d lines (%d returned).').format(lines, result.lines));
}

return view.extend({
	async load() {
		const pageScope = operation.createPageScope();
		this.pageScope = pageScope;
		try {
			const { core, plugin } = await fetchLogs(DEFAULT_LINES, pageScope);
			return { core, plugin, pageScope };
		} catch (error) {
			return operation.abandonInactiveLoad(error);
		}
	},

	render(result) {
		const pageScope = result.pageScope;
		if (!operation.isPageActive(pageScope))
			return operation.abandonInactiveLoad(operation.pageInactiveError());

		this.refreshing = false;
		this.failedSources = new Set();
		this.logOutputs = {
			core: logOutput(result.core),
			plugin: logOutput(result.plugin),
		};
		this.logSummaries = {
			core: logSummary(DEFAULT_LINES, result.core),
			plugin: logSummary(DEFAULT_LINES, result.plugin),
		};
		this.lineSelect = E('select', {
			class: 'cbi-input-select',
			change: () => this.handleRefresh(),
		}, VALID_LINE_COUNTS.map((lines) => E('option', {
			value: String(lines),
			selected: lines === DEFAULT_LINES ? 'selected' : null,
		}, _('%d lines').format(lines))));
		this.refreshButton = E('button', {
			class: 'cbi-button cbi-button-action',
			type: 'button',
			click: ui.createHandlerFn(this, 'handleRefresh'),
		}, _('Refresh'));
		const wrapInput = E('input', {
			type: 'checkbox',
			change: event => {
				for (const source of LOG_SOURCES)
					this.logOutputs[source].wrap = event.target.checked ? 'soft' : 'off';
			},
		});

		for (const source of LOG_SOURCES) {
			if (!result[source].error ||
			    operation.isPageInactiveError(result[source].error) ||
			    !operation.isPageActive(pageScope))
				continue;

			this.failedSources.add(source);
			ui.addNotification(null, E('p', {}, [
				sourceErrorMessage(source, result[source].error) ]), 'error');
		}

		const root = E('div', { class: 'adguardhome-view' }, [
			E('link', { rel: 'stylesheet', href: operation.stylesheet() }),
			E('h2', {}, _('AdGuard Home')),
			E('div', { class: 'cbi-map-descr' },
				_('View recent core and plugin messages from the system log. The newest entries are shown first, and this page is read-only.')),
			E('div', { class: 'cbi-section' }, [
				E('div', { class: 'adguardhome-actions adguardhome-log-toolbar' }, [
					E('label', {}, [ _('Lines:'), this.lineSelect ]),
					E('label', {}, [ _('Wrap lines'), wrapInput ]),
					this.refreshButton,
				]),
			]),
			E('details', { class: 'cbi-section', open: true }, [
				E('summary', {}, _('AdGuard Home Core Log')),
				E('p', { class: 'adguardhome-help' }, [ this.logSummaries.core ]),
				this.logOutputs.core,
			]),
			E('details', { class: 'cbi-section', open: true }, [
				E('summary', {}, _('Plugin Runtime Log')),
				E('p', { class: 'adguardhome-help' }, [ this.logSummaries.plugin ]),
				this.logOutputs.plugin,
			]),
		]);
		return pageScope.attach(root);
	},

	async handleRefresh() {
		const scope = this.pageScope;
		if (this.refreshing || !operation.isPageActive(scope))
			return;

		const lines = normalizeLineCount(this.lineSelect.value);
		this.refreshing = true;
		this.lineSelect.disabled = true;
		this.refreshButton.disabled = true;

		try {
			const results = await fetchLogs(lines, scope);
			if (!operation.isPageActive(scope))
				return;

			const failures = [];

			for (const source of LOG_SOURCES) {
				const result = results[source];
				const summary = this.logSummaries[source];
				if (result.error) {
					// Keep the last good output and notify once per outage.
					if (!this.failedSources.has(source)) {
						this.failedSources.add(source);
						summary.className = 'label warning';
						summary.textContent = _('Refresh failed. Showing the previous result.');
						failures.push(sourceErrorMessage(source, result.error));
					}
					continue;
				}

				if (this.failedSources.delete(source))
					summary.className = '';
				this.logOutputs[source].value = result.log || _('No log output.');
				this.logOutputs[source].rows = result.log ? 20 : 1;
				this.logOutputs[source].scrollTop = 0;
				summary.textContent =
					_('Showing up to %d lines (%d returned).').format(lines, result.lines);
			}

			if (failures.length)
				ui.addNotification(null, E('p', {}, [ failures.join(' ') ]), 'error');
		} catch (error) {
			if (operation.isPageInactiveError(error))
				return;
			ui.addNotification(null, E('p', {}, [ errorMessage(error) ]), 'error');
		} finally {
			if (operation.isPageActive(scope)) {
				this.refreshing = false;
				this.lineSelect.disabled = false;
				this.refreshButton.disabled = false;
			}
		}
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null,
});
