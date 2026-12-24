'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const packageRoot = path.resolve(__dirname, '..');
const overviewPath = path.join(
	packageRoot,
	'htdocs/luci-static/resources/view/adguardhome/overview.js'
);
const source = fs.readFileSync(overviewPath, 'utf8');
const yamlSource = fs.readFileSync(path.join(
	packageRoot,
	'htdocs/luci-static/resources/view/adguardhome/yaml.js'
), 'utf8');
const extractFunction = require('./lib/source').extractFunction.bind(null, source);
const css = fs.readFileSync(path.join(packageRoot,
	'htdocs/luci-static/resources/adguardhome/style.css'), 'utf8');
const cssVersion = crypto.createHash('sha256').update(css.replace(/\r\n/g, '\n')).digest('hex').slice(0, 12);
const operation = fs.readFileSync(path.join(packageRoot,
	'htdocs/luci-static/resources/adguardhome/operation.js'), 'utf8');
assert.ok(operation.includes(`L.resource('adguardhome/style.css') + '?v=${cssVersion}'`),
	`update the shared stylesheet URL when the CSS changes (expected ?v=${cssVersion})`);
for (const page of [ 'overview', 'yaml', 'log', 'core' ])
	assert.match(fs.readFileSync(path.join(path.dirname(overviewPath), page + '.js'), 'utf8'),
		/href:\s*operation\.stylesheet\(\)/);

const credentialFieldSource = extractFunction('credentialField');
assert.doesNotMatch(source, /official adguardhome package/);
const sandbox = {
	_: value => value,
	E(tag, attrs, children) {
		return { tag, attrs: attrs ?? {}, children };
	},
};
vm.createContext(sandbox);
vm.runInContext(
	[ 'MAX_WORK_DIR_LENGTH', 'MAX_WORK_DIR_COMPONENT_LENGTH' ]
		.map(name => source.match(new RegExp(`^const ${name} = .+;$`, 'm'))[0]).join('\n') + '\n' +
	`${source.match(/^const SAFE_PATH_RE = .+;$/m)[0]}\n` +
	`${extractFunction('validateWorkDir')}\n` +
	`${credentialFieldSource}\nthis.credentialField = credentialField; this.validateWorkDir = validateWorkDir;`,
	sandbox,
	{ filename: overviewPath },
);

for (const directory of [ '/dns', '/opt/mydns', '/srv/nested/dns', '/tmp/disk/dns' ])
	assert.equal(sandbox.validateWorkDir(null, directory), true,
		'the browser must leave filesystem validation to the router');
for (const directory of [ '/', '/etc', '/etc/../dns', 'dns', '/dns/' ])
	assert.notEqual(sandbox.validateWorkDir(null, directory), true);
for (const base of [ '/etc', '/tmp/run', '/var/run' ]) {
	const state = base + '/luci-app-adguardhome-core';
	assert.notEqual(sandbox.validateWorkDir(null, state), true);
	assert.notEqual(sandbox.validateWorkDir(null, state + '/previous', true), true);
}
for (const directory of [ '/usr/bin/agh', '/etc/config/dns', '/root/.luci-app-adguardhome/state' ]) {
	assert.notEqual(sandbox.validateWorkDir(null, directory), true);
	assert.equal(sandbox.validateWorkDir(null, directory, true), true,
		'legacy paths must still render so the user can select a safe directory');
}

const component255 = 'a'.repeat(255);
const component256 = `${component255}a`;
const maxWorkDir = `${Array(15).fill(`/${component255}`).join('')}/${'b'.repeat(199)}`;
assert.equal(maxWorkDir.length, 4040);
assert.equal(sandbox.validateWorkDir(null, `/opt/${component255}`), true,
	'a 255-character component must remain valid');
assert.notEqual(sandbox.validateWorkDir(null, `/opt/${component256}`), true,
	'a 256-character component must be rejected in the browser');
assert.equal(sandbox.validateWorkDir(null, maxWorkDir), true,
	'a 4040-character work directory must remain valid');
assert.notEqual(sandbox.validateWorkDir(null, `${maxWorkDir}b`), true,
	'a 4041-character work directory must be rejected in the browser');

const input = { tag: 'input' };
const field = sandbox.credentialField('New username', input);
assert.equal(field.tag, 'label');
assert.equal(field.attrs.class, 'adguardhome-credential-field');
assert.match(field.attrs.style, /display:\s*block/);
assert.match(field.attrs.style, /width:\s*100%/);
assert.equal(field.children.length, 2);
assert.equal(field.children[0].tag, 'span');
assert.equal(field.children[0].attrs.class, 'adguardhome-credential-title');
assert.match(field.children[0].attrs.style, /display:\s*block/);
assert.match(field.children[0].attrs.style, /text-align:\s*left/);
assert.equal(field.children[1], input);

assert.doesNotMatch(source, /class:\s*'cbi-value(?:-title|-field)?'/,
	'the modal must not inherit page-width CBI label columns from a theme');
for (const title of [ 'New username', 'New password', 'Confirm password' ])
	assert.match(source, new RegExp(`credentialField\\(_\\('${title}'\\), [^)]+\\)`));

const boundedInputStyles = source.match(
	/style:\s*'width: 100%; max-width: 100%; min-width: 0; box-sizing: border-box'/g
) ?? [];
assert.equal(boundedInputStyles.length, 3,
	'all credential inputs must remain within the modal at desktop and mobile widths');

for (const match of css.replace(/\/\*[\s\S]*?\*\//g, '').matchAll(/([^{}]+)\{/g)) {
	const selectors = match[1].trim();
	if (selectors.startsWith('@media') || selectors.startsWith('@container agh-overview '))
		continue;
	for (const selector of selectors.split(','))
		assert.ok(selector.trim() === '.adguardhome-view' ||
			selector.trim().startsWith('.adguardhome-view '),
			`plugin styling must not change the global LuCI theme: ${selector}`);
}
assert.doesNotMatch(css, /!important/);
assert.match(css, /\.adguardhome-view\s*\{[^}]*width:\s*100%;[^}]*margin-inline:\s*0/,
	'the page content must align with the full-width tab bar');
assert.doesNotMatch(css, /\.adguardhome-view\s*\{[^}]*max-width:/,
	'the page must not retain a fixed desktop width cap');
assert.match(css, /\.adguardhome-status-grid,\s*\.adguardhome-view #cbi-json-config\s*\{[^}]*padding: 0 var\(--section-inset, 1rem\)/,
	'both sections need the same inset, including when a theme has its own row padding');
assert.match(css, /\.adguardhome-status-grid > div,\s*\.adguardhome-view #cbi-json-config > \.cbi-value[^{]*\{[^}]*display: grid;[^}]*grid-template-columns: min\(12\.5rem, 34%\) minmax\(0, 1fr\)/,
	'status and settings must share a column rule independent of the theme flex-basis');
assert.match(css, /\.adguardhome-status-grid dt,[^{]+\{[^}]*text-align: end/);
assert.match(css, /\.adguardhome-version\s*\{[^}]*margin:\s*1rem 1\.25rem;[^}]*padding:\s*0/,
	'the core version must sit outside the settings card at the same page inset');
assert.match(css, /\.adguardhome-action-button\s*\{[^}]*min-width: min\(150px, 100%\);[^}]*min-height: 40px;[^}]*white-space: normal/);
assert.match(css, /#cbi-json-config \.cbi-value-title,\s*\.adguardhome-view #cbi-json-config \.cbi-checkbox\s*\{[^}]*align-items: center;[^}]*min-height: 40px;/,
	'checkboxes and labels must share the control centerline');
assert.match(css, /#cbi-json\s*\{[^}]*container: agh-overview \/ inline-size/);
assert.match(css, /@container agh-overview [^{]+\{[\s\S]*?\.cbi-value:not\(\[data-widget="CBI\.FlagValue"\]\)\s*\{[^}]*grid-template-columns: minmax\(0, 1fr\)/,
	'narrow settings stack while checkboxes stay beside their labels');
assert.match(css, /@container agh-overview [^{]+\{[\s\S]*?\[data-widget="CBI\.DummyValue"\] \.cbi-value-title\s*\{[^}]*display: none/,
	'remove both empty button labels on narrow screens');
assert.match(css, /\.adguardhome-log-output\s*\{[^}]*font-size:\s*14px;[^}]*line-height:\s*1\.5/);
assert.match(css, /\.adguardhome-log-output\s*\{[^}]*min-height:\s*0/,
	'empty logs must remain compact');
assert.match(css, /\.adguardhome-yaml-editor\s*\{[^}]*height:\s*calc\(100vh - 24rem\);[^}]*min-height:\s*18rem;[^}]*max-height:\s*65vh;[^}]*resize:\s*vertical/,
	'the YAML editor must follow the viewport while retaining useful resize bounds');
assert.match(css, /\.adguardhome-yaml-editor\s*\{[^}]*width:\s*calc\(100% - 2rem\);[^}]*margin-inline:\s*1rem/,
	'the editor must not touch the section boundary');
assert.match(css, /\.adguardhome-yaml-heading > h3\s*\{[^}]*width:\s*auto;[^}]*background:\s*transparent/,
	'the theme heading background must not separate the draft indicator');
assert.match(css, /\.adguardhome-yaml-editor:focus-within\s*\{[^}]*border-color:/,
	'the transparent native editor must retain a visible focus indicator');
assert.match(css, /\.adguardhome-yaml-editor\s*\{[^}]*background-color:\s*var\(--background-color-high, inherit\)/,
	'the editor must inherit the actual section background in light and dark themes');
assert.match(css, /\.adguardhome-yaml-editor::before\s*\{[^}]*z-index:\s*1;[^}]*width:\s*var\(--adguardhome-yaml-gutter\);[^}]*background-color:\s*inherit;[^}]*background-image:\s*linear-gradient/,
	'the fixed gutter must paint its neutral tint over the opaque editor background');
assert.match(css, /\.adguardhome-yaml-line\s*\{[^}]*display:\s*block;[^}]*background:\s*transparent/);
assert.match(css, /\.adguardhome-yaml-line\.active\s*\{[^}]*background:\s*rgba\(80, 120, 220, \.08\)/);
assert.match(css, /\.adguardhome-yaml-viewport\s*\{[^}]*left:\s*var\(--adguardhome-yaml-gutter\);[^}]*width:\s*calc\(100% - var\(--adguardhome-yaml-gutter\)\);[^}]*overflow:\s*hidden/,
	'only the shared text viewport should be offset by the gutter');
assert.match(css, /\.adguardhome-yaml-highlight,\s*\.adguardhome-view \.adguardhome-editor\s*\{[^}]*left:\s*0;/,
	'the textarea and highlight must share a zero origin');
assert.match(css, /\.adguardhome-view \.adguardhome-editor\s*\{[^}]*width:\s*100%;[^}]*padding:\s*\.75rem;/);
assert.doesNotMatch(css, /padding[^:]*:[^;]*calc\([^;]*--adguardhome-yaml-gutter/,
	'the SDK compressor cannot preserve a calculated gutter in padding');
assert.match(css, /\.adguardhome-editor\s*\{[^}]*color:\s*transparent;[^}]*caret-color:\s*var\(--primary-color-high,\s*var\(--primary,\s*#3b6fd8\)\);[^}]*-webkit-text-fill-color:\s*transparent/,
	'the transparent textarea needs an explicit theme caret color with a visible fallback');
assert.doesNotMatch(css, /caret-color:\s*(?:inherit|currentColor|transparent)\s*;/i,
	'the caret must not resolve to the transparent textarea text color');
assert.match(css, /\.adguardhome-yaml-plain \.adguardhome-yaml-highlight\s*\{[^}]*display:\s*none/);
assert.match(css, /\.adguardhome-yaml-plain \.adguardhome-editor\s*\{[^}]*color:\s*inherit;[^}]*-webkit-text-fill-color:\s*currentColor/,
	'native text must be readable across the entire editor');
assert.doesNotMatch(css, /\.adguardhome-yaml-plain \.adguardhome-yaml-lines/);
assert.match(css, /@media \(max-width: 700px\), \(any-pointer: coarse\)\s*\{\s*\.adguardhome-view \.adguardhome-yaml-editor\s*\{\s*font-size:\s*16px/);
assert.match(css, /\.adguardhome-yaml-plain \.adguardhome-editor::selection\s*\{[^}]*-webkit-text-fill-color:\s*currentColor/,
	'native selected text must not inherit the transparent overlay selection style');
assert.match(css, /@media\s*\(forced-colors:\s*active\)[\s\S]*\.adguardhome-editor\s*\{[^}]*color:\s*CanvasText;[^}]*caret-color:\s*CanvasText;[^}]*-webkit-text-fill-color:\s*CanvasText/,
	'forced-colors mode must restore both native textarea text and caret to the system text color');
assert.match(yamlSource, /class:\s*'adguardhome-editor'/);
assert.doesNotMatch(yamlSource, /cbi-input-textarea/,
	'theme textarea backgrounds must not cover the YAML presentation layer');
assert.match(yamlSource, /this\.pathValue = E\('span'/,
	'the YAML path must not inherit the theme code-token background');
assert.match(css, /#cbi-json-config\s*\{[^}]*padding: 0 var\(--section-inset, 1rem\) 1\.25rem/,
	'the account action needs space from the bottom of the settings card');
assert.match(css, /\.adguardhome-yaml-path\s*\{[^}]*margin:\s*0;[^}]*padding:\s*0 1rem 1rem/,
	'the theme paragraph padding must not double-indent the YAML path');
assert.match(css, /\.adguardhome-yaml-heading ~ \.adguardhome-actions\s*\{[^}]*margin:\s*0;[^}]*padding-inline:\s*1rem/,
	'the theme action padding must be normalized without an extra margin');
assert.match(css, /\.adguardhome-actions,\s*\.adguardhome-view \.adguardhome-actions-secondary\s*\{[^}]*flex-wrap:\s*wrap/);
assert.match(css, /\.adguardhome-log-toolbar\s*\{[^}]*gap:\s*\.75rem 1rem;[^}]*padding:\s*\.75rem 1rem/,
	'the log controls must have consistent spacing and section padding');
assert.match(css, /\.adguardhome-log-toolbar label\s*\{[^}]*display:\s*inline-flex;[^}]*align-items:\s*center;[^}]*gap:\s*\.5rem/,
	'the log control labels and inputs must align as compact groups');
assert.match(css, /\.adguardhome-log-toolbar label > input\[type="checkbox"\]\s*\{[^}]*position:\s*static;[^}]*margin:\s*0/,
	'the wrap checkbox must not inherit the theme offset');
assert.match(css, /\.adguardhome-log-toolbar \.cbi-button\s*\{[^}]*margin-left:\s*auto/,
	'the refresh action must sit apart from the log display controls');
assert.match(css, /details\.cbi-section > summary\s*\{[^}]*min-height:\s*40px;[^}]*padding:\s*\.75rem 1rem;[^}]*list-style-position:\s*inside/,
	'the collapsible log headings must keep their native marker and section spacing');
assert.match(css, /\.cbi-value-description\s*\{[^}]*font-size:\s*13px;[^}]*line-height:\s*1\.5;[^}]*color:\s*inherit;[^}]*opacity:\s*1/,
	'help must remain readable without overriding light or dark theme text colors');
assert.match(source, /Local mode uses the persistent directory directly\. Memory mode copies data to a separate working directory in RAM/);
assert.match(source, /form\.ListValue,\s*'run_from_memory',[\s\S]*?option\.value\('0', _\('Local storage'\)\);\s*option\.value\('1', _\('Memory'\)\);/);
assert.match(css, /\.adguardhome-status-grid dd,[^{]+\{[^}]*overflow-wrap: anywhere/);
assert.equal((source.match(/power loss/g) ?? []).length, 1,
	'the RAM consistency warning should be explained once, not repeated for the interval');
assert.match(source, /0 disables scheduled write-back\. A normal stop or restart still writes data back/);
assert.match(source, /form\.DummyValue, '_change_credentials', ' '\)/,
	'the credential action must keep form alignment without a visible row label');
assert.equal((source.match(/adguardhome-action-button/g) ?? []).length, 4,
	'the management link, disabled management button, write-back and credential actions must share one compact size');
assert.doesNotMatch(source, /adguardhome-management-url|_\('Management interface'\)/,
	'the overview must not show a management label or target URL');
for (const label of [ 'None', 'Upstream for dnsmasq', 'Redirect port 53' ])
	assert.match(source, new RegExp(`option\\.value\\([^\\n]+_\\('${label}'\\)\\)`));
assert.match(source, /'passwall_sync',\s*_\('PassWall direct DNS sync'\),\s*_\('Sync direct DNS only when set to Automatic in PassWall or PassWall2\./,
	'the option must explain that it only syncs automatic direct DNS');
assert.match(source, /ui\.showModal\(_\('Change AdGuard Home Account'\)/);

console.log('scoped responsive overview, readable shared styles and credential modal contracts passed');
