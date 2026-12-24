// SPDX-License-Identifier: Apache-2.0

'use strict';

'require baseclass';
'require ui';

const DEFAULT_RESULT_DISPLAY_SECONDS = 3;
const JOB_POLL_INTERVAL = 2000;
const JOB_POLL_LIMIT = 180;

// LuCI themes may switch views in the same document. Intercept ordinary
// navigation links while dirty, and leave reloads and tab closes to the browser.
// Keep only a dirty bit, never a second copy of an editor or credential field.
function guardDraft(scope) {
	let dismiss;
	const beforeUnload = event => {
		if (scope.active()) {
			event.preventDefault();
			event.returnValue = true;
		}
	};
	const follow = event => {
		if (event.defaultPrevented || event.button !== 0 || event.ctrlKey || event.metaKey ||
		    event.shiftKey || event.altKey || !scope.active())
			return;
		const link = event.target.closest?.('a[href]');
		const raw = link?.getAttribute('href');
		if (!raw || raw.startsWith('#') || (link.target && link.target !== '_self') ||
		    link.hasAttribute('download') || !/^https?:$/.test(link.protocol) ||
		    link.origin !== window.location.origin)
			return;
		event.preventDefault();
		event.stopImmediatePropagation();
		dismiss?.();
		const href = link.href;
		const close = () => {
			if (dismiss !== close)
				return false;
			dismiss = null;
			const visible = buttons.isConnected && (!buttons.closest('#modal_overlay') || buttons.closest('.modal-overlay-active'));
			buttons.remove();
			if (visible)
				ui.hideModal();
			return visible;
		};
		const buttons = E('div', { class: 'right' }, [
			E('button', { class: 'cbi-button', type: 'button', click: close }, _('Cancel')),
			' ', E('button', {
				class: 'cbi-button cbi-button-negative', type: 'button',
				click: () => {
					if (close() && scope.active()) {
						scope.setDraft(false);
						window.location.assign(href);
					}
				},
			}, _('Discard and leave')),
		]);
		dismiss = close;
		ui.showModal(_('Discard unsaved changes?'), [ buttons ]);
	};
	window.addEventListener('beforeunload', beforeUnload);
	window.addEventListener('click', follow, true);
	return () => {
		window.removeEventListener('beforeunload', beforeUnload);
		window.removeEventListener('click', follow, true);
		dismiss?.();
	};
}

return baseclass.extend({
	_timer: null,
	_feedback: null,
	_modalContent: null,
	_generation: 0,
	_scopeGeneration: 0,
	_activeScope: null,
	_pageHideGuard: null,
	_pageShowGuard: null,
	_bfcacheReloading: false,

	// Let short writes finish before the first read. A YAML change can
	// restart the core, so check at 1, 3 and 4 seconds. Both schedules
	// rejoin the normal cadence without adding requests to long jobs.
	writeDelays: [ 650, 1350 ],
	yamlChangeDelays: [ 1000, 2000, 1000 ],

	stylesheet() {
		return L.resource('adguardhome/style.css') + '?v=8d357c1eb0a6';
	},

	_installPageShowGuard() {
		if (this._pageShowGuard != null)
			return;

		this._pageShowGuard = event => {
			if (event?.persisted !== true || this._bfcacheReloading)
				return;

			// A page restored from the back-forward cache retains its old
			// promises, timers and form snapshot.  Rebuild the LuCI view instead
			// of reactivating an obsolete scope and allowing stale XHR results to
			// update it.
			this._bfcacheReloading = true;
			window.location.reload();
		};
		window.addEventListener('pageshow', this._pageShowGuard);
	},

	createPageScope() {
		this._installPageShowGuard();

		// Switching LuCI views in the same document never fires pagehide.
		// Release the old view immediately, even if it is never rendered again.
		if (this._pageHideGuard != null) {
			window.removeEventListener('pagehide', this._pageHideGuard);
			this._pageHideGuard();
			this._hide();
		}

		const generation = ++this._scopeGeneration;
		let hidden = false;
		let root = null;
		let dispose = null;
		let awaitingMount = false;
		let mountFrame = null;
		let releaseDraft = null;

		const scope = {
			setDraft(dirty) {
				if (dirty && !releaseDraft && scope.active())
					releaseDraft = guardDraft(scope);
				else if (!dirty && releaseDraft) {
					releaseDraft();
					releaseDraft = null;
				}
			},

			attach(node, cleanup) {
				root = node;
				dispose = cleanup;
				// LuCI inserts the view in a promise continuation before the
				// first frame. Navigation can remove it again by that frame.
				awaitingMount = node.isConnected !== true;
				if (node.isConnected === false && window.requestAnimationFrame)
					mountFrame = window.requestAnimationFrame(() => {
						mountFrame = null;
						awaitingMount = false;
						scope.active();
					});
				return node;
			},

			active: () => {
				if (hidden || generation !== this._scopeGeneration)
					return false;

				if (root == null)
					return true;

				const connected = root.isConnected === true ||
					(document.documentElement?.contains(root) === true);
				if (connected)
					awaitingMount = false;
				if (awaitingMount || connected)
					return true;

				// Navigation outside the plugin need not create another scope.
				// Retire this one permanently, even if its DOM is reattached.
				window.removeEventListener('pagehide', this._pageHideGuard);
				this._pageHideGuard();
				this._hide();
				return false;
			},
		};

		this._pageHideGuard = () => {
			if (hidden)
				return;
			hidden = true;
			root = null;
			scope.setDraft(false);
			if (mountFrame != null) {
				window.cancelAnimationFrame(mountFrame);
				mountFrame = null;
			}
			if (this._activeScope === scope) {
				this._clearTimer();
				this._generation++;
			}
			const cleanup = dispose;
			dispose = null;
			cleanup?.();
		};
		window.addEventListener('pagehide', this._pageHideGuard, { once: true });

		this._activeScope = scope;
		return scope;
	},

	isPageActive(scope) {
		const target = scope ?? this._activeScope;
		return target == null || target.active();
	},

	pageInactiveError() {
		const error = new Error('AdGuard Home view is no longer active');
		error.pageInactive = true;
		return error;
	},

	isPageInactiveError(error) {
		return error?.pageInactive === true;
	},

	abandonInactiveLoad(error) {
		if (!this.isPageInactiveError(error))
			throw error;

		// LuCI has no view-unload callback. Keeping an obsolete load chain
		// pending prevents its base View continuation from replacing the DOM
		// after a newer view has already been instantiated.
		return new Promise(() => { });
	},

	async requestActive(requestFn, scope) {
		if (!this.isPageActive(scope))
			throw this.pageInactiveError();

		try {
			return await requestFn();
		} finally {
			if (!this.isPageActive(scope))
				throw this.pageInactiveError();
		}
	},

	async waitForJob(statusFn, token, scope, messages, makeError = message => new Error(message), earlyDelays = []) {
		let consecutiveErrors = 0;
		let lastError = null;

		// Only short, visible operations need faster reads. Keep the full
		// normal retry allowance for slow devices and back off on errors.
		const delays = document.hidden ? [] : earlyDelays;
		let delayBudget = JOB_POLL_INTERVAL * JOB_POLL_LIMIT - (delays[0] || 0);
		if (delays.length)
			await new Promise(resolve => window.setTimeout(resolve, delays[0]));

		for (let attempt = 0; delayBudget > 0; attempt++) {
			let result = null;
			try {
				result = await this.requestActive(() => statusFn(token), scope);
				consecutiveErrors = 0;
				lastError = null;
			} catch (error) {
				if (this.isPageInactiveError(error))
					throw error;
				lastError = error;
				if (++consecutiveErrors >= 6)
					break;
			}

			if (result != null) {
				if (result.state === 'done') {
					// A truncated terminal reply cannot prove it is safe to retry.
					if (typeof result.ok !== 'boolean' ||
					    (result.indeterminate != null && typeof result.indeterminate !== 'boolean'))
						throw makeError(messages.unknown);
					return result;
				}
				if (typeof result.error === 'string' && result.error)
					throw makeError(_(result.error));
				if (result.state !== 'pending' && result.state !== 'running')
					throw makeError(messages.unknown);
			} else if (lastError == null) {
				throw makeError(messages.unknown);
			}

			const next = !lastError && !document.hidden && delays[attempt + 1];
			const interval = Math.min(delayBudget, next || JOB_POLL_INTERVAL);
			delayBudget -= interval;
			await new Promise(resolve => window.setTimeout(resolve, interval));
		}

		throw makeError(lastError
			? messages.unavailable.format(String(lastError?.message ?? lastError))
			: messages.pending);
	},

	_clearTimer() {
		if (this._feedback) {
			this._feedback.textContent = '';
			this._feedback = null;
		}
		if (this._timer != null) {
			window.clearTimeout(this._timer);
			this._timer = null;
		}
	},

	_ticketActive(ticket) {
		return ticket == null ||
			(ticket.scope === this._activeScope &&
			 ticket.generation === this._generation &&
			 this.isPageActive(ticket.scope));
	},

	_show(type, message) {
		const classes = [ 'alert-message', type ];
		if (type === 'notice')
			classes.push('spinning');

		const content = E('p', {}, [ message ]);
		const generation = this._generation;
		const modal = ui.showModal('', type === 'error' ? [ content,
			E('div', { class: 'right' }, E('button', {
				class: 'cbi-button',
				type: 'button',
				click: () => {
					if (generation === this._generation && this.isPageActive())
						this._hide();
				},
			}, _('Close'))),
		] : content, ...classes);
		// LuCI creates an empty heading which Argon renders as a colored bar.
		modal.firstElementChild.remove();
		this._modalContent = content;
	},

	_hide() {
		// LuCI reuses the same dialog for all views. A late completion
		// or close event must not dismiss another prompt in its place.
		const content = this._modalContent;
		this._modalContent = null;
		if (content && content.isConnected !== false)
			ui.hideModal();
	},

	start(message) {
		this._clearTimer();
		const generation = ++this._generation;
		const ticket = { generation, scope: this._activeScope };
		if (this._ticketActive(ticket))
			this._show('notice', String(message ?? _('Applying configuration changes…')));
		return ticket;
	},

	success(message, ticket, feedback) {
		if (!this._ticketActive(ticket))
			return;
		this._clearTimer();
		const generation = ++this._generation;
		if (!this.isPageActive())
			return;
		// Only pending operations need the overlay. Even a missing status
		// region must not make the next navigation click dismiss a modal.
		this._hide();
		if (!feedback?.isConnected)
			return;
		this._feedback = feedback;
		feedback.textContent = String(message ?? _('Configuration changes applied.'));

		const configured = Number(L.env?.apply_display);
		const seconds = Number.isFinite(configured) && configured > 0
			? configured
			: DEFAULT_RESULT_DISPLAY_SECONDS;
		this._timer = window.setTimeout(() => {
			if (generation === this._generation)
				this._clearTimer();
		}, seconds * 1000);
	},

	failure(message, ticket) {
		if (!this._ticketActive(ticket))
			return;
		this._clearTimer();
		this._generation++;
		if (!this.isPageActive())
			return;
		this._show('error', String(message ?? _('Unknown error')));
	},
});
