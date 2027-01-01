// SPDX-License-Identifier: Apache-2.0
// Run as the core account, including in emergencies when /tmp cannot
// accommodate a snapshot, watchdog marker or a second copy of the log.
'use strict';
import { access, error, lstat, open, opendir, readfile, realpath, stat, popen, unlink } from 'fs';
import { statvfs } from 'luci.core';

const FILES = [ 'querylog.json.1', 'querylog.json' ];

function safe_path(path) {
	return path && !!match(path, /^\/[A-Za-z0-9_.+@%:,=\/ -]+$/) &&
		!match(path + '/', /\/\/|\/\.\.?\/| \/$/);
}

function directory(path) {
	if (!safe_path(path))
		return false;
	let prefix = '';
	for (let name in split(substr(path, 1), '/')) {
		if (!name || name == '.' || name == '..')
			return false;
		prefix += '/' + name;
		if (lstat(prefix)?.type != 'directory')
			return false;
	}
	return true;
}

function same_entry(path, original) {
	let current = lstat(path);
	return original && current && current.type == original.type && current.inode == original.inode &&
		current.dev.major == original.dev.major && current.dev.minor == original.dev.minor;
}

// Only trust the canonical, unambiguous scalar emitted by the core. An
// unrecognized custom path must never redirect cleanup to the default path.
function log_directory(work, data, live, snapshot) {
	let path = snapshot || work + '/AdGuardHome.yaml', st = lstat(path);
	if (st?.type != 'file' || st.nlink != 1 || st.size > 524288)
		return null;
	let file = open(path, 'r');
	if (!file)
		return null;
	// Only the second, authorized live pass needs exact bytes to check
	// immediately before unlinking. Normal monitor ticks stream the YAML.
	if (live?.proof)
		live.content = [];
	let section = false, seen = false, dir = null, indent = null;
	let carry = '', tail = '';
	for (let left = st.size; left > 0; ) {
		let size = left < 8192 ? left : 8192;
		let chunk = file.read(size);
		if (length(chunk) != size)
			return null;
		if (live?.proof)
			push(live.content, chunk);
		left -= size;
		// The core accepts other YAML line breaks, including inside lines
		// that look like comments to this LF parser. Check before discarding
		// comments and overlap two bytes for split UTF-8 separators and CRLF.
		let raw = tail + chunk;
		if (index(raw, '\u0085') >= 0 || index(raw, '\u2028') >= 0 ||
		    index(raw, '\u2029') >= 0 || index(raw, '\uFEFF') >= 0 ||
		    index(raw, '\x00') >= 0 || (index(raw, '\r') >= 0 && match(raw, /\r[^\n]/)))
			return null;
		tail = substr(raw, -2);
		// Preserve a split key, but never accumulate an entire long
		// comment or a user rule outside the querylog section.
		if (carry) {
			let first = ord(carry);
			if (first == 35 || (!section && (first == 32 || first == 9)))
				carry = '#';
			else if (length(carry) > 8192)
				return null;
			chunk = carry + chunk;
		}
		if (left) {
			let end = rindex(chunk, '\n') + 1;
			carry = substr(chunk, end);
			if (!end)
				continue;
			chunk = substr(chunk, 0, end);
		}
		for (let line in split(chunk, '\n')) {
			if (!line)
				continue;
			let first = ord(line);
			if (first == 35 || first == 13)
				continue;
			if (first != 32 && first != 9) {
				section = false;
				if (first == 33 || first == 63 || first == 38 || first == 123 ||
				    (first == 45 && match(line, /^---[ \t]+[^ \t#]/)) ||
				    (first == 34 && index(line, '\\') >= 0))
					return null;
				if (first != 113 && first != 34 && first != 39)
					continue;
				if (!match(line, /^(querylog|"querylog"|'querylog')\s*:/))
					continue;
				if (seen || !match(line, /^querylog:\s*(#.*)?$/))
					return null;
				section = seen = true;
				continue;
			}
			if (!section)
				continue;
			let item = ltrim(line);
			if (!item || ord(item) == 35)
				continue;
			if (match(item, /^(<<[ \t]*:|[?!*&{]|"[^"]*\\)/))
				return null;
			let padding = length(line) - length(item);
			indent ??= padding;
			if (ord(item) != 100 && ord(item) != 34 && ord(item) != 39)
				continue;
			if (!match(item, /^(dir_path|"dir_path"|'dir_path')\s*:/))
				continue;
			// The core writes plain absolute paths with interior spaces.
			// Only whitespace followed by '#' introduces an inline comment.
			let value = match(line, /^ +dir_path:\s*("([^"]*)"|'([^']*)'|(\/[^#\r\n]*))(\s+#.*)?\s*$/);
			if (!value || dir != null || padding != indent)
				return null;
			dir = value[2] || value[3] || rtrim(value[4] || '');
		}
	}
	if (!seen || dir == null || file.read(1) !== '' || file.error() || !same_entry(path, st))
		return null;
	return dir ? replace(dir, /\/+$/, '') : data;
}

function same_live_config(live) {
	let file = open(live.config, 'r');
	if (!file)
		return false;
	for (let chunk in live.content)
		if (file.read(length(chunk)) !== chunk)
			return false;
	return file.read(1) === '' && !file.error() && same_entry(live.config, live.yaml);
}

// Read available blocks and inodes together as the unprivileged writer.
// LuCI already ships statvfs. Avoid a df process and temporary file probes.
function capacity(path, stats) {
	let st = stats || statvfs(path);
	if (!st || !st.blocks || !st.frsize || st.bavail > st.blocks || (st.flag & 1))
		die('Cannot verify writable filesystem capacity\n');
	// Keep headroom for bursts between checks. Small partitions still
	// reserve at least 1 MiB, large volumes at most 128 MiB.
	let reserve = st.blocks * st.frsize / 1024 * 8 / 100;
	return {
		free: st.bavail * st.frsize / 1024 - min(131072, max(1024, reserve)),
		// Unlimited tmpfs and some flash filesystems report zero total
		// inodes. An unknown budget must never authorize log deletion.
		inodes: st.files && st.favail <= st.files ? st.favail : null,
	};
}

// Resource limits are routine on small volumes. Report one actionable
// line to the operator and reserve exception traces for unexpected errors.
function capacity_error(message) {
	warn(message + '\n');
	exit(1);
}

function memory_headroom() {
	let data = readfile('/proc/meminfo', 8192) || '';
	let total = match(data, /MemTotal:\s+(\d+)/);
	let avail = match(data, /MemAvailable:\s+(\d+)/);
	if (!total || !avail)
		return null;
	let reserve = int(total[1]) / 8;
	return int(avail[1]) - (reserve > 65536 ? 65536 : reserve);
}

let backing_fs, layered = false, upper, merged;

// One filesystem lookup per plan or save, never one per data file. A
// long mount table may extend well beyond the first 64 KiB.
function volume_type(dir) {
	let dev = lstat(dir)?.dev;
	if (!dev)
		return null;
	let id = dev.major + ':' + dev.minor, table = open('/proc/self/mountinfo', 'r');
	if (!table)
		return null;
	let fs = null;
	for (let line; (line = table.read('line')); ) {
		let fields = split(line, ' ');
		if (fields[2] == id) {
			let sep = index(fields, '-');
			if (sep >= 6)
				fs = fields[sep + 1];
			if (fs == 'overlay' && fields[3] == '/') {
				let root = fields[4] == '/' ? '' : fields[4];
				let path = match(trim(fields[sep + 3] || ''), /(^|,)upperdir=([^,]+)/);
				if (path && safe_path(path[2]) && index(dir + '/', root + '/') == 0) {
					merged = root;
					upper = path[2];
				}
			}
			break;
		}
	}
	return table.error() || !table.close() ? null : fs;
}

function memory_volume(dir) {
	let fs = volume_type(dir);
	return fs == 'tmpfs' || fs == 'ramfs';
}

function identity(st) {
	return sprintf('%u:%u:%u', st.dev.major, st.dev.minor, st.inode);
}

// Never credit a lower file or a metadata-only copy. The kernel may
// remap device and inode numbers, so inspect the actual upper sibling
// only on pressure. An inaccessible layer keeps the conservative budget.
function reusable(path, dst) {
	if (!layered)
		return true;
	if (!upper || !dst?.size || dst.blocks * 512 < dst.size)
		return false;
	let file = upper + substr(path, length(merged)), st = lstat(file);
	return st?.type == 'file' && st.nlink == 1 && st.blocks == dst.blocks &&
		st.size == dst.size && st.mode == dst.mode && st.mtime == dst.mtime &&
		st.ctime == dst.ctime && st.uid == dst.uid && st.gid == dst.gid &&
		realpath(file) == file;
}

function on_tmp_volume(path) {
	let a = lstat(path)?.dev, b = lstat('/tmp')?.dev;
	return a && b && a.major == b.major && a.minor == b.minor;
}

function log_stat(dir, name) {
	let st = lstat(dir + '/' + name);
	if (st && (st.type != 'file' || st.uid != 853 || st.nlink != 1))
		die('Unsafe query log metadata\n');
	return st;
}

// A transfer cannot count on smaller files being transferred first.
// Round up new allocations and do not credit unallocated sparse blocks.
function file_growth(src, dst, block) {
	if (!src)
		return 0;
	if (src.type == 'directory')
		return dst ? 0 : block;
	let size = ((src.size + block - 1) / block) * block;
	let used = dst ? ((dst.size + block - 1) / block) * block : 0;
	if (dst && dst.blocks * 512 < used)
		used = dst.blocks * 512;
	return size > used ? size - used : 0;
}

// rsync renames each sibling before receiving the next. Only the largest
// overlap is concurrent with net growth, across ordinary files and logs.
function growth(from, dest, first, block, equal, reserved, check_upper) {
	let bytes = 0, temporary = 0;
	if (from) {
		for (let i = first; i < length(FILES); i++) {
			if (equal?.[i])
				continue;
			let a = log_stat(from, FILES[i]), b = log_stat(dest, FILES[i]);
			let reuse = !layered || (check_upper && b && reusable(dest + '/' + FILES[i], b));
			let amount = file_growth(a, reuse ? b : null, block);
			if (a && b)
				temporary = max(temporary, file_growth(a, null, block) - amount);
			bytes += amount;
		}
	}
	return (bytes + max(0, temporary - (reserved || 0)) + 1023) / 1024;
}

// Compare only when the conservative budget would require cleanup.
// Equal lengths alone say nothing about the holes.
function check_sparse_file(path, file, expected) {
	let held = stat('/proc/self/fd/' + file.fileno());
	let actual = lstat(path);
	for (let st in [ held, actual ])
		if (!st || st.type != 'file' || st.inode != expected.inode ||
		    st.dev.major != expected.dev.major || st.dev.minor != expected.dev.minor ||
		    st.mode != expected.mode || st.nlink != expected.nlink || st.uid != expected.uid ||
		    st.size != expected.size || st.mtime != expected.mtime || st.ctime != expected.ctime)
			die('Sparse file changed during comparison\n');
}

function sparse_equal(from, to, src, dst) {
	let a = open(from, 'r'), b = open(to, 'r');
	if (!a || !b)
		die('Cannot open sparse file for comparison\n');
	let equal = true;
	for (let left = src.size; left > 0; left -= 65536) {
		let size = left > 65536 ? 65536 : left;
		let x = a.read(size), y = b.read(size);
		if (length(x) != size || length(y) != size)
			die('Short read during sparse file comparison\n');
		if (x !== y) {
			equal = false;
			break;
		}
	}
	check_sparse_file(from, a, src);
	check_sparse_file(to, b, dst);
	a.close();
	b.close();
	return equal;
}

// Scheduled copies remember pairs in the monitor. A warm restart instead
// compares bytes in its own preview and consumes that proof once, possibly
// within the same second. Both need normal local Linux ctime semantics.
function pair_cache(previous, source, backing, restart) {
	let a = lstat(source), b = lstat(backing);
	if (!a || !b)
		return null;
	let dev = b.dev.major + ':' + b.dev.minor;
	let local = match(backing_fs || '', /^(tmpfs|ext[234]|f2fs|btrfs|xfs|overlay|jffs2|ubifs)$/);
	let now = time(), up = int(split(readfile('/proc/uptime', 128) || '', '.')[0]);
	if (!local || !up || !now)
		return null;
	let id = identity(a) + ':' + identity(b);
	let old = split(previous, ','), last = int(old[0]), elapsed = up - int(old[1]);
	let drift = now - last - elapsed;
	if (old[2] != id || drift < -1 || drift > 1 ||
	    (restart ? (elapsed < 0 || elapsed > 30 || now < last) : elapsed <= 0))
		old = [];
	return { old, next: [ now, up, id ], largest: [], now, restart, dev };
}

function remember_pair(cache, name, src, dst) {
	// Do not infer equality for databases, sparse files or arbitrary paths.
	// Require timestamps to predate this walk by more than a whole second,
	// since fs.stat() exposes only whole seconds. Replacements and even
	// same-size rewrites with restored mtime change the inode or ctime.
	if (!dst || src.type != 'file' || dst.type != 'file' ||
	    src.size < 1048576 || src.size != dst.size || src.mode != dst.mode ||
	    src.mtime != dst.mtime || length(name) > 160 ||
	    !match(name, /^([A-Za-z0-9_.-]+\/)*[A-Za-z0-9_.-]+\.(txt|json|json\.1)$/))
		return;
	// Never exempt the active log or a database from the stopped checksum.
	if (cache.restart && (match(name, /\.json$/) ||
	    (!layered && dst.dev.major + ':' + dst.dev.minor != cache.dev)))
		return;
	for (let st in [ src, dst ])
		if (!st.ctime || st.ctime >= cache.now - 1 || st.mtime >= cache.now - 1 ||
		    st.uid != 853 || st.gid != 853 || st.nlink != 1 || st.blocks * 512 < st.size)
			return;
	// Keep a bounded top 32. A stable tie-break avoids churning the cache
	// when the directory order changes on otherwise unchanged data.
	let rows = cache.largest, pos = 0;
	while (pos < length(rows) && (rows[pos].size > src.size ||
	       (rows[pos].size == src.size && rows[pos].name < name)))
		pos++;
	if (pos == 32)
		return;
	if (length(rows) == 32)
		pop(rows);
	let pair = join(':', [ identity(src), identity(dst), src.size, src.mode,
	                       src.mtime, src.ctime, dst.ctime ]);
	let row = { size: src.size, name, pair };
	if (cache.restart) {
		row.src = src;
		row.dst = dst;
	}
	splice(rows, pos, 0, row);
}

function compare_before_stop(cache, source, backing) {
	// Bound both the read volume and metadata. The comparator streams in
	// 64 KiB chunks and checks paths and held descriptors after its reads.
	let budget = 128 * 1024 * 1024;
	for (let row in cache.largest) {
		if (row.size > budget)
			continue;
		budget -= row.size;
		try {
			if (sparse_equal(source + '/' + row.name, backing + '/' + row.name, row.src, row.dst))
				push(cache.next, row.pair);
		}
		catch (e) {
			// Rotation or replacement during preview needs a normal copy.
			return;
		}
	}
	if (length(cache.next) > 3)
		print('restart:' + join(',', cache.next) + '\n');
}

// Only the second, low-space live pass needs this list. Keep the greatest
// possible savings with a bounded metadata budget, independent of the
// cross-round cache. Never carry a sparse exclusion over to another round.
function sparse_stamp(src, dst) {
	return join(':', [ identity(src), identity(dst), src.size, src.mode,
		src.mtime, src.ctime, dst.mtime, dst.ctime ]);
}

function sparse_candidate(list, name, amount, overlap, src, dst) {
	let rows = list.rows, low = 0, high = length(rows);
	while (low < high) {
		let mid = int((low + high) / 2);
		if (rows[mid].amount > amount ||
		    (rows[mid].amount == amount && rows[mid].name < name))
			low = mid + 1;
		else
			high = mid;
	}
	let stamp = sparse_stamp(src, dst);
	let cost = length(name) + length(stamp) + 64;
	splice(rows, low, 0, { name, amount, overlap, stamp, cost });
	list.cost += cost;
	list.savings += amount;
	while (list.cost > 65536) {
		let last = pop(rows);
		list.cost -= last.cost;
		list.savings -= last.amount;
		list.needed = max(list.needed, last.overlap);
	}
}

function verify_sparse_candidates(list, source, backing, key, block, bytes, skip) {
	let free = capacity(backing).free;
	// If real pressure already exists the regular guard must still be able
	// to reclaim its logs. Otherwise avoid a futile full read of every pair.
	if (free >= 0 && free < (bytes - list.savings + 1023) / 1024) {
		let reclaim = 0;
		if (!layered && key != '/') {
			let dest = key == '.' ? backing : backing + '/' + key;
			for (let name in FILES)
				reclaim += (log_stat(dest, name)?.blocks || 0) * 512;
		}
		if (free + (reclaim + 1023) / 1024 < (bytes - list.savings + 1023) / 1024)
			capacity_error('Insufficient space even after all eligible sparse file savings');
	}
	for (let row in list.rows) {
		let from = source + '/' + row.name, to = backing + '/' + row.name;
		let src = lstat(from), dst = lstat(to);
		if (src?.type != 'file' || dst?.type != 'file' || src.uid != 853 || dst.uid != 853 ||
		    src.nlink != 1 || dst.nlink != 1 || src.size != dst.size || src.mode != dst.mode ||
		    sparse_stamp(src, dst) != row.stamp ||
		    file_growth(src, layered ? null : dst, block) != row.amount)
			die('Sparse file changed before comparison\n');
		if (sparse_equal(from, to, src, dst)) {
			push(skip, row.name);
			bytes -= row.amount;
		}
		else
			list.needed = max(list.needed, row.overlap);
	}
	return bytes;
}

// Walk and plan in the same lowered process and deadline. Read one entry at
// a time, without find/xargs (find can fail before a vanished download ever
// reaches its exclusion). Keep a handle per ancestor, never a file manifest.
function walk(source, backing, visit) {
	let old = ' ' + (getenv('AGH_OLD_IDS') || '') + ' ';
	let root = lstat(source);
	if (root?.type != 'directory' || !same_entry(source, root))
		die('Invalid RAM source\n');
	let stack = [];
	function enter(path, prefix, st, paired) {
		let dir = opendir(path);
		if (!dir || !same_entry('/proc/self/fd/' + dir.fileno() + '/.', st))
			die('RAM directory missing or changed\n');
		push(stack, { path, prefix, dir, st, paired, base: '/proc/self/fd/' + dir.fileno() + '/' });
	}
	enter(source, '', root, true);
	while (length(stack)) {
		let parent = stack[length(stack) - 1], leaf = parent.dir.read();
		if (leaf == null) {
			if (parent.dir.error() || !parent.dir.close() || !same_entry(parent.path, parent.st))
				die('Incomplete RAM directory scan\n');
			pop(stack);
			continue;
		}
		if (leaf == '.' || leaf == '..')
			continue;
		let name = parent.prefix + leaf, path = parent.base + leaf;
		let src = lstat(path);
		if (name == '.agh-core-generation')
			continue;
		if (parent.prefix == 'filters/' && match(leaf, /^\.[0-9]+\.txt[0-9]+$/)) {
			if (src?.type == 'file' || (!src && error() == 'No such file or directory'))
				continue;
		}
		// The coordinator authenticates the data root as 853:853. A foreign
		// writable file or another name for the same inode is not RAM data.
		if (!src || (src.type != 'file' && src.type != 'directory') ||
		    src.uid != root.uid || src.gid != root.gid || (src.type == 'file' && src.nlink != 1) ||
		    src.dev.major != root.dev.major || src.dev.minor != root.dev.minor)
			die('Invalid or missing RAM data entry\n');
		if (src.type == 'file' && parent.prefix == 'filters/' && length(old) > 2) {
			let id = match(leaf, /^([0-9]+)\.txt\.old$/);
			if (id && index(old, ' ' + id[1] + ' ') >= 0)
				continue;
		}
		// A read-only mode copied by rsync -p would prevent the next save.
		if (!access(path, src.type == 'directory' ? 'rwx' : 'rw'))
			die('RAM data lacks required access\n');
		let dst = parent.paired ? lstat(backing + '/' + name) : null;
		if (parent.paired && !dst && error() != 'No such file or directory')
			die('Unable to inspect write-back destination\n');
		if (dst && (dst.type != 'directory' && (dst.type != 'file' || dst.nlink != 1)))
			die('Unsafe write-back destination\n');
		visit(name, src, dst);
		if (src.type == 'directory')
			enter(path, name + '/', src, dst?.type == 'directory');
	}
}

// A running writer may change the tree. Preview never grants permission
// to write or unlink, even if both managed logs could be reclaimed.
function preview_shortfall(backing, key, bytes, entries) {
	let available = capacity(backing);
	if (available.free >= (bytes + 1023) / 1024 &&
	    (available.inodes == null || available.inodes >= entries))
		return false;
	// Assume the most generous outcome of the real stopped log policy.
	// Never count holes as reclaimed blocks or an unknown inode total as zero.
	let dir = key == '.' ? backing : backing + '/' + key;
	if (!layered && key != '/' && directory(dir)) {
		for (let name in FILES) {
			let log = log_stat(dir, name);
			if (!log)
				continue;
			available.free += (log.blocks * 512 + 1023) / 1024;
			if (available.inodes != null)
				available.inodes++;
		}
	}
	return available.free < (bytes + 1023) / 1024 ||
		(available.inodes != null && available.inodes < entries);
}

// Only the managed log pair is accounted for separately. A slash cannot be
// a relative filename. Report a conflict only after a complete, safe walk.
function plan(source, backing, key, block, phase) {
	let verify = phase == 'verify' || phase == 'preview-verify';
	let checking = verify || phase == 'verify-online';
	let preview = phase == 'preview' || phase == 'preview-verify';
	if (preview && (statvfs(backing)?.flag & 1)) {
		print('readonly\n');
		return;
	}
	let bytes = 0, conflict = false, sparse = false, creating = 0;
	let temporary = 0, uncertain = 0, replacing = false;
	let prefix = key == '.' ? '' : key + '/';
	let online = phase == 'online' || phase == 'verify-online';
	let restart = (phase == 'preview' && ARGV[5] == 'restart') ||
		(phase == 'stopped' && index(ARGV[5] || '', 'restart:') == 0);
	let cache = restart ? pair_cache(substr(ARGV[5], 8), source, backing, true) :
		(online && ARGV[5] ? pair_cache(ARGV[5], source, backing, false) : null);
	let skip = [], now = time();
	let candidates = null;
	let upper_data = layered && upper ? upper + substr(backing, length(merged)) : null;
	let dirs = 0;
	walk(source, backing, (name, src, dst) => {
		if (dst && dst.type != src.type) {
			conflict = true;
			return;
		}
		let log = name == prefix + FILES[0] || name == prefix + FILES[1];
		if (conflict || (log && !cache))
			return;
		if (cache)
			remember_pair(cache, name, src, dst);
		if (log)
			return;
		if (!dst)
			creating++;
		// A first write in a firmware directory can create the directory
		// itself on the upper layer before rsync creates its sibling.
		if (upper_data && dst && src.type == 'directory' && (!checking || !lstat(upper_data + '/' + name)))
			dirs++;
		let reuse = !layered || src.type == 'directory' ||
			(checking && dst && reusable(backing + '/' + name, dst));
		let amount = file_growth(src, reuse ? dst : null, block);
		if (dst && src.type == 'file' && (src.size || dst.size)) {
			// A receiver publishes one file at a time by rename. Reserve
			// net growth plus the largest overlap with a still-live file,
			// and one transient inode. On a tight disk, verify equal pairs
			// before sacrificing logs for temporary space we may not need.
			let overlap = file_growth(src, null, block) - amount;
			let metadata = reuse || (src.mode == dst.mode && src.mtime == dst.mtime);
			if (src.size == dst.size && metadata && (verify || (!amount && checking))) {
				if (sparse_equal(source + '/' + name, backing + '/' + name, src, dst))
					return;
			}
			else if (src.size == dst.size && !amount) {
				uncertain = max(uncertain, overlap);
				return;
			}
			if (amount && src.size == dst.size) {
				// Live: only omit a stable pair for this one copy, with an
				// anchored rsync exclusion. Never cache sparse comparisons.
				let stable = online && metadata && length(name) <= 160 &&
					match(name, /^[A-Za-z0-9_./-]+$/) && src.uid == 853 && dst.uid == 853 &&
					src.nlink == 1 && dst.nlink == 1 && src.mode == dst.mode &&
					src.ctime && dst.ctime && src.ctime < now - 1 && dst.ctime < now - 1;
				if (stable && phase == 'verify-online') {
					candidates ??= { rows: [], cost: 0, savings: 0, needed: -1 };
					sparse_candidate(candidates, name, amount, overlap, src, dst);
					if (layered)
						creating++;
					bytes += amount;
					return;
				}
				if (phase == 'preview' || phase == 'stopped' || (phase == 'online' && stable))
					sparse = true;
			}
			// Even a completely unallocated destination occupies its inode.
			temporary = max(temporary, overlap);
			if (!reuse)
				creating++;
			else
				replacing = true;
		}
		bytes += amount;
	});
	if (uncertain > temporary) {
		temporary = uncertain;
		replacing = true;
		sparse = true;
	}
	bytes += temporary;
	if (!conflict && candidates) {
		bytes = verify_sparse_candidates(candidates, source, backing, key, block, bytes, skip);
		if (layered)
			creating -= length(skip);
		else if (candidates.needed >= 0) {
			bytes += max(0, candidates.needed - temporary);
			temporary = max(temporary, candidates.needed);
			replacing = true;
		}
	}
	if (replacing)
		creating++;
	if (creating && upper_data) {
		if (!checking)
			sparse = true;
		creating += dirs + (!checking || !lstat(upper_data) ? 1 : 0);
	}
	if (preview) {
		// tmpfs blocks do not bound sparse logical lengths. Always count
		// metadata, but read matching-size files only on a tight volume.
		if (!conflict && preview_shortfall(backing, key, bytes, creating)) {
			if (phase == 'preview' && sparse)
				return plan(source, backing, key, block, 'preview-verify');
			print('shortfall\n');
		}
		else if (!conflict && cache)
			compare_before_stop(cache, source, backing);
		return;
	}
	// Defer the joint capacity check until save: the free count and the
	// set of log files may change while validating the source.
	if (creating && !conflict && !access(backing, 'w'))
		die('Cannot write to RAM backing directory\n');
	// The optional suffix is the reusable overlap in bytes. Its presence
	// also reserves a temporary inode, even when the overlap is zero.
	let overlap = replacing && key != '/' ? ':' + temporary : '';
	print(conflict ? 'conflict' : (creating ? 'inodes=' + creating + overlap + ' ' : '') +
		(sparse ? 'sparse ' : '') + ((bytes + 1023) / 1024) + ' ' + key);
	if (cache)
		for (let row in cache.largest) {
			if (!restart)
				push(cache.next, row.pair);
			if (index(cache.old, row.pair) >= 3)
				push(skip, row.name);
		}
	let renewed = !restart && cache && length(cache.largest);
	if (!conflict && (length(skip) || renewed))
		print('|', renewed ? join(',', cache.next) : '', '|', join(' ', skip));
	print('\n');
}

function require_space(available, required, entries) {
	if (available.inodes != null && entries > available.inodes)
		capacity_error('Insufficient free inodes for RAM write-back');
	let free = available.free;
	if (free < required)
		capacity_error('Insufficient space for RAM write-back: need ' + required +
			' KiB growth, short by ' + (required - free) + ' KiB including reserve');
}

function report_cleanup(file) {
	// A procd stderr message carries a PID and appears in the core log.
	// Feed the path as data, never as a shell argument.
	let message = 'Low space: removed ' + file + '\n';
	let logger = popen('exec logger -t AdGuardHome', 'w');
	if (logger) {
		logger.write(message);
		if (logger.close() == 0)
			return;
	}
	warn(message);
}

function protect(dir, memory, from, fallback, required, block, live, check_inodes, new_entries, initial_capacity, reserved) {
	let volume = dir;
	if (!directory(dir)) {
		// A missing destination has no files of its own to unlink. Estimate
		// growth on the backing filesystem, never remove its sibling logs.
		if (!from)
			return 0;
		if (lstat(dir) || !directory(fallback))
			die('Unsafe query log destination\n');
		volume = fallback;
	}
	if (!from && !lstat(dir + '/' + FILES[0]) && !lstat(dir + '/' + FILES[1]))
		return 0;
	let skip = 0, equal = [];
	let original = lstat(volume);
	for (let i = 0; i < length(FILES); i++) {
		let available = initial_capacity ?? capacity(volume), disk = available.free;
		initial_capacity = null;
		let ram = memory ? memory_headroom() : null;
		let missing = 0;
		if (from && disk >= 0 && available.inodes != null && available.inodes < new_entries + length(FILES) - i) {
			let creating = new_entries, eligible = 0, replacing = false;
			for (let j = i; j < length(FILES); j++) {
				let name = FILES[j], a = log_stat(from, name), b = log_stat(dir, name);
				if (b) {
					if (!layered)
						eligible++;
					let reuse = reusable(dir + '/' + name, b);
					if (a && (!reuse || reserved === null)) {
						if (a.size == b.size && a.mode == b.mode &&
						    sparse_equal(from + '/' + name, dir + '/' + name, a, b))
							equal[j] = true;
						else if (!reuse) {
							creating++;
							eligible++;
						}
						else
							replacing = true;
					}
				}
				else if (a) {
					creating++;
					eligible++;
				}
			}
			if (replacing) {
				creating++;
				// All upper replacements share one transient inode. When
				// none is available the logs can still be left in place.
				if (layered)
					eligible++;
			}
			missing = max(0, creating - available.inodes);
			if (missing > eligible)
				capacity_error('Insufficient inodes even after skipping query logs');
		}
		if (!missing && disk >= required && (ram == null || ram >= 0) &&
		    !(check_inodes && available.inodes === 0 && on_tmp_volume(volume))) {
			let extra = growth(from, dir, i, block, equal, reserved);
			// Check upper metadata before reading potentially large logs.
			if (from && upper && disk < required + extra)
				extra = growth(from, dir, i, block, equal, reserved, true);
			// Check equal sparse logs only if their worst-case allocation
			// would otherwise force deletion. Omit each verified pair for
			// this transfer only, so a concurrent change cannot fill a hole.
			if (from && disk < required + extra) {
				for (let j = i; j < length(FILES); j++) {
					let name = FILES[j], a = log_stat(from, name), b = log_stat(dir, name);
					if (a && b && !equal[j] && a.size == b.size && a.mode == b.mode &&
					    sparse_equal(from + '/' + name, dir + '/' + name, a, b))
						equal[j] = true;
				}
				extra = growth(from, dir, i, block, equal, reserved, true);
			}
			if (disk >= required + extra)
				break;
		}
		// Skipping a log saves its copy-up. Unlinking the old name may
		// only create a whiteout, so retain it unless already in distress.
		if (from && layered && disk >= 0) {
			require_space(available, required, new_entries);
			skip = i + 1;
			continue;
		}
		// When the disk itself still has headroom, don't sacrifice backups
		// for a transfer that even deleting both logs cannot accommodate.
		// Actual pressure still takes precedence over a pending write-back.
		if (from && disk >= 0 && disk < required) {
			let reclaim = 0;
			for (let j = i; j < length(FILES); j++)
				reclaim += (log_stat(dir, FILES[j])?.blocks || 0) * 512;
			if (disk + (reclaim + 1023) / 1024 < required)
				capacity_error('Insufficient space even after reclaiming query log copies');
		}
		// Never refill the volume from RAM in this same pass, even if
		// freeing the rotated copy was sufficient.
		skip = i + 1;
		let name = FILES[i], file = dir + '/' + name;
		if (volume == dir && log_stat(dir, name)) {
			if (live) {
				// Only root can compare the final path with the jailed process's
				// view. Ask for that comparison only when an unlink is needed.
				let proof = dir + '|' + identity(original) + ' ' +
					identity(live.process) + ' ' + identity(live.yaml);
				if (!live.proof) {
					print(proof + '\n');
					return 0;
				}
				if (live.proof != proof || !same_entry(live.proc, live.process) ||
				    !same_live_config(live))
					die('Live query log identity changed\n');
			}
			if (!directory(dir) || !same_entry(dir, original))
				die('Query log directory changed before cleanup\n');
			if (!unlink(file))
				die('Unable to remove query log\n');
			report_cleanup(file);
		}
	}
	if (from && skip == length(FILES))
		require_space(capacity(volume), required, new_entries);
	// 1 = rotated, 2 = both, 3 = verified current only.
	if (equal[0] && !skip)
		skip = 1;
	if (equal[1] && skip < 2)
		return skip ? 2 : 3;
	return skip;
}

function check_live_headroom(data, logs) {
	// Do not start an optional rsync while the live RAM filesystem or
	// system memory is exhausted. A stopped core still needs its final copy.
	let free = capacity(data).free, ram = memory_headroom();
	if (ram == null)
		die('Unable to check live RAM headroom\n');
	if (free >= 0 && ram >= 0)
		return;
	if (logs)
		protect(logs, true, null, null, 0, 0);
	free = capacity(data).free;
	ram = memory_headroom();
	if (free < 0 || ram == null || ram < 0)
		capacity_error('Insufficient memory for live RAM write-back after query log cleanup');
}

// A core switch has already budgeted its snapshot and rollback. Reduce
// only the pending RAM copy-up, stopping as soon as the deficit is covered.
function checkpoint(source, backing, block, need, entries) {
	if (!directory(source) || !directory(backing) || !(block > 0))
		exit(1);
	walk(source, backing, (name, src, dst) => {
		if (src.type != 'file' || dst?.type != 'file' || !src.size ||
		    src.size != dst.size || src.mode != dst.mode || src.mtime != dst.mtime ||
		    src.uid != dst.uid || src.gid != dst.gid ||
		    !sparse_equal(source + '/' + name, backing + '/' + name, src, dst))
			return;
		need -= ((src.size + block - 1) / block) * block;
		if (--entries <= 0 && need <= 0)
			exit(0);
	});
	exit(1);
}

function main(mode, work, backing, arg) {
	if (mode == 'checkpoint')
		checkpoint(work, backing, int(arg), int(ARGV[4]), int(ARGV[5]));
	let saving = mode == 'save' || mode == 'plan';
	if (!directory(work) || (saving && !directory(backing))) {
		if (mode == 'live')
			exit(3);
		if (saving)
			die('Invalid RAM write-back directory\n');
		return;
	}
	let live = null;
	if (mode == 'live') {
		if (!match(backing || '', /^[1-9][0-9]*$/))
			exit(3);
		let proc = '/proc/' + backing, config = work + '/AdGuardHome.yaml';
		live = { proc, config, process: lstat(proc), yaml: lstat(config), proof: arg };
		if (!live.process || !live.yaml)
			exit(3);
	}
	let before = mode == 'record' ? lstat(work + '/AdGuardHome.yaml') : null;
	// The YAML never moves. An empty dir_path follows the core's actual
	// --work-dir, which may be the independent RAM tree.
	let disk = work + '/data', data = getenv('AGH_QUERYLOG_DATA') || disk;
	let path = log_directory(work, data, live, mode == 'inspect' ? backing : null);
	let separate = data != disk;
	if (!separate && (saving || mode == 'stopped' || mode == 'ram' || mode == 'backing'))
		die('Missing independent RAM data directory\n');
	// Explicit references to the persistent data tree are not valid RAM
	// log targets. Do not grant permission even after a manual YAML edit.
	if (separate && path && (path == disk || index(path, disk + '/') == 0)) {
		if (saving)
			die('Persistent query log path conflicts with RAM write-back\n');
		path = null;
	}
	if (mode == 'inspect') {
		if (!safe_path(path))
			exit(3);
		print(path + '\n');
		return;
	}
	let signature = null, diskID = '';
	let actual = directory(data) ? lstat(data) : null;
	if (separate) {
		let persistent = directory(disk) ? lstat(disk) : null;
		if (!actual || !persistent || identity(actual) == identity(persistent) ||
		    ((saving || mode == 'ram' || mode == 'backing') && backing != disk) ||
		    (mode == 'plan' && arg != data))
			die('Invalid RAM and persistent query log directories\n');
		// Replacing either directory invalidates a prior binding, including
		// permission to remove a persistent copy under disk pressure.
		diskID = identity(persistent) + '|';
	}
	let logs = path == data ? actual : (directory(path) ? lstat(path) : null);
	if (logs && actual)
		signature = identity(lstat(work)) + '|' + diskID + identity(actual) +
			'|' + identity(logs) + '|' + path;
	let yaml = lstat(work + '/AdGuardHome.yaml');
	let revision = yaml ? join(':', [ identity(yaml), yaml.size, yaml.mtime, yaml.ctime ]) : null;
	if (mode == 'bind' || mode == 'record' || mode == 'respawn') {
		if (!signature)
			exit(3);
		if (mode == 'record' && (!before || !yaml ||
		    revision != join(':', [ identity(before), before.size, before.mtime, before.ctime ])))
			exit(3);
		if (mode == 'respawn') {
			// Linux /proc starttime is in USER_HZ ticks. Require the
			// canonical file written around startup. A later editor save
			// needs an explicit reload even when it restores old bytes.
			let up = int(split(readfile('/proc/uptime', 128) || '', '.')[0]);
			let started = time() - up + int(int(backing) / 100);
			if (!up || !yaml || !int(backing) || yaml.ctime < started - 1 || yaml.ctime > started + 2)
				exit(3);
		}
		print(signature + '\n');
		if (mode == 'record')
			print(revision + '\n');
		return;
	}
	// A pending SSH edit may describe a directory the running instance has
	// never used. Unconfirmed files still count towards ordinary growth.
	let bound = getenv('AGH_QUERYLOG_BINDING');
	let stopped = getenv('AGH_QUERYLOG_STOPPED_YAML');
	if (!signature || signature != bound || (stopped && stopped != revision)) {
		if (live)
			exit(3);
		path = null;
	}
	let internal = path && (path == data || index(path, data + '/') == 0) && directory(path);
	if (mode == 'stopped') {
		// No process root is available for external directories. The caller
		// authenticated both RAM and disk directories before entering here.
		if (internal)
			protect(path, true, null, null, 0, 0, null, true);
		return;
	}
	// For ambiguous or external log paths, budget every file under data
	// as ordinary growth and never guess which files could be deleted.
	let key = internal ? (path == data ? '.' : substr(path, length(data) + 1)) : '/';
	let block = saving ? lstat(backing)?.blksize : 0;
	if (saving && !(block > 0))
		die('Unable to determine write-back block size\n');
	if (saving) {
		backing_fs = volume_type(backing);
		layered = backing_fs == 'overlay';
	}
	if (mode == 'plan') {
		plan(arg, backing, key, block, ARGV[4]);
		return;
	}
	let required = 0, new_entries = 0, initial_capacity = null, reserved = null;
	if (mode == 'save') {
		let pending = match(arg || '', /^inodes=(\d+)(:(\d+))? /);
		if (pending) {
			new_entries = int(pending[1]);
			if (pending[2])
				reserved = int(pending[3]);
			arg = substr(arg, length(pending[0]));
		}
		let fields = match(arg || '', /^(sparse )?(\d+) (.+)$/);
		if (!fields || fields[3] != key)
			die('Missing RAM preflight or changed query log directory\n');
		if (ARGV[4] == 'online' || ARGV[4] == 'verify-online')
			check_live_headroom(data, internal ? path : null);
		required = int(fields[2]);
		if (reserved != null && (!new_entries || reserved > required * 1024))
			die('Invalid RAM replacement budget\n');
		if (fields[1]) {
			initial_capacity = capacity(backing);
			let dest = internal ? backing + substr(path, length(data)) : null;
			let logs = internal ? growth(path, dest, 0, block, null, reserved) : 0;
			let entries = new_entries;
			// Verify before sacrificing a rotation for an inode tentatively
			// charged to an equal sparse pair and also needed by a new log.
			if (internal && initial_capacity.inodes != null && initial_capacity.inodes < entries + length(FILES))
				for (let name in FILES)
					if (log_stat(path, name) && (layered || !log_stat(dest, name)))
						entries++;
			if (initial_capacity.free < required + logs ||
			    (initial_capacity.inodes != null && initial_capacity.inodes < entries)) {
				print('verify-sparse\n');
				return;
			}
		}
		if (!internal) {
			require_space(initial_capacity ?? capacity(backing), required, new_entries);
			return;
		}
	}
	else if (mode != 'backing' && path && directory(path) &&
	         (lstat(path + '/' + FILES[0]) || lstat(path + '/' + FILES[1])))
		protect(path, (mode == 'ram' && internal) || memory_volume(path), null, null, 0, 0, live, !!live);
	if (mode == 'disk' || mode == 'live' || !internal)
		return;
	let target = backing + substr(path, length(data));
	let skip = protect(target, false, saving ? path : null, backing, required, block, null, false,
		new_entries, initial_capacity, reserved);
	if (skip && saving)
		print(key + ' ' + skip + '\n');
}

main(ARGV[0], ARGV[1], ARGV[2], ARGV[3]);
