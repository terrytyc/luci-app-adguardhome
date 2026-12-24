// SPDX-License-Identifier: Apache-2.0
'use strict';

// Run with Node + Playwright. AGH_BROWSERS defaults to webkit,msedge.
// Optional AGH_ARGON_DIR contains argon-base.css and argon-admin.css.
// AGH_LEGACY_CSS and AGH_APK_CSS accept local, unmodified style.css files.
// AGH_APK_RESOURCES optionally tests the corresponding packaged JS too.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const playwright = require('playwright');

const resources = path.resolve(__dirname, '../../luci-app-adguardhome/htdocs/luci-static/resources');
const read = filename => fs.readFileSync(filename, 'utf8');
function readPackagedEditor(root) {
	const dir = path.join(root, 'view/adguardhome');
	const views = fs.readdirSync(dir).filter(name => /^yaml(?:_\d+_\d+_\d+)?\.js$/.test(name));
	assert.equal(views.length, 1, 'Expected a single packaged editor');
	const view = read(path.join(dir, views[0]));
	const module = view.match(/require adguardhome\.(operation(?:_\d+_\d+_\d+)?) as operation/);
	assert.ok(module, 'Expected the editor to declare its status module');
	return { view, operation: read(path.join(root, 'adguardhome', module[1] + '.js')) };
}
const sources = {
	view: read(path.join(resources, 'view/adguardhome/yaml.js')),
	operation: read(path.join(resources, 'adguardhome/operation.js')),
};
const css = read(path.join(resources, 'adguardhome/style.css'));
const hash = content => crypto.createHash('sha256').update(content).digest('hex');
const version = hash(css.replace(/\r\n/g, '\n')).slice(0, 12);
const argon = process.env.AGH_ARGON_DIR ? [ 'argon-base.css', 'argon-admin.css' ]
	.map(name => read(path.join(process.env.AGH_ARGON_DIR, name))) : [];
const styles = [
	[ 'source', css ],
	[ 'legacy', process.env.AGH_LEGACY_CSS ? read(process.env.AGH_LEGACY_CSS)
		: css + '\n.adguardhome-view .adguardhome-yaml-highlight { left: 3rem; }' ],
];
if (process.env.AGH_APK_CSS)
	styles.push([ 'apk', read(process.env.AGH_APK_CSS) ]);

// Exercise the real load, render, input and stylesheet callbacks. Only LuCI
// helpers and the YAML RPCs are stubbed. All requests stay inside Playwright.
async function mount(page, stylesheet, label) {
	const requests = [];
	await page.route('**/*', route => {
		const url = new URL(route.request().url());
		if (url.hostname === 'luci.invalid' && url.pathname === '/adguardhome/style.css') {
			requests.push(url.search);
			return route.fulfill({ contentType: 'text/css', body: stylesheet });
		}
		return route.abort();
	});
	await page.setContent('<!doctype html><base href="https://luci.invalid/">' +
		'<meta name="viewport" content="width=device-width,initial-scale=1">' +
		'<body data-page="admin-services-adguardhome-yaml"><main id="view"></main></body>');
	for (const content of argon)
		await page.addStyleTag({ content });
	await page.evaluate(async sources => {
		const E = (name, attrs = {}, children = []) => {
			const node = document.createElement(name);
			for (const [ key, value ] of Object.entries(attrs)) {
				if (typeof value === 'function')
					node.addEventListener(key, value);
				else if (value != null)
					node.setAttribute(key, value);
			}
			node.append(...(Array.isArray(children) ? children : [ children ]));
			return node;
		};
		const L = { resource: value => value, hasViewPermission: () => true };
		const overlay = E('div', { id: 'modal_overlay' });
		overlay.style.cssText = 'position:fixed;inset:0;z-index:9999;place-items:center;display:none';
		document.body.append(overlay);
		const ui = {
			createHandlerFn: (view, method) => () => view[method](),
			showModal(title, children) {
				const dialog = E('div', {}, [ E('h4', {}, title) ].concat(children));
				overlay.replaceChildren(dialog);
				document.body.classList.add('modal-overlay-active');
				overlay.style.display = 'grid';
				return dialog;
			},
			hideModal() {
				document.body.classList.remove('modal-overlay-active');
				overlay.style.display = 'none';
			},
		};
		const extend = { extend: definition => definition };
		let content = 'dns:\n  port: 53335\n';
		const digest = 'd'.repeat(64);
		const rpc = { declare: ({ method }) => async next => {
			if (method === 'get_yaml')
				return { content, sha256: 'a'.repeat(64), content_sha256: digest, path: '/fixture/AdGuardHome.yaml' };
			if (method === 'set_yaml') {
				content = next;
				return { accepted: true, token: 'c'.repeat(32) };
			}
			if (method === 'get_yaml_update')
				return { state: 'done', ok: true, sha256: digest };
			throw new Error('Unexpected RPC ' + method);
		} };
		const operation = new Function('baseclass', 'ui', 'L', 'E', '_', sources.operation)(
			extend, ui, L, E, text => text);
		const app = window.app = new Function('view', 'rpc', 'operation', 'ui', 'L', 'E', '_', sources.view)(
			extend, rpc, operation, ui, L, E, text => text);
		const root = app.render(await app.load());
		const ready = new Promise((resolve, reject) => {
			root.querySelector('link').addEventListener('load', resolve);
			root.querySelector('link').addEventListener('error', () => reject(new Error('CSS failed')));
		});
		document.querySelector('#view').append(root);
		await ready;
		window.frame = () => new Promise(resolve => requestAnimationFrame(resolve));
		await window.frame();
		await window.frame();
	}, label === 'apk' && process.env.AGH_APK_RESOURCES ? readPackagedEditor(process.env.AGH_APK_RESOURCES) : sources);
	assert.deepEqual(requests, [ '?v=' + version ]);
}

async function checkMode(page, native, mobile) {
	const mode = await page.evaluate(() => {
		const { yamlEditor: editor, yamlLineNumbers: gutter, yamlHighlight: layer } = app;
		const computed = getComputedStyle(editor);
		return {
			native: app.yamlPlainText,
			gutter: gutter.getBoundingClientRect().width > 0 && !!gutter.textContent,
			gap: editor.getBoundingClientRect().left - gutter.getBoundingClientRect().right,
			rowHeight: getComputedStyle(gutter).lineHeight === computed.lineHeight,
			highlight: layer.getBoundingClientRect().width > 0 || !!layer.childElementCount,
			visible: ![ computed.color, computed.webkitTextFillColor ].includes('rgba(0, 0, 0, 0)'),
			font: parseFloat(computed.fontSize),
		};
	});
	assert.equal(mode.native, native);
	assert.equal(mode.gutter, true);
	assert.ok(Math.abs(mode.gap) <= 1, 'the gutter must end where native editing starts');
	assert.equal(mode.rowHeight, true);
	assert.equal(mode.highlight, !native);
	assert.equal(mode.visible, native);
	if (mobile)
		assert.ok(mode.font >= 16);
}

async function checkCaret(page, mobile) {
	// Click just beyond the last glyph of line ten. On a mismatched overlay
	// this position can resolve to a different column than the visible text.
	const point = await page.evaluate(async () => {
		const editor = app.yamlEditor;
		const lines = Array.from({ length: 60 }, (_, i) => i === 9 ? '    port: 6060' : '# example');
		editor.value = lines.join('\n');
		app.refreshYamlEditor();
		editor.focus();
		editor.setSelectionRange(0, 0);
		editor.scrollIntoView({ block: 'center' });
		const style = getComputedStyle(editor);
		const lineHeight = parseFloat(style.lineHeight);
		editor.scrollTop = 6 * lineHeight;
		await window.frame();
		app.syncYamlEditorScroll();
		if (!app.yamlPlainText) {
			const range = document.createRange();
			range.selectNodeContents(app.yamlHighlight.children[9]);
			const box = range.getBoundingClientRect();
			const gutter = app.yamlLineNumbers.firstChild;
			const tenth = gutter.data.indexOf('\n10\n') + 1;
			range.setStart(gutter, tenth);
			range.setEnd(gutter, tenth + 2);
			const number = range.getBoundingClientRect();
			if (Math.abs(number.top - box.top) > 1 || number.right > editor.getBoundingClientRect().left)
				throw new Error('Line ten must be aligned with the highlighted row, outside the editable area');
			return { x: box.right + 1, y: box.top + box.height / 2 };
		}
		const glyph = document.createElement('span');
		Object.assign(glyph.style, { position: 'fixed', visibility: 'hidden', whiteSpace: 'pre',
			fontFamily: style.fontFamily, fontSize: style.fontSize, fontWeight: style.fontWeight });
		glyph.textContent = lines[9];
		document.body.append(glyph);
		const width = glyph.getBoundingClientRect().width;
		glyph.remove();
		const box = editor.getBoundingClientRect();
		return {
			x: box.left + parseFloat(style.borderLeftWidth) + parseFloat(style.paddingLeft) + width + 1,
			y: box.top + parseFloat(style.borderTopWidth) + parseFloat(style.paddingTop) + 9.5 * lineHeight - editor.scrollTop,
		};
	});
	if (mobile)
		await page.touchscreen.tap(point.x, point.y);
	else
		await page.mouse.click(point.x, point.y);
	await page.keyboard.insertText('X');
	assert.equal(await page.evaluate(() => app.yamlEditor.value.split('\n')[9]), '    port: 6060X');
	await page.evaluate(() => app.reloadYaml());
}

async function checkLimits(page) {
	const result = await page.evaluate(async () => {
		const { yamlEditor: editor, yamlLineNumbers: gutter } = app;
		const states = [];
		for (const text of [ 'x'.repeat(32768), 'x'.repeat(32769), 'a\n'.repeat(9999) + 'end', 'short: true' ]) {
			editor.value = text;
			app.refreshYamlEditor();
			editor.scrollTop = editor.scrollHeight;
			await window.frame();
			await window.frame();
			const labels = gutter.textContent.split('\n');
			if (labels.length > 200 || gutter.getBoundingClientRect().width === 0)
				throw new Error('Expected a visible, bounded line-number column');
			states.push([ app.yamlPlainText, labels.at(-1), app.yamlHighlight.childElementCount ]);
		}
		return states;
	});
	assert.deepEqual(result, [ [ false, '1', 1 ], [ true, '1', 0 ], [ true, '10000', 0 ], [ false, '1', 1 ] ]);
	await page.evaluate(() => app.reloadYaml());
}

async function checkSelection(page) {
	const keys = await page.evaluate(() => {
		const editor = app.yamlEditor;
		editor.value = 'dns:\n  upstream_dns:\n    - https://dns.example/dns-query\n' +
			'    - "[::1]:5353"\n    - 127.0.0.1:5353\n    - tls://dns.example\n  port: 53335';
		editor.focus();
		editor.setSelectionRange(7, 7);
		app.refreshYamlEditor();
		return Array.from(app.yamlHighlight.querySelectorAll('.adguardhome-yaml-key'), node => node.textContent);
	});
	assert.deepEqual(keys, [ 'dns', 'upstream_dns', 'port' ]);
	for (const [ key, expected ] of [
		[ 'Shift+ArrowDown', 3 ], [ 'Shift+ArrowDown', 4 ], [ 'ArrowRight', 4 ], [ 'Shift+ArrowUp', 3 ],
	]) {
		await page.keyboard.press(key);
		const rows = await page.evaluate(async () => {
			await window.frame();
			const editor = app.yamlEditor;
			const focus = editor.selectionDirection === 'backward' ? editor.selectionStart : editor.selectionEnd;
			const layer = app.yamlHighlight;
			return [ editor.value.slice(0, focus).split('\n').length,
				1 + Array.from(layer.children).indexOf(layer.querySelector('.active')) ];
		});
		assert.deepEqual(rows, [ expected, expected ], key);
	}
	await page.evaluate(() => app.reloadYaml());
}

async function checkHighlightResume(page) {
	const snapshot = await page.evaluate(async () => {
		const editor = app.yamlEditor;
		const text = 'user_rules:\n' + '  - "||site.example^"\n'.repeat(4998);
		editor.value = text;
		app.refreshYamlEditor();
		if (app.yamlHighlight.childElementCount !== 5000)
			throw new Error('Expected highlighting at exactly 5000 lines');
		for (let i = 0; i < 3; i++) {
			for (const extra of [ '\n', '' ]) {
				editor.setRangeText(extra, text.length, editor.value.length, 'end');
				editor.dispatchEvent(new InputEvent('input'));
				await window.frame();
				if (app.yamlHighlight.childElementCount || !app.yamlPlainText ||
				    app.yamlLineNumbers.textContent.split('\n').length > 200)
					throw new Error('Repeated threshold crossings should only refresh the visible line numbers');
			}
		}
		editor.setSelectionRange(450, 486, 'forward');
		editor.scrollTop = 340;
		app.syncYamlEditorScroll();
		window.limitSnapshot = () => [ editor === app.yamlEditor, editor.value === text,
			editor.selectionStart, editor.selectionEnd, editor.selectionDirection, editor.scrollTop, app.hasDraft() ];
		return window.limitSnapshot();
	});
	assert.ok(snapshot[5] > 0 && snapshot[6]);
	await page.waitForFunction(() => !app.yamlPlainText && app.yamlHighlight.childElementCount === 5000);
	assert.deepEqual(await page.evaluate(() => window.limitSnapshot()), snapshot);
	await page.evaluate(() => {
		delete window.limitSnapshot;
		const editor = app.yamlEditor, layer = app.yamlHighlight;
		const original = editor.value, first = layer.firstElementChild, last = layer.lastElementChild;
		const observer = new MutationObserver(() => {});
		observer.observe(layer, { childList: true, subtree: true });
		for (const partial of [ true, false ]) {
			const rows = original.split('\n').map((text, index) =>
				partial && (index < 500 || index > 4400) ? text : '  - "||other.test' + index + '^"');
			editor.value = rows.join('\n');
			editor.setSelectionRange(31, 700, 'backward');
			editor.scrollTop = 320;
			const top = editor.scrollTop;
			app.refreshYamlEditor();
			if (observer.takeRecords().filter(record => record.addedNodes.length).length > 2 ||
			    layer.childElementCount !== 5000 || layer.children[1379].textContent !== rows[1379] ||
			    editor !== app.yamlEditor || editor.selectionDirection !== 'backward' ||
			    editor.selectionStart !== 31 || editor.selectionEnd !== 700 || editor.scrollTop !== top ||
			    !layer.children[app.activeYamlLine].classList.contains('active') ||
			    layer.querySelectorAll('.active').length !== 1)
				throw new Error('Large equal-line replacement lost state or rebuilt rows individually');
			if (partial && (layer.firstElementChild !== first || layer.lastElementChild !== last))
				throw new Error('Unchanged syntax nodes were lost');
		}
		// Shrink in two steps to exercise both range removal and rebuilding
		// a tiny mirror, keeping one native editor and the original selection.
		for (const count of [ 3500, 2 ]) {
			const value = editor.value.split('\n').slice(0, count).join('\n');
			editor.setRangeText('', value.length, editor.value.length, 'end');
			app.refreshYamlEditor();
			if (editor !== app.yamlEditor || editor.selectionStart !== value.length ||
			    layer.childElementCount !== count || !layer.lastElementChild.classList.contains('active') ||
			    app.yamlLineCount !== count || layer.querySelectorAll('.active').length !== 1)
				throw new Error('Bulk removal lost the native caret or line count');
			if (count === 2 && observer.takeRecords().filter(record => record.removedNodes.length).length > 2)
				throw new Error('Large cut removed syntax nodes individually');
			observer.takeRecords();
		}
		observer.disconnect();
		return app.reloadYaml();
	});
}

async function checkDraft(page, mobile, native, override) {
	const editor = page.locator('textarea');
	if (mobile)
		await editor.tap();
	else
		await editor.click();
	await editor.press('Control+End');
	await page.keyboard.insertText('safe: <img>\n');
	await page.evaluate(() => window.frame());
	assert.match(await editor.inputValue(), /safe: <img>\n$/);
	assert.equal(await page.locator('.adguardhome-yaml-highlight img').count(), 0);
	if (!native)
		assert.equal(await page.locator('.adguardhome-yaml-line').nth(2).textContent(), 'safe: <img>');
	await editor.press('Control+z');
	await page.evaluate(() => window.frame());
	assert.equal(await editor.inputValue(), 'dns:\n  port: 53335\n');
	if (!native) {
		assert.equal(await page.locator('.adguardhome-yaml-line').count(), 3);
		const correct = await page.evaluate(async () => {
			const { yamlEditor: editor, yamlHighlight: layer } = app;
			const first = layer.firstElementChild, last = layer.lastElementChild;
			editor.setRangeText('  note: 初稿\n', 5, 5, 'end');
			editor.dispatchEvent(new InputEvent('input', { inputType: 'insertFromPaste' }));
			await window.frame();
			editor.setRangeText('修订', 13, 15, 'end');
			editor.dispatchEvent(new InputEvent('input', { inputType: 'insertCompositionText', isComposing: true }));
			await window.frame();
			return layer.childElementCount === 4 && layer.children[1].textContent === '  note: 修订' &&
				layer.children[2].textContent === '  port: 53335' &&
				layer.firstElementChild === first && layer.lastElementChild === last &&
				layer.querySelectorAll('.active').length === 1;
		});
		assert.equal(correct, true, 'multiline paste and composition must preserve unaffected rows');
	}
	const snapshot = await page.evaluate(async () => {
		const editor = window.original = app.yamlEditor;
		editor.value = Array.from({ length: 96 }, (_, i) => 'key_' + i + ': ' + 'test'.repeat(55)).join('\n');
		editor.dispatchEvent(new InputEvent('input', { inputType: 'insertFromPaste' }));
		await window.frame();
		editor.setSelectionRange(4700, 4710, 'backward');
		editor.scrollTop = 340;
		editor.scrollLeft = 130;
		app.syncYamlEditorScroll();
		await window.frame();
		window.snapshot = () => [ editor === app.yamlEditor, editor.value, editor.selectionStart, editor.selectionEnd,
			editor.selectionDirection, editor.scrollLeft, editor.scrollTop, app.hasDraft() ];
		return window.snapshot();
	});
	assert.ok(snapshot[5] > 0 && snapshot[6] > 0 && snapshot[7]);
	await page.evaluate(async () => {
		window.dispatchEvent(new Event('orientationchange'));
		await window.frame();
	});
	await checkMode(page, native, mobile);
	if (!native) {
		// A late theme override may shift the origin, character spacing or
		// only a nested syntax token. In every case preserve the scrolled draft.
		await page.addStyleTag({ content: override ?? '.adguardhome-yaml-highlight { padding-left: 60px !important; }' });
		await page.evaluate(async () => {
			window.dispatchEvent(new Event('resize'));
			await window.frame();
		});
		await checkMode(page, true, false);
		assert.equal(await page.locator('textarea').count(), 1, 'temporary layout probes must be removed');
	}
	assert.deepEqual(await page.evaluate(() => window.snapshot()), snapshot);
}

async function checkSaveNavigation(page, mobile) {
	await page.locator('textarea').fill('dns:\n  port: 5354\n');
	await page.locator('.adguardhome-actions .cbi-button-positive').click();
	await page.locator('#modal_overlay .cbi-button-positive').click();
	await page.waitForFunction(() => !app.operationBusy && !app.hasDraft());
	// Put a navigation control directly underneath the notice. A locator
	// click would retry until an overlay timed out, masking a lost first tap.
	const point = await page.evaluate(() => {
		const notice = document.querySelector('.adguardhome-feedback[role="status"]');
		if (!notice?.textContent || document.body.classList.contains('modal-overlay-active'))
			throw new Error('Save must release its modal immediately and announce success');
		const rect = notice.getBoundingClientRect();
		if (!rect.width || !rect.height || getComputedStyle(notice).pointerEvents !== 'none')
			throw new Error('Expected a visible, click-through status notice');
		const link = document.createElement('a');
		link.href = '#overview';
		link.textContent = 'Overview';
		link.style.cssText = 'position:fixed;display:block;z-index:99;left:' + rect.left + 'px;top:' +
			rect.top + 'px;width:' + rect.width + 'px;height:' + rect.height + 'px';
		link.addEventListener('click', event => {
			event.preventDefault();
			document.body.dataset.navigated = notice.textContent ? 'immediate' : 'late';
		});
		document.body.append(link);
		return { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
	});
	if (mobile)
		await page.touchscreen.tap(point.x, point.y);
	else
		await page.mouse.click(point.x, point.y);
	// Some touch engines dispatch the synthesized click after touchend.
	await page.waitForFunction(() => document.body.dataset.navigated, null, { timeout: 1500 });
	assert.equal(await page.getAttribute('body', 'data-navigated'), 'immediate');
}

async function benchmark(page) {
	for (const count of [ 100, 1000, 5000, 5001 ]) {
		const result = await page.evaluate(async count => {
			const { yamlEditor: editor, yamlHighlight: layer } = app;
			editor.value = Array.from({ length: count }, (_, i) => '  - item_' + i + ': true').join('\n');
			app.refreshYamlEditor();
			const first = layer.firstElementChild, last = layer.lastElementChild;
			const layout = () => layer.offsetHeight + editor.offsetHeight;
			const timings = [];
			for (let i = 0; i < 19; i++) {
				await window.frame();
				editor.setRangeText(i % 2 ? 'a' : 'b', 10, 11, 'end');
				layout();
				const start = performance.now();
				app.refreshYamlEditor();
				layout();
				if (i >= 4)
					timings.push(performance.now() - start);
			}
			timings.sort((a, b) => a - b);
			return {
				count, medianMs: +timings[7].toFixed(2), maxMs: +timings.at(-1).toFixed(2),
				native: app.yamlPlainText, rows: layer.childElementCount,
				reused: first === layer.firstElementChild && last === layer.lastElementChild,
			};
		}, count);
		assert.equal(result.native, count > 5000);
		assert.equal(result.rows, count > 5000 ? 0 : count);
		assert.equal(result.reused, true, 'one-character edits must preserve existing row nodes');
		console.log(JSON.stringify(result));
	}
	await page.evaluate(() => app.reloadYaml());
}

async function run(name) {
	const browser = await (name === 'msedge' ? playwright.chromium.launch({ channel: name })
		: playwright[name].launch());
	try {
		console.log(JSON.stringify({ name, version: browser.version(), argon: argon.map(hash) }));
		for (const [ label, stylesheet ] of styles) {
			const scenarios = [ [ 1280, 860, false ], [ 390, 844, true ], [ 1024, 768, true ] ];
			if (label !== 'legacy') {
				for (const override of [
					'.adguardhome-editor { letter-spacing: 1px !important; }',
					'.adguardhome-yaml-highlight { font-family: sans-serif !important; }',
					'.adguardhome-yaml-key { letter-spacing: 2px !important; }',
					'.adguardhome-yaml-scalar { letter-spacing: 4px !important; }',
					'.adguardhome-yaml-line { line-height: 30px !important; }',
					'.adguardhome-editor { text-align: right !important; }',
				])
					scenarios.push([ 1280, 860, false, override ]);
			}
			for (const [ width, height, mobile, override ] of scenarios) {
				const page = await browser.newPage({
					viewport: { width, height }, hasTouch: mobile, isMobile: mobile, deviceScaleFactor: mobile ? 2 : 1,
				});
				const errors = [];
				page.on('pageerror', error => errors.push(error.message));
				console.log(JSON.stringify({ label, width, hash: hash(stylesheet), override }));
				await mount(page, stylesheet, label);
				const native = label === 'legacy';
				await checkMode(page, native, mobile);
				if (!native && !override && !mobile)
					await benchmark(page);
				if (!native && !override) {
					await checkLimits(page);
					await checkSelection(page);
					await checkHighlightResume(page);
				}
				if (!override)
					await checkCaret(page, mobile);
				await checkDraft(page, mobile, native, override);
				if (!native && !override)
					await checkSaveNavigation(page, mobile);
				assert.deepEqual(errors, []);
				await page.close();
			}
		}
	} finally {
		await browser.close();
	}
}

(async () => {
	for (const name of (process.env.AGH_BROWSERS || 'webkit,msedge').split(','))
		await run(name);
	console.log('YAML editor browser scenarios passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
