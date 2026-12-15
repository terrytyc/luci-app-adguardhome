'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const source = fs.readFileSync(path.join(__dirname,
	'../htdocs/luci-static/resources/view/adguardhome/yaml.js'), 'utf8');
const context = vm.createContext({ rpc: { declare() {} } });
vm.runInContext(source.slice(0, source.indexOf('return view.extend')), context);

for (const text of [ '', 'a', '\n', '\n\n\n', '\n\nx\n\n\nend', 'dns:\n\n  port: 53\n\n', '配😀\n\n\nx\n' ]) {
	for (let cursor = 0; cursor <= text.length; cursor++)
		assert.equal(context.yamlActiveLine(text, cursor), text.slice(0, cursor).split('\n').length - 1,
			'line counting must stop at the caret even inside a run of blank lines');
}

for (const [value, expected] of [
	['', ''],
	[' \t ', ' \t '],
	['  true\t', '  <span class="adguardhome-yaml-literal">true</span>\t'],
	['\t12  ', '\t<span class="adguardhome-yaml-number">12</span>  '],
	[' &<> ', ' <span class="adguardhome-yaml-scalar">&amp;&lt;&gt;</span> '],
	['  first   last  ', '  first   last  '],
]) {
	context.value = value;
	assert.equal(vm.runInContext('highlightYamlScalar(value)', context), expected);
}

// Stay below the normal highlighting limit; the old whitespace regex takes seconds.
context.value = 'first' + ' '.repeat(120000) + 'last';
for (const prefix of ['', 'key: ', '- ']) {
	context.line = prefix + context.value;
	const expected = prefix === 'key: '
		? '<span class="adguardhome-yaml-key">key</span>: ' + context.value
		: context.line;
	assert.equal(vm.runInContext('highlightYamlLine(line)', context, { timeout: 1000 }), expected);
}

context.line = "- 'rule" + ' '.repeat(80000) + "https://example.invalid/'";
assert.equal(vm.runInContext('highlightYamlLine(line)', context, { timeout: 1000 })
	.replace(/<[^>]+>/g, ''), context.line.replaceAll("'", '&#39;'));

for (const value of [
	'https://dns.example/dns-query#fragment', 'tls://dns.example:853', '127.0.0.1:5353',
	'[::1]:5353', '"[::1]:5353"', "'quoted: value # x'", "'it''s: quoted # x'",
	'"escaped \\" quote: value # x"', 'dns:port',
]) {
	context.line = '  - ' + value + ' # note: test';
	const html = vm.runInContext('highlightYamlLine(line)', context);
	assert.doesNotMatch(html, /adguardhome-yaml-key/, value);
	assert.match(html, /adguardhome-yaml-comment"># note: test<\/span>$/, value);
	assert.equal(html.replace(/<[^>]+>/g, ''), vm.runInContext('escapeHtml(line)', context));
}
for (const [line, key] of [
	['dns:', 'dns'], ['  port:\t53335', 'port'], [' - address: 127.0.0.1:5353', 'address'],
	['  - "server: name": tls://dns.example', '&quot;server: name&quot;'],
	["'it''s: a key': true", '&#39;it&#39;&#39;s: a key&#39;'],
	['key:with:colons: # note', 'key:with:colons'],
]) {
	context.line = line;
	const html = vm.runInContext('highlightYamlLine(line)', context);
	assert.ok(html.includes('<span class="adguardhome-yaml-key">' + key + '</span>:'), line);
}

console.log('YAML scalar whitespace, escaping and bounded highlighting tests passed');
