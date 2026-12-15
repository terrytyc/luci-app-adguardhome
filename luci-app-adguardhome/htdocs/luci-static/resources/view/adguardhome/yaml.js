// SPDX-License-Identifier: Apache-2.0

'use strict';

'require adguardhome.operation as operation';
'require rpc';
'require ui';
'require view';

// ponytail: keep large files on the native textarea instead of rebuilding a full syntax DOM.
const MAX_HIGHLIGHT_LENGTH = 128 * 1024;
const MAX_HIGHLIGHT_LINES = 5000;
const MAX_CONFIG_BYTES = 512 * 1024;
// WebKit can give one very long line different widths in a textarea and pre.
const MAX_HIGHLIGHT_LINE_LENGTH = 32 * 1024;
const HIGHLIGHT_RESUME_DELAY = 500;

const callGetYaml = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_yaml',
	expect: { '': { content: '', sha256: '', content_sha256: '', path: '' } },
	reject: true,
});

const callSetYaml = rpc.declare({
	object: 'luci.adguardhome',
	method: 'set_yaml',
	params: [ 'content', 'sha256' ],
	expect: { '': {} },
	reject: true,
});

const callResetYaml = rpc.declare({
	object: 'luci.adguardhome',
	method: 'reset_yaml',
	params: [ 'sha256' ],
	expect: { '': { content: '' } },
	reject: true,
});

const callGetYamlUpdate = rpc.declare({
	object: 'luci.adguardhome',
	method: 'get_yaml_update',
	params: [ 'token' ],
	expect: { '': { state: '', ok: false, sha256: '', restarted: false } },
	reject: true,
});

function normalizeYaml(result) {
	// The backend never returns an empty file. Do not turn a missing body
	// into an empty but writable editor, especially on a post-save read.
	if (typeof result?.error === 'string' && result.error)
		throw new Error(_(result.error));
	if (typeof result?.content !== 'string' || !result.content ||
	    typeof result.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(result.sha256))
		throw new Error(_('The YAML configuration is unavailable.'));
	return {
		content: result.content.replace(/\r\n?/g, '\n'),
		sha256: result.sha256,
		contentHash: typeof result?.content_sha256 === 'string' ? result.content_sha256 : '',
		path: typeof result?.path === 'string' ? result.path : '',
	};
}

function errorMessage(error) {
	return String(error?.message ?? error ?? _('Unknown error'));
}

function uncertainYamlUpdateError(message = _('The YAML update outcome is unknown. Reload the page before editing it again.')) {
	const error = new Error(message);
	error.yamlUpdateUncertain = true;
	return error;
}

function validYamlPayload(content) {
	// Match update_yaml() before LuCI serializes a large RPC request. A
	// UTF-16 code unit uses at most three bytes after UTF-8 encoding.
	return !!content && content.length <= MAX_CONFIG_BYTES && !content.includes('\0') &&
		(content.length * 3 <= MAX_CONFIG_BYTES || new TextEncoder().encode(content).length <= MAX_CONFIG_BYTES);
}

function escapeHtml(value) {
	return String(value).replace(/[&<>"']/g, character => ({
		'&': '&amp;',
		'<': '&lt;',
		'>': '&gt;',
		'"': '&quot;',
		"'": '&#39;',
	})[character]);
}

function yamlLineOffsets(line) {
	let quote = '', colon = -1;
	for (let i = 0; i < line.length; i++) {
		const character = line[i];
		if (quote === '"' && character === '\\') {
			i++;
			continue;
		}
		if (quote === "'" && character === "'" && line[i + 1] === "'") {
			i++;
			continue;
		}
		if (quote) {
			if (character === quote)
				quote = '';
			continue;
		}
		if ((character === '"' || character === "'") && (i === 0 || /[\s,\[{]/.test(line[i - 1])))
			quote = character;
		else if (character === '#' && (i === 0 || /\s/.test(line[i - 1])))
			return { colon, commentOffset: i };
		// A block mapping needs separation after ':' (URLs and DNS ports don't have it).
		else if (colon < 0 && character === ':' && (i + 1 === line.length || /[ \t]/.test(line[i + 1])))
			colon = i;
	}
	return { colon, commentOffset: -1 };
}

function yamlToken(type, value) {
	return `<span class="adguardhome-yaml-${type}">${escapeHtml(value)}</span>`;
}

// ponytail: presentation-only common scalars; the backend remains the YAML parser.
function highlightYamlScalar(value) {
	value = String(value);
	const trimmed = value.trimStart();
	const leading = value.slice(0, value.length - trimmed.length);
	const scalar = trimmed.trimEnd();
	let type = '';

	if (/^(?:true|false|null|~)$/i.test(scalar))
		type = 'literal';
	else if (/^[-+]?(?:0|[1-9]\d*)(?:\.\d+)?(?:e[-+]?\d+)?$/i.test(scalar))
		type = 'number';
	else if (/^(?:"(?:[^"\\]|\\.)*"|'(?:[^']|'')*'|[^\s,[\]{}]+)$/.test(scalar))
		type = 'scalar';

	return escapeHtml(leading) + (type ? yamlToken(type, scalar) : escapeHtml(scalar)) + escapeHtml(trimmed.slice(scalar.length));
}

function highlightYamlLine(line) {
	const { colon, commentOffset } = yamlLineOffsets(line);
	const content = commentOffset < 0 ? line : line.slice(0, commentOffset);
	const comment = commentOffset < 0 ? '' : line.slice(commentOffset);
	const prefix = content.match(/^\s*(?:-\s+)?/)[0];
	const key = colon > prefix.length ? content.slice(prefix.length, colon).trimEnd() : '';
	const mapping = key && key[0] !== '#';
	const sequence = mapping ? null : content.match(/^(\s*-\s+)([\s\S]*)$/);
	let highlighted;

	if (mapping) {
		highlighted = escapeHtml(prefix) + yamlToken('key', key) +
			escapeHtml(content.slice(prefix.length + key.length, colon + 1)) +
			highlightYamlScalar(content.slice(colon + 1));
	} else if (sequence) {
		highlighted = escapeHtml(sequence[1]) + highlightYamlScalar(sequence[2]);
	} else {
		highlighted = highlightYamlScalar(content);
	}

	return highlighted + (comment ? yamlToken('comment', comment) : '');
}

function highlightYaml(lines, activeLine) {
	return lines.map((line, index) =>
		`<span class="adguardhome-yaml-line${index === activeLine ? ' active' : ''}">${highlightYamlLine(line) || '&#8203;'}</span>`
	).join('');
}

function yamlActiveLine(content, cursor) {
	let activeLine = 0;
	for (let offset = content.indexOf('\n'); offset >= 0 && offset < cursor;
	     offset = content.indexOf('\n', offset)) {
		// Skip runs of empty lines without calling indexOf for every byte.
		do {
			activeLine++;
			offset++;
		} while (offset < cursor && content.charCodeAt(offset) === 10);
	}
	return activeLine;
}

function yamlSelectionLine(editor, content) {
	const cursor = editor.selectionDirection === 'backward'
		? editor.selectionStart : editor.selectionEnd ?? editor.selectionStart;
	return yamlActiveLine(content, cursor ?? 0);
}

function fitsYamlHighlight(lines, length, scale = 1) {
	const maxLine = MAX_HIGHLIGHT_LINE_LENGTH * scale;
	return lines && lines.length <= MAX_HIGHLIGHT_LINES * scale && length <= MAX_HIGHLIGHT_LENGTH * scale &&
		(length <= maxLine || !lines.some(line => line.length > maxLine));
}

function yamlTextOrigin(element) {
	const bounds = element.getBoundingClientRect();
	const style = window.getComputedStyle(element);
	return {
		x: bounds.left + parseFloat(style.borderLeftWidth) + parseFloat(style.paddingLeft) - element.scrollLeft,
		y: bounds.top + parseFloat(style.borderTopWidth) + parseFloat(style.paddingTop) - element.scrollTop,
		style,
	};
}

function yamlTextWidthsMatch(editor, layer, editorStyle, layerStyle) {
	const typography = [ 'fontFamily', 'fontSize', 'fontStyle', 'fontWeight', 'fontStretch',
		'fontFeatureSettings', 'fontVariationSettings', 'letterSpacing', 'wordSpacing',
		'lineHeight', 'tabSize', 'textIndent', 'textTransform', 'textAlign', 'direction' ];
	if (typography.some(key => editorStyle[key] !== layerStyle[key]))
		return false;

	// A theme can also change only the nested syntax spans. Measure a fixed
	// line in both renderers on layout checks, never on each keystroke.
	const sample = 'WiMi_key_0123456789: 53335 # example text';
	const hidden = 'position:absolute;visibility:hidden;pointer-events:none;left:0;top:0;min-width:0;';
	const input = E('textarea', {
		wrap: 'off', tabindex: '-1', 'aria-hidden': 'true',
		style: hidden + 'width:1px;height:1px;padding:0;border:0;overflow:hidden;white-space:pre;',
	}, [ sample ]);
	for (const key of typography)
		input.style[key] = editorStyle[key];
	const row = E('span', { class: 'adguardhome-yaml-line active', style: hidden + 'width:max-content;' });
	try {
		editor.before(input);
		layer.append(row);
		for (const text of [ sample, 'address: example.test', 'enabled: false' ]) {
			input.value = text;
			row.innerHTML = highlightYamlLine(text);
			if (Math.abs(input.scrollWidth - row.offsetWidth) > 1 ||
			    Math.abs(row.offsetHeight - parseFloat(editorStyle.lineHeight)) > 1)
				return false;
		}
		return true;
	} finally {
		row.remove();
		input.remove();
	}
}

return view.extend({
	async load() {
		const pageScope = operation.createPageScope();
		this.pageScope = pageScope;
		try {
			const result = normalizeYaml(await operation.requestActive(
				callGetYaml,
				pageScope,
			));
			return { ...result, pageScope };
		} catch (error) {
			if (operation.isPageInactiveError(error))
				return operation.abandonInactiveLoad(error);
			return { content: '', sha256: '', path: '', error, pageScope };
		}
	},

	render(result) {
		const pageScope = result.pageScope;
		if (!operation.isPageActive(pageScope))
			return operation.abandonInactiveLoad(operation.pageInactiveError());

		this.yamlHash = result.sha256;
		this.yamlPath = result.path;
		this.loadedYaml = result.content;
		this.operationBusy = false;
		this.yamlMisaligned = false;
		this.yamlStylesLoaded = false;
		this.yamlComposing = false;
		let layoutFrame = null;
		const checkLayout = () => {
			if (layoutFrame != null || !operation.isPageActive(pageScope))
				return;
			layoutFrame = window.requestAnimationFrame(() => {
				layoutFrame = null;
				if (!operation.isPageActive(pageScope))
					return;
				this.measureYamlGutter();
				this.checkYamlAlignment();
			});
		};
		const beforeUnload = event => {
			if (!operation.isPageActive(pageScope) || !this.hasDraft())
				return;
			event.preventDefault();
			event.returnValue = '';
		};
		this.yamlBeforeUnload = beforeUnload;
		const dispose = () => {
			this.dismissYamlConfirmation?.();
			window.removeEventListener('beforeunload', beforeUnload);
			window.removeEventListener('resize', checkLayout);
			window.removeEventListener('orientationchange', checkLayout);
			window.document?.fonts?.removeEventListener('loadingdone', checkLayout);
			resizeObserver?.disconnect();
			if (layoutFrame != null)
				window.cancelAnimationFrame(layoutFrame);
			if (this.yamlRefreshFrame != null) {
				window.cancelAnimationFrame(this.yamlRefreshFrame);
				this.yamlRefreshFrame = null;
			}
			this.cancelHighlightResume();
		};
		window.addEventListener('resize', checkLayout);
		window.addEventListener('orientationchange', checkLayout);
		window.document?.fonts?.addEventListener('loadingdone', checkLayout);
		this.editorNotice = E('p', { class: 'alert-message error', role: 'status', hidden: true });
		this.draftStatus = E('span', { class: 'adguardhome-yaml-draft', role: 'status', hidden: true }, _('Unsaved changes'));
		this.highlightNotice = E('span', { hidden: true }, [
			_('Syntax highlighting is off for large files or very long lines. Editing and validation remain available.'), ' ',
		]);
		this.yamlLineNumbers = E('pre', {
			class: 'adguardhome-yaml-lines',
			'aria-hidden': 'true',
		});
		this.yamlHighlight = E('pre', {
			class: 'adguardhome-yaml-highlight',
			'aria-hidden': 'true',
		});
		this.yamlEditor = E('textarea', {
			class: 'adguardhome-editor',
			'aria-label': _('YAML Configuration'),
			rows: 32,
			spellcheck: 'false',
			autocapitalize: 'none',
			autocorrect: 'off',
			wrap: 'off',
			readonly: result.error || !result.sha256 || !L.hasViewPermission() ? 'readonly' : null,
			input: () => {
				if (!operation.isPageActive(pageScope))
					return;
				this.dismissYamlConfirmation?.();
				this.scheduleYamlEditorRefresh();
			},
			compositionstart: () => {
				this.yamlComposing = true;
				this.cancelHighlightResume();
			},
			compositionend: () => {
				this.yamlComposing = false;
				this.scheduleYamlEditorRefresh();
			},
			focus: checkLayout,
			scroll: () => this.syncYamlEditorScroll(),
			click: () => this.updateActiveYamlLine(),
			keyup: () => this.updateActiveYamlLine(),
			select: () => this.updateActiveYamlLine(),
			selectionchange: () => this.updateActiveYamlLine(),
		});
		// Avoid retaining the original file in a textarea defaultValue text
		// node after a reload, including credentials from an old revision.
		this.yamlEditor.value = result.content;
		this.yamlEditor.setSelectionRange?.(0, 0);
		// Both layers start at x=0 in a separate viewport. The gutter never
		// contributes to the native textarea's padding or scroll offset.
		this.yamlViewport = E('div', { class: 'adguardhome-yaml-viewport' }, [
			this.yamlHighlight,
			this.yamlEditor,
		]);
		this.yamlEditorFrame = E('div', { class: 'adguardhome-yaml-editor' }, [
			this.yamlLineNumbers,
			this.yamlViewport,
		]);
		const resizeObserver = window.ResizeObserver ? new window.ResizeObserver(checkLayout) : null;
		resizeObserver?.observe(this.yamlEditorFrame);
		this.yamlLineCount = null;
		this.yamlLineHeight = 21;
		this.yamlVisibleLines = 64;
		this.yamlFirstLine = 0;
		this.yamlLines = null;
		this.yamlPlainText = null;
		this.refreshYamlEditor();
		this.pathValue = E('span', {}, [ result.path || _('Unavailable') ]);
		this.saveButton = E('button', {
			class: 'cbi-button cbi-button-positive',
			type: 'button',
			disabled: result.error || !result.sha256 || !L.hasViewPermission() ? 'disabled' : null,
			click: ui.createHandlerFn(this, 'handleSaveClick'),
		}, _('Validate, Save & Apply'));
		this.resetButton = E('button', {
			class: 'cbi-button',
			type: 'button',
			disabled: result.error || !result.sha256 || !L.hasViewPermission() ? 'disabled' : null,
			click: ui.createHandlerFn(this, 'resetYaml'),
		}, _('Load Template'));
		this.reloadButton = E('button', {
			class: 'cbi-button',
			type: 'button',
			click: ui.createHandlerFn(this, 'handleReload'),
		}, _('Reload from disk'));

		if (result.error && operation.isPageActive(pageScope)) {
			ui.addNotification(null, E('p', {}, [
				_('Unable to read the YAML configuration: %s').format(errorMessage(result.error)) ]), 'error');
		}
		if (result.error || !result.sha256)
			this.invalidateYamlEditor(result.error
				? _('Unable to read the YAML configuration: %s').format(errorMessage(result.error))
				: _('The YAML configuration is unavailable.'));

		const root = E('div', { class: 'adguardhome-view' }, [
			E('link', {
				rel: 'stylesheet',
				href: operation.stylesheet(),
				load: () => {
					if (operation.isPageActive(pageScope)) {
						this.yamlStylesLoaded = true;
						checkLayout();
					}
				},
				error: () => {
					if (operation.isPageActive(pageScope)) {
						this.yamlMisaligned = true;
						this.refreshYamlEditor();
					}
				},
			}),
			E('h2', {}, _('AdGuard Home')),
			E('div', { class: 'cbi-map-descr' }, [
				_('Edit the active AdGuard Home configuration file directly.'),
				' ',
				_('Saving validates and atomically applies the YAML. A running service is restarted; a disabled service remains stopped.'),
			]),
			E('div', { class: 'cbi-section' }, [
				E('div', { class: 'adguardhome-yaml-heading' }, [
					E('h3', {}, _('YAML Configuration')),
					this.draftStatus,
				]),
				E('p', { class: 'adguardhome-yaml-path' }, this.pathValue),
				this.editorNotice,
				this.yamlEditorFrame,
				E('p', { class: 'adguardhome-help' }, [ this.highlightNotice,
					_('Load Template changes only the editor. The active configuration stays unchanged until Validate, Save & Apply.') ]),
				E('div', { class: 'cbi-page-actions adguardhome-actions' }, [
					E('div', { class: 'adguardhome-actions-secondary' }, [
						this.reloadButton,
						this.resetButton,
					]),
					this.saveButton,
				]),
			]),
		]);
		return pageScope.attach(root, dispose);
	},

	confirmYaml(title, text, label, action, style = 'action') {
		this.dismissYamlConfirmation?.();
		const scope = this.pageScope;
		// Also catch value replacements which do not dispatch an input event.
		// Release the reference as soon as this prompt is retired.
		let draft = this.yamlEditor.value;
		const dismiss = () => {
			if (this.dismissYamlConfirmation !== dismiss)
				return false;
			this.dismissYamlConfirmation = null;
			const unchanged = this.yamlEditor.value === draft;
			draft = null;
			// LuCI replaces the dialog contents on show, but only hides the
			// overlay on close. Retire our handlers even in a hidden modal.
			const visible = accept.isConnected !== false &&
				(!accept.closest?.('#modal_overlay') || accept.closest('.modal-overlay-active'));
			buttons.remove?.();
			if (!unchanged && operation.isPageActive(scope))
				this.scheduleYamlEditorRefresh();
			if (!visible)
				return false;
			ui.hideModal();
			return unchanged && operation.isPageActive(scope);
		};
		const accept = E('button', {
			class: 'cbi-button cbi-button-' + style, type: 'button',
			click: () => { if (dismiss()) return action(); },
		}, label);
		const buttons = E('div', { class: 'right' }, [
			E('button', { class: 'cbi-button', type: 'button', click: dismiss }, _('Cancel')),
			' ', accept,
		]);
		this.dismissYamlConfirmation = dismiss;
		ui.showModal(title, [ E('p', {}, text), buttons ]);
	},

	async handleReload(discardDraft = false) {
		const scope = this.pageScope;
		if (this.operationBusy || !operation.isPageActive(scope))
			return;
		if (discardDraft !== true && this.hasDraft()) {
			this.confirmYaml(_('Discard unsaved changes?'),
				_('Reloading from disk will replace your unsaved editor text.'),
				_('Reload from disk'), () => this.handleReload(true));
			return;
		}
		this.setBusy(true);
		try {
			await this.reloadYaml();
		} catch (error) {
			if (operation.isPageInactiveError(error))
				return;
			this.invalidateYamlEditor(_('Unable to read the YAML configuration: %s').format(errorMessage(error)));
			ui.addNotification(null, E('p', {}, [
				_('Unable to read the YAML configuration: %s').format(errorMessage(error)) ]), 'error');
		} finally {
			if (operation.isPageActive(scope))
				this.setBusy(false);
		}
	},

	async reloadYaml(saved = null) {
		const result = normalizeYaml(await operation.requestActive(
			callGetYaml,
			this.pageScope,
		));
		// The job reports the final bytes after any core migration. The CAS
		// revision also includes the path and is only used for the next save.
		if (saved && (!saved.path || result.path !== saved.path || result.contentHash !== saved.contentHash))
			return false;

		this.yamlEditor.value = result.content;
		this.loadedYaml = result.content;
		this.yamlHash = result.sha256;
		this.yamlPath = result.path;
		this.pathValue.textContent = result.path || _('Unavailable');
		this.editorNotice.hidden = true;
		this.editorNotice.textContent = '';
		this.refreshYamlEditor();
		this.yamlEditor.readOnly = this.operationBusy || !this.yamlHash || !L.hasViewPermission();
		return true;
	},

	hasDraft() {
		return this.yamlEditor.value !== this.loadedYaml;
	},

	updateDraftStatus() {
		const dirty = this.hasDraft();
		if (this.draftStatus.hidden === !dirty)
			return;
		this.draftStatus.hidden = !dirty;
		if (this.yamlBeforeUnload) {
			if (dirty)
				window.addEventListener('beforeunload', this.yamlBeforeUnload);
			else
				window.removeEventListener('beforeunload', this.yamlBeforeUnload);
		}
	},

	scheduleYamlEditorRefresh() {
		this.updateDraftStatus();
		this.cancelHighlightResume();
		if (this.yamlRefreshFrame != null)
			return;

		const scope = this.pageScope;
		this.yamlRefreshFrame = window.requestAnimationFrame(() => {
			this.yamlRefreshFrame = null;
			if (operation.isPageActive(scope))
				this.refreshYamlEditor();
		});
	},

	checkYamlAlignment() {
		if (!this.yamlStylesLoaded || this.yamlPlainText || !this.yamlEditor.isConnected)
			return;
		this.syncYamlEditorScroll();
		const editor = yamlTextOrigin(this.yamlEditor);
		const highlight = yamlTextOrigin(this.yamlHighlight);
		if (Math.abs(editor.x - highlight.x) > 1 || Math.abs(editor.y - highlight.y) > 1 ||
		    !yamlTextWidthsMatch(this.yamlEditor, this.yamlHighlight, editor.style, highlight.style)) {
			// Keep the same native textarea, selection, undo stack and draft.
			this.yamlMisaligned = true;
			this.refreshYamlEditor();
		}
	},

	renderYamlLines(lines, activeLine) {
		const previous = this.yamlLines;
		const layer = this.yamlHighlight;
		const rows = layer.children;
		// A large cut or template replacement can leave only a few lines.
		// Replace the small mirror in one operation and keep the native
		// textarea (selection, undo history and composition) untouched.
		if (!previous || rows.length !== previous.length ||
		    (previous.length >= 128 && lines.length * 2 <= previous.length)) {
			layer.innerHTML = highlightYaml(lines, activeLine);
			return;
		}

		if (previous.length === lines.length) {
			// Preserve unchanged nodes on typing. For a paste or reload,
			// parse the changed block once instead of rewriting each row.
			let first = -1, last = -1, changed = 0;
			for (let i = 0; i < lines.length; i++) {
				if (lines[i] !== previous[i]) {
					if (first < 0)
						first = i;
					last = i;
					changed++;
				}
			}
			if (changed >= 64) {
				if (first === 0 && last === lines.length - 1) {
					layer.innerHTML = highlightYaml(lines, activeLine);
					return;
				}
				rows[this.activeYamlLine].classList.remove('active');
				const range = layer.ownerDocument.createRange();
				range.setStartBefore(rows[first]);
				range.setEndAfter(rows[last]);
				const block = range.createContextualFragment(highlightYaml(lines.slice(first, last + 1), -1));
				range.deleteContents();
				range.insertNode(block);
				rows[activeLine].classList.add('active');
				return;
			}
			for (let i = first; i >= 0 && i <= last; i++)
				if (lines[i] !== previous[i])
					rows[i].innerHTML = highlightYamlLine(lines[i]) || '&#8203;';
			if (this.activeYamlLine === activeLine)
				return;
			rows[this.activeYamlLine].classList.remove('active');
		} else {
			// Preserve the unchanged prefix and suffix when splitting, joining,
			// pasting or undoing lines. Each line is tokenized independently.
			let first = 0, end = lines.length, oldEnd = previous.length;
			while (first < end && first < oldEnd && lines[first] === previous[first])
				first++;
			while (end > first && oldEnd > first && lines[end - 1] === previous[oldEnd - 1]) {
				end--;
				oldEnd--;
			}
			rows[this.activeYamlLine].classList.remove('active');
			if (oldEnd - first >= 64) {
				const range = layer.ownerDocument.createRange();
				range.setStartBefore(rows[first]);
				range.setEndAfter(rows[oldEnd - 1]);
				range.deleteContents();
			} else {
				for (let i = oldEnd - 1; i >= first; i--)
					rows[i].remove();
			}
			if (end > first) {
				const html = highlightYaml(lines.slice(first, end), -1);
				if (rows[first])
					rows[first].insertAdjacentHTML('beforebegin', html);
				else
					layer.insertAdjacentHTML('beforeend', html);
			}
		}
		rows[activeLine].classList.add('active');
	},

	cancelHighlightResume() {
		if (this.yamlResumeTimer != null) {
			window.clearTimeout(this.yamlResumeTimer);
			this.yamlResumeTimer = null;
		}
	},

	refreshYamlEditor(resume = false) {
		this.cancelHighlightResume();
		if (this.yamlRefreshFrame != null) {
			window.cancelAnimationFrame(this.yamlRefreshFrame);
			this.yamlRefreshFrame = null;
		}

		const content = String(this.yamlEditor.value ?? '');
		// Count before splitting. A 128 KiB paste can contain 131073 lines
		// even though it fits the character limit for syntax highlighting.
		const count = yamlActiveLine(content, content.length) + 1;
		const lines = this.yamlMisaligned || count > MAX_HIGHLIGHT_LINES || content.length > MAX_HIGHLIGHT_LENGTH
			? null : content.split('\n');
		let plainText = !fitsYamlHighlight(lines, content.length);
		// Keep the native editor while typing near a limit. Restore once after
		// an idle period, or immediately if the draft has shrunk substantially.
		if (!plainText && this.yamlPlainText && !resume &&
		    (this.yamlComposing || !fitsYamlHighlight(lines, content.length, 0.9))) {
			plainText = true;
			if (!this.yamlComposing) {
				const scope = this.pageScope;
				this.yamlResumeTimer = window.setTimeout(() => {
					this.yamlResumeTimer = null;
					if (operation.isPageActive(scope))
						this.refreshYamlEditor(true);
				}, HIGHLIGHT_RESUME_DELAY);
			}
		}
		const activeLine = plainText ? 0 : yamlSelectionLine(this.yamlEditor, content);

		const left = this.yamlEditor.scrollLeft, top = this.yamlEditor.scrollTop;
		const switching = plainText !== this.yamlPlainText;
		if (count !== this.yamlLineCount) {
			this.yamlEditorFrame.style.setProperty('--adguardhome-yaml-gutter',
				`max(2.25rem, calc(${String(count).length}ch + 1rem))`);
			this.yamlLineCount = count;
		}
		this.yamlEditorFrame.classList.toggle('adguardhome-yaml-plain', plainText);
		this.highlightNotice.hidden = this.yamlMisaligned || !plainText;
		if (!plainText)
			this.renderYamlLines(lines, activeLine);
		else if (switching)
			this.yamlHighlight.innerHTML = '';
		this.yamlLines = plainText ? null : lines;
		this.yamlPlainText = plainText;
		this.activeYamlLine = activeLine;
		if (switching) {
			this.yamlEditor.scrollLeft = left;
			this.yamlEditor.scrollTop = top;
		}
		this.syncYamlEditorScroll(left, top);
		this.updateDraftStatus();
		// A large file can shrink below the limit without another focus event.
		if (switching && !plainText)
			this.checkYamlAlignment();
	},

	updateActiveYamlLine() {
		if (this.yamlRefreshFrame != null || this.yamlPlainText)
			return;

		const content = String(this.yamlEditor.value ?? '');
		const activeLine = yamlSelectionLine(this.yamlEditor, content);

		// selectionchange can run before input after a multiline insertion.
		// Until the next redraw, only the old rows exist in the mirror.
		const rows = this.yamlHighlight.children;
		if (activeLine === this.activeYamlLine || !rows[activeLine])
			return;
		rows[this.activeYamlLine]?.classList.remove('active');
		rows[activeLine].classList.add('active');
		this.activeYamlLine = activeLine;
	},

	measureYamlGutter() {
		if (!this.yamlEditor.isConnected || !this.yamlStylesLoaded)
			return;
		// Stale stylesheets predate the separate viewport. Keep text visible
		// without relying on their old transparent overlay or mobile rules.
		if (!this.yamlMisaligned && window.getComputedStyle(this.yamlViewport).position === 'static') {
			this.yamlEditorFrame.style.fontSize = '16px';
			this.yamlMisaligned = true;
			this.refreshYamlEditor();
		}
		const height = parseFloat(window.getComputedStyle(this.yamlEditor).lineHeight);
		if (height > 0) {
			this.yamlLineHeight = height;
			this.yamlVisibleLines = Math.ceil(this.yamlEditor.clientHeight / height) + 1;
		}
		this.syncYamlEditorScroll();
	},

	syncYamlEditorScroll(left = this.yamlEditor.scrollLeft, top = this.yamlEditor.scrollTop) {
		// Bound line-number text for newline-heavy files. Keep a buffer on
		// both sides so ordinary scrolling only updates the transform.
		const total = this.yamlLineCount;
		const windowed = total > MAX_HIGHLIGHT_LINES ||
			(this.yamlPlainText && !this.yamlMisaligned && total > this.yamlVisibleLines + 64);
		const size = windowed ? this.yamlVisibleLines + 64 : total;
		const offset = windowed ? Math.max(0, Math.floor(top / this.yamlLineHeight)) : 0;
		const start = windowed ? Math.max(0, Math.floor(offset / 32) * 32 - 32) : 0;
		const end = Math.min(total, start + size);
		if (this.yamlFirstLine !== start + 1 || this.yamlLastLine !== end) {
			this.yamlFirstLine = start + 1;
			this.yamlLastLine = end;
			this.yamlLineNumbers.textContent = Array.from({ length: end - start },
				(_, i) => start + i + 1).join('\n');
		}
		this.yamlLineNumbers.style.transform = `translateY(${start * this.yamlLineHeight - top}px)`;
		if (!this.yamlPlainText)
			this.yamlHighlight.style.transform = `translate(${-left}px, ${-top}px)`;
	},

	invalidateYamlEditor(reason = _('The YAML configuration is unavailable.')) {
		this.yamlHash = '';
		this.yamlEditor.readOnly = true;
		this.editorNotice.textContent = `${reason} ${_('Use Reload from disk before editing again.')}`;
		this.editorNotice.hidden = false;
	},

	setBusy(busy) {
		if (busy)
			this.dismissYamlConfirmation?.();
		this.operationBusy = busy === true;
		this.yamlEditor.readOnly = this.operationBusy || !this.yamlHash || !L.hasViewPermission();
		this.reloadButton.disabled = this.operationBusy;
		this.saveButton.disabled = this.operationBusy || !this.yamlHash || !L.hasViewPermission();
		this.resetButton.disabled = this.operationBusy || !this.yamlHash || !L.hasViewPermission();
	},

	handleSaveClick() {
		if (!this.yamlHash || this.operationBusy || !operation.isPageActive(this.pageScope) || !L.hasViewPermission())
			return;
		this.confirmYaml(_('Save YAML Configuration'),
			_('The configuration will be validated and applied atomically. A running service will restart; a disabled service will remain stopped. Continue?'),
			_('Validate, Save & Apply'), () => this.saveYaml(), 'positive');
	},

	async saveYaml() {
		const scope = this.pageScope;
		if (!this.yamlHash || this.operationBusy || !operation.isPageActive(scope) || !L.hasViewPermission())
			return;

		const content = String(this.yamlEditor.value ?? '').replace(/\r\n?/g, '\n');
		if (!validYamlPayload(content)) {
			operation.failure(_('YAML must be nonempty, contain no NUL characters and fit within 512 KiB in UTF-8.'));
			return;
		}

		this.setBusy(true);
		const path = this.yamlPath;
		const operationTicket = operation.start();

		try {
			const accepted = await operation.requestActive(() => callSetYaml(content, this.yamlHash), scope)
				.catch(error => {
					if (operation.isPageInactiveError(error))
						throw error;
					throw uncertainYamlUpdateError();
				});
			if (typeof accepted?.error === 'string' && accepted.error)
				throw new Error(_(accepted.error));
			if (accepted?.accepted === false)
				throw new Error(_('The server did not accept the YAML update job.'));
			if (accepted?.accepted !== true || typeof accepted.token !== 'string' || !/^[0-9a-f]{32}$/.test(accepted.token))
				throw uncertainYamlUpdateError();

			const result = await this.waitForYamlUpdate(accepted.token, scope);
			if (result?.indeterminate === true)
				throw uncertainYamlUpdateError(typeof result?.error === 'string' && result.error
					? _(result.error)
					: undefined);
			if (result?.ok === true &&
			    (typeof result.sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(result.sha256)))
				throw uncertainYamlUpdateError(_('The YAML update succeeded, but its result could not be verified. Reload the page before editing it again.'));
			if (result?.ok !== true)
				throw new Error(typeof result?.error === 'string' && result.error
					? _(result.error)
					: _('The server rejected the YAML configuration. Check its syntax and protected settings.'));

			this.invalidateYamlEditor();
			try {
				if (!await this.reloadYaml({ path, contentHash: result.sha256 })) {
					this.invalidateYamlEditor(_('YAML was saved. The editor could not verify that the current path and content still match the saved file. Your draft has been kept.'));
					operation.failure(this.editorNotice.textContent, operationTicket);
					return;
				}
			} catch (error) {
				if (operation.isPageInactiveError(error) || !operation.isPageActive(scope))
					return;
				this.invalidateYamlEditor(_('Unable to read the YAML configuration: %s').format(errorMessage(error)));
				operation.failure(
					_('The YAML configuration was saved and applied, but the editor could not reload it: %s. Refresh this page before editing again.').format(errorMessage(error)),
					operationTicket,
				);
				return;
			}
			operation.success(undefined, operationTicket);
		} catch (error) {
			if (operation.isPageInactiveError(error) || !operation.isPageActive(scope))
				return;
			if (error?.yamlUpdateUncertain === true)
				this.invalidateYamlEditor(errorMessage(error));
			operation.failure(
				_('Unable to save the YAML configuration: %s').format(errorMessage(error)),
				operationTicket,
			);
		} finally {
			if (operation.isPageActive(scope))
				this.setBusy(false);
		}
	},

	async resetYaml(discardDraft = false) {
		const scope = this.pageScope;
		if (!this.yamlHash || this.operationBusy || !operation.isPageActive(scope) || !L.hasViewPermission())
			return;
		if (discardDraft !== true && this.hasDraft()) {
			this.confirmYaml(_('Discard unsaved changes?'),
				_('Loading the template will replace your unsaved editor text.'),
				_('Load Template'), () => this.resetYaml(true));
			return;
		}

		this.setBusy(true);
		try {
			const template = await callResetYaml(this.yamlHash);
			if (!operation.isPageActive(scope))
				return;
			if (typeof template?.error === 'string' && template.error)
				throw new Error(_(template.error));
			if (typeof template?.content !== 'string' || !template.content)
				throw new Error(_('The packaged YAML template is unavailable.'));

			// Keep yamlHash unchanged: it still represents the active file revision
			// that set_yaml must compare when the user later saves this editor text.
			this.yamlEditor.value = template.content;
			this.refreshYamlEditor();
		} catch (error) {
			if (!operation.isPageActive(scope))
				return;
			operation.failure(
				_('Unable to load the YAML template: %s').format(errorMessage(error)),
			);
		} finally {
			if (operation.isPageActive(scope))
				this.setBusy(false);
		}
	},

	async waitForYamlUpdate(token, scope) {
		return operation.waitForJob(callGetYamlUpdate, token, scope, {
			unknown: _('The YAML update returned an unknown job state.'),
			unavailable: _('The YAML update is still running, but its status is temporarily unavailable: %s. Do not submit it again; reload this page later.'),
			pending: _('The YAML update is still running. Do not submit it again; reload this page later.'),
		}, uncertainYamlUpdateError);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null,
});
