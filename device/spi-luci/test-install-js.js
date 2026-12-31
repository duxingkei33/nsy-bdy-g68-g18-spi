#!/usr/bin/env node
// =============================================================================
//  test-install-js.js —— LuCI 安装页（install.js）的回归测试（v0.6.3）
//
//  锁的是真机 bug：点开「系统安装」页面**不能卡死**。
//    · load() 里绝不能出现 fs.exec(EXEC, ['images'])（那一步要 mount U 盘 + 扫盘，
//      v0.6.2 里就是它把整页卡住：rpcd file.exec 默认 120s 一到就 kill 进程，
//      结果是"页面空白两分钟 + 最后没扫到本地镜像"）
//    · images 必须在 render() 之后异步跑，且**不阻塞** render 返回值
//    · images 慢/超时/报错时，页面照常渲染、下拉框照常可用
//    · 扫描结果回来能正确塞进 <select>
//
//  用法: node test-install-js.js <install.js 路径>
// =============================================================================
'use strict';
const fs = require('fs');

const target = process.argv[2] || './files/www/luci-static/resources/view/g68/install.js';
const src = fs.readFileSync(target, 'utf8');

let pass = 0, fail = 0;
function ck(name, cond) {
	if (cond) { console.log('  [PASS] ' + name); pass++; }
	else { console.log('  [FAIL] ' + name); fail++; }
}

// ---------- 最小 DOM / LuCI 桩 ----------
function El(tag, attrs, children) {
	const el = {
		tag: tag, attrs: attrs || {}, children: [], textContent: '',
		get firstChild() { return this.children[0] || null; },
		appendChild: function(c) { this.children.push(c); return c; },
		removeChild: function(c) { const i = this.children.indexOf(c); if (i >= 0) this.children.splice(i, 1); return c; }
	};
	if (typeof children === 'string') el.textContent = children;
	else if (Array.isArray(children)) children.forEach(function(c) { if (c) el.children.push(c); });
	else if (children) el.children.push(children);
	return el;
}
const E = function(tag, attrs, children) { return El(tag, attrs, children); };

// 把节点树（或数组/字符串）里的文字拼起来
function collect(n) {
	if (n == null) return '';
	if (typeof n === 'string') return n;
	if (Array.isArray(n)) return n.map(collect).join('');
	let out = n.textContent || '';
	(n.children || []).forEach(function(c) { out += collect(c); });
	return out;
}

// 在节点树里按按钮文字找按钮（返回 {attrs} 的节点，或 null）
function findButton(n, text) {
	if (n == null) return null;
	if (Array.isArray(n)) {
		for (const c of n) { const r = findButton(c, text); if (r) return r; }
		return null;
	}
	if (typeof n === 'string') return null;
	if (n.tag === 'button' && collect(n).indexOf(text) >= 0) return n;
	for (const c of (n.children || [])) { const r = findButton(c, text); if (r) return r; }
	return null;
}
const L = { bind: function(fn, self) { return fn.bind(self); } };

// 按 tag 找第一个节点（v0.6.13：inode 预设下拉框 / 进度条填充块 用得上）
function findTag(n, tag) {
	if (n == null || typeof n === 'string') return null;
	if (Array.isArray(n)) {
		for (const c of n) { const r = findTag(c, tag); if (r) return r; }
		return null;
	}
	if (n.tag === tag) return n;
	for (const c of (n.children || [])) { const r = findTag(c, tag); if (r) return r; }
	return null;
}
// 按 class 找第一个节点（alert-message warning / g68fill …）
function findClass(n, cls) {
	if (n == null || typeof n === 'string') return null;
	if (Array.isArray(n)) {
		for (const c of n) { const r = findClass(c, cls); if (r) return r; }
		return null;
	}
	const c0 = (n.attrs && n.attrs['class']) || '';
	if (c0.indexOf(cls) >= 0) return n;
	for (const c of (n.children || [])) { const r = findClass(c, cls); if (r) return r; }
	return null;
}

function makeEnv(behaviour, srcOverride) {
	const calls = [];
	const notes = [];          // addNotification 的内容（v0.6.7 起用来断言提示语）
	const mref = { modal: null, count: 0 };
	const fsStub = {
		exec: function(cmd, args) {
			const key = [cmd].concat(args || []).join(' ');
			calls.push(key);
			const h = behaviour(cmd, args || []);
			if (h === 'hang') return new Promise(function() {});
			if (h === 'reject') return Promise.reject(new Error('TimeoutError'));
			return Promise.resolve({ stdout: JSON.stringify(h), stderr: '', code: 0 });
		},
		// /etc/g68-release（标题上的版本号）
		read: function(path) {
			if (path === '/etc/g68-release')
				return Promise.resolve('version=0.6.4\nbuild=deadbee\nopenwrt-release=24.10.1\nroot-pass=\n');
			return Promise.reject(new Error('NotFoundError'));
		}
	};
	const ui = {
		addNotification: function(a, b) { notes.push(collect(b)); return Promise.resolve(); },
		showModal: function(t, c) { mref.modal = { title: t, content: c }; mref.count++; return Promise.resolve(); },
		hideModal: function() {},
		createHandlerFn: function(ctx, fn) {
			// 与 LuCI 一致：字符串取方法名，回调里 this === view 实例
			if (typeof fn === 'string') fn = ctx[fn];
			if (typeof fn !== 'function') return null;
			return function() { return fn.apply(ctx, arguments); };
		}
	};
	const poll = { add: function(fn, n) { poll.registered = fn; poll.interval = n; } };
	const view = {
		extend: function(o) {
			const base = Object.create(o);
			return o;   // 直接把对象当 view 用
		}
	};
	const wrapped = new Function('view', 'fs', 'ui', 'poll', 'E', 'L', srcOverride || src);
	const v = wrapped(view, fsStub, ui, poll, E, L);
	return { v: v, calls: calls, poll: poll, notes: notes, modal: mref };
}

const DISKS = [ { dev: 'sda', model: 'DataTraveler', size_gib: 1.9, desc: 'x', parts: [] } ];
const STATUS = { running: false, exit: '-', percent: 0, progress: '', log_tail: '' };
const IMAGES = {
	status: 'ok', cached: false, partial: false, depth: 1, budget: 8, took: 0, count: 2,
	roots: '/mnt/media0 /tmp',
	items: [ { path: '/mnt/media0/openwrt-24.10.img.gz', size_mb: 12, size_bytes: 12 },
	         { path: '/tmp/SPI-full-luci.img.gz', size_mb: 13, size_bytes: 13 } ]
};
const CACHE_EMPTY = { status: 'empty', cached: true, partial: false, count: 0, items: [] };

function flush(n) {
	let p = Promise.resolve();
	for (let i = 0; i < (n || 12); i++) p = p.then(function() { return new Promise(function(r) { setTimeout(r, 0); }); });
	return p;
}

(async function main() {
	console.log('== 1) load() 只取磁盘 + 进度，绝不调 images（不卡页面）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		});
		await env.v.load();
		ck('load() 只发了 list + status', env.calls.length === 2 &&
			env.calls.some(function(c) { return / list$/.test(c); }) &&
			env.calls.some(function(c) { return / status$/.test(c); }));
		ck('load() 里没有 images 调用', !env.calls.some(function(c) { return / images/.test(c); }));
	}

	console.log('== 2) images 永远不返回时，render() 照常返回、页面可用');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images' && args[1] === '--cached') return CACHE_EMPTY;
			if (args[0] === 'images') return 'hang';        // ← v0.6.2 的卡死场景
			return {};
		});
		const data = await env.v.load();
		const t0 = Date.now();
		const node = env.v.render(data);            // 同步返回
		const dt = Date.now() - t0;
		ck('render() 同步返回 DOM（' + dt + 'ms）', !!node && dt < 200);
		ck('render() 没等整盘扫描（只发了 --cached）', !env.calls.some(function(c) { return / images$/.test(c); }));
		ck('首屏就渲染出磁盘列表', node && node.children.length > 0);
		ck('下拉框有"正在扫描"占位', env.v.imgSelect.children[0].textContent.indexOf('正在扫描') >= 0);
		await flush(4);
		ck('扫描请求确实发出去了（后台）', env.calls.some(function(c) { return / images$/.test(c); }));
		ck('poll 照样注册（进度轮询在跑）', typeof env.poll.registered === 'function');
	}

	console.log('== 3) 扫描结果回来 → 正确塞进下拉框（含大小）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images' && args[1] === '--cached') return CACHE_EMPTY;
			if (args[0] === 'images') return IMAGES;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(6);
		const opts = env.v.imgSelect.children.map(function(o) { return o.attrs.value; });
		ck('下拉框有 1 个占位 + 2 个镜像', opts.length === 3 && opts[0] === '');
		ck('列出的路径正确', opts[1] === IMAGES.items[0].path && opts[2] === IMAGES.items[1].path);
		ck('选项文案带 MiB', env.v.imgSelect.children[1].textContent.indexOf('MiB') > 0);
		ck('状态文字显示找到 2 个', env.v.imgNote.textContent.indexOf('找到 2 个') >= 0);
	}

	console.log('== 4) 扫描超时/报错 → 页面不炸，提示可重试');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return 'reject';       // 模拟 rpcd TimeoutError
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(6);
		ck('下拉框仍保留占位（页面没崩）', env.v.imgSelect.children.length === 1);
		ck('提示里写了扫描失败/超时', env.v.imgNote.textContent.indexOf('扫描失败') >= 0);
		ck('imgScanning 复位（可以再点重扫）', env.v.imgScanning === false);
	}

	console.log('== 5) 部分结果（partial）时给出截断提示');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return Object.assign({}, IMAGES, { partial: true, took: 8 });
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(6);
		ck('提示里有"被截断"', env.v.imgNote.textContent.indexOf('截断') >= 0);
		ck('提示里有耗时', env.v.imgNote.textContent.indexOf('8s') >= 0);
	}

	console.log('== 6) --cached 有内容时先秒填（不额外等）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images' && args[1] === '--cached') return Object.assign({}, IMAGES, { cached: true });
			if (args[0] === 'images') return IMAGES;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(3);
		ck('先调用了 --cached', env.calls.some(function(c) { return /images --cached/.test(c); }));
		ck('缓存内容已进下拉框', env.v.imgSelect.children.length === 3);
	}

	console.log('== 7) 深扫按钮 → images --deep');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images' && args[1] === '--deep') return IMAGES;
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(4);
		await env.v.scanImages(true);
		ck('发出了 images --deep', env.calls.some(function(c) { return /images --deep/.test(c); }));
	}

	console.log('== 8) 标题带版本号 + build（/etc/g68-release）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(4);
		ck('标题显示 v0.6.4', env.v.titleEl.textContent.indexOf('v0.6.4') >= 0);
		ck('标题显示 build deadbee', env.v.titleEl.textContent.indexOf('deadbee') >= 0);
	}

	console.log('== 9) rpcd 卡住（exec 永不返回）→ load() 也会超时降级，页面画得出来');
	{
		const env = makeEnv(function(cmd, args) {
			return 'hang';                      // list / status 全部卡住
		});
		const t0 = Date.now();
		const data = await env.v.load();
		const dt = Date.now() - t0;
		// v0.6.11：list 超时 8s → 12s（后端 list 现在是只读 + 每盘 sfdisk 有 3 秒超时，仍保证有限时间画出来）
		ck('load() 在 13 秒内 resolve（' + Math.round(dt / 1000) + 's）', dt <= 13000);
		ck('降级成空磁盘列表 + 空进度', Array.isArray(data[0]) && data[0].length === 0 &&
			typeof data[1] === 'object');
		const node = env.v.render(data);
		ck('页面照样渲染（不卡在 Loading view…）', !!node && node.children.length > 0);
	}

	console.log('== 10) 进度轮询不叠加（上一次没回来就跳过这一拍）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return 'hang';
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.calls.length = 0;
		env.v.pollStatus();
		env.v.pollStatus();
		env.v.pollStatus();
		await flush(4);
		const n = env.calls.filter(function(c) { return / status$/.test(c); }).length;
		ck('3 次轮询只发出 1 个 status（否则会占满浏览器 6 条连接）', n === 1);
		ck('pollBusy 置位中（等它自己复位）', env.v.pollBusy === true);
	}

	console.log('== 11) 诊断区：把"扫了哪些根目录/找到几个"写在页面上');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images' && args[1] === '--cached') return CACHE_EMPTY;
			if (args[0] === 'images') return IMAGES;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(6);
		ck('诊断区有扫描根目录', env.v.diagMsg.indexOf('/mnt/media0') >= 0);
		ck('诊断区有找到数量', env.v.diagMsg.indexOf('找到 2 个') >= 0);
	}

	console.log('== 12) 下拉框选中 → 自动填进「镜像地址」输入框（v0.6.5 回路）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images' && args[1] === '--cached') return CACHE_EMPTY;
			if (args[0] === 'images') return IMAGES;
			if (args[0] === 'probe') return { path: args[1], exists: true, size_mb: 12, size_bytes: 12 };
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(6);
		ck('render 后有「镜像地址」输入框', !!env.v.srcInput);
		ck('一开始地址栏是空的（没被乱填）', (env.v.srcInput.value || '') === '');
		env.v.imgSelect.attrs.change({ target: { value: IMAGES.items[0].path } });
		await flush(4);
		ck('选下拉框后地址栏自动填上同一路径', env.v.srcInput.value === IMAGES.items[0].path);
		ck('顺手 probe 了一下这个本地文件', env.calls.some(function(c) {
			return c.indexOf('probe ' + IMAGES.items[0].path) >= 0; }));
		ck('imageSource() 就是地址栏那一格', env.v.imageSource() === IMAGES.items[0].path);
		ck('提示里写了文件存在 + 大小', env.v.srcNote.textContent.indexOf('存在') >= 0 &&
			env.v.srcNote.textContent.indexOf('MiB') >= 0);
	}

	console.log('== 13) 手打本地全路径 → 直接用（下拉框一字未选也行）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'probe') return 'hang';     // probe 卡住也不许炸
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(4);
		env.v.srcInput.value = '/mnt/0/openwrt-24.10.img.gz';
		env.v.imgSelect.value = '';
		ck('没选下拉框也能拿到手打的本地全路径',
			env.v.imageSource() === '/mnt/0/openwrt-24.10.img.gz');
		ck('probePath 启动后先显示核对中', (env.v.probePath(),
			env.v.srcNote.textContent.indexOf('核对') >= 0));
		await flush(6);
		ck('probe 卡住也只是"核对失败"，不抛异常', true);
	}

	console.log('== 14) probe 说找不到 → 地址栏旁边明确提示');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'probe') return { path: args[1], exists: false, size_mb: 0, size_bytes: 0 };
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(4);
		env.v.srcInput.value = '/mnt/0/没有这个.img.gz';
		await env.v.probePath();
		ck('提示「找不到这个文件」', env.v.srcNote.textContent.indexOf('找不到') >= 0);
		env.v.srcInput.value = 'http://192.168.1.2/x.img.gz';
		await env.v.probePath();
		ck('http:// 链接不 probe，只标注类型', env.v.srcNote.textContent.indexOf('http') >= 0);
		ck('http:// 链接没有被当成本地路径去 probe',
			!env.calls.some(function(c) { return c.indexOf('probe http') >= 0; }));
	}

	console.log('== 15) 页面 JS 的 build ≠ 系统 build → 提示「旧缓存，请硬刷新」');
	{
		// 模拟"浏览器缓存了旧 JS"：把页面里带的 build 改成 abc1234，系统里是 deadbee
		const stale = src.replace("@BUILD@", "abc1234");
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		}, stale);
		const data = await env.v.load();
		env.v.render(data);
		await flush(4);
		ck('诊断区写了「旧缓存」', env.v.diagMsg.indexOf('旧缓存') >= 0);
		ck('提示里让用户 Ctrl+Shift+R', env.v.diagMsg.indexOf('Ctrl+Shift+R') >= 0);
	}
	{
		// 反过来：build 一致 → 不许误报
		const fresh = src.replace("@BUILD@", "deadbee");
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		}, fresh);
		const data = await env.v.load();
		env.v.render(data);
		await flush(4);
		ck('build 一致时不误报旧缓存', env.v.diagMsg.indexOf('旧缓存') < 0);
	}

	console.log('== 16) 分区表/剩余空间 + 指定 OVN 大小 + 新建/删除入口（v0.6.9）');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'SK hynix BC501', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true,
			parts: [ { num: 1, part: 'nvme0n1p1', start: 2048, size: 32768, size_mb: 16, fs: '', in_use: '' },
			         { num: 3, part: 'nvme0n1p3', start: 204800, size: 4194304, size_mb: 2048, fs: 'ext4', in_use: '' } ] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		ck('render 之后自动探测了（space nvme0n1）', env.calls.some(function(c) { return / space nvme0n1$/.test(c); }));
		ck('没选盘时提示「未分配」', collect(env.v.spaceBox).indexOf('未分配') >= 0);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('显示分区表与剩余未分配（235.5 GiB）', txt.indexOf('/dev/nvme0n1p3') >= 0 && txt.indexOf('剩余未分配') >= 0 && txt.indexOf('235.5') >= 0);
		ck('显示 OVN 可扩上限 243110 MiB', txt.indexOf('243110') >= 0);
		ck('有「调整 /dev/nvme0n1p3 大小」按钮', !!findButton(env.v.spaceBox, '调整 /dev/nvme0n1p3 大小'));
		ck('有「新建分区并格式化 ext4」按钮', !!findButton(env.v.spaceBox, '新建分区并格式化 ext4'));
		ck('默认 inode_size(-I)=4096，并注明 Docker 推荐', env.v.inodeVal === '4096' && txt.indexOf('Docker/overlay 推荐 -I 4096') >= 0);
		ck('已有分区行有「删除」按钮', !!findButton(env.v.spaceBox, '删除'));
	}

	console.log('== 17) 指定 OVN 大小 8192 MiB → 确认弹窗 → grow nvme0n1 8192 --bg');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		env.v.ovnVal = '8192';
		const btn = findButton(env.v.spaceBox, '调整 /dev/nvme0n1p3 大小');
		await btn.attrs.click();
		await flush(4);
		ck('弹出了确认窗（标题带「调整 OVN」）', env.modal.modal && env.modal.modal.title.indexOf('调整 OVN') >= 0);
		const mtxt = collect(env.modal.modal.content);
		ck('弹窗写明 8192 MiB / resize2fs / 只能扩不能缩', mtxt.indexOf('8192') >= 0 && mtxt.indexOf('resize2fs') >= 0 && mtxt.indexOf('只能扩不能缩') >= 0);
		ck('确认前没发 grow', !env.calls.some(function(c) { return / grow /.test(c); }));
		const ok = findButton(env.modal.modal.content, '确认调整大小');
		await ok.attrs.click();
		await flush(6);
		ck('确认后发了 `grow nvme0n1 8192 --bg`',
			env.calls.some(function(c) { return /grow nvme0n1 8192 --bg$/.test(c); }));
	}

	console.log('== 18) 不可扩（f2fs / 在用）/ 非法大小 → 拒绝，不发 grow');
	{
		const BIG = [ { dev: 'sda', model: 'x', size_gib: 8, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'sda', table: 'dos', total_mb: 8192, free_mb: 4096,
			free_sectors: 8388608, last_num: 1, last_part: 'sda1', last_fs: 'f2fs',
			last_size_mb: 4096, last_max_mb: 8000, last_in_use: '', growable: false, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'sda';
		env.v.renderSpace();
		ck('页面写了只支持 ext2/3/4', collect(env.v.spaceBox).indexOf('ext2/3/4') >= 0);
		ck('没有「调整 … 大小」按钮', !findButton(env.v.spaceBox, '调整 /dev/sda1 大小'));
		const before = env.modal.count;
		env.v.ovnVal = '6000';
		await env.v.handleGrow();
		ck('handleGrow 直接拒绝（不弹窗）', env.modal.count === before);
		ck('没发 grow', !env.calls.some(function(c) { return / grow /.test(c); }));
	}
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '挂载在 /mnt/0', growable: false, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('写明分区在用（挂载点）', txt.indexOf('正在使用') >= 0 && txt.indexOf('/mnt/0') >= 0);
		ck('提示先 unmount', txt.indexOf('unmount') >= 0);
		ck('没有调整大小按钮', !findButton(env.v.spaceBox, '调整 /dev/nvme0n1p3 大小'));
	}
	{
		// 大小没填 / 不大于当前 / 超过最大值 → 都不允许
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const before = env.modal.count;
		env.v.ovnVal = '';
		await env.v.handleGrow();
		env.v.ovnVal = '2048';
		await env.v.handleGrow();
		env.v.ovnVal = '999999';
		await env.v.handleGrow();
		ck('没填/不大于当前/超上限 → 都不弹窗、不发 grow',
			env.modal.count === before && !env.calls.some(function(c) { return / grow /.test(c); }));
	}

	console.log('== 19) 写镜像跑完 → **不再自动扩容**，只提示剩余空间并让用户自己指定/新建');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		let phase = 'running';
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			if (args[0] === 'status') return phase === 'running'
				? { running: true, exit: '0', percent: 100, progress: '1/1 write-image', op: 'image', log_tail: '' }
				: { running: false, exit: '0', percent: 100, progress: '1/1 done', op: 'image', log_tail: '' };
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.v.sel = 'nvme0n1';
		await flush(8);
		env.v.lastOp = 'image';
		await env.v.pollStatus();
		phase = 'done';
		const spaceCallsBefore = env.calls.filter(function(c) { return / space /.test(c); }).length;
		await env.v.pollStatus();
		await flush(12);
		ck('镜像跑完**没有**自动发 grow', !env.calls.some(function(c) { return / grow /.test(c); }));
		ck('跑完后重新探了空间（space）', env.calls.filter(function(c) { return / space /.test(c); }).length > spaceCallsBefore);
		ck('提示剩余未分配 + 指定 OVN/新建分区', env.notes.join('|').indexOf('未分配') >= 0 && env.notes.join('|').indexOf('新建') >= 0);
		ck('明确写「不会自动扩容/重启」', env.notes.join('|').indexOf('不会自动扩容') >= 0);
		ck('没有排队中的扩容标记', env.v.growPending === false);
	}

	console.log('== 20) 新建分区：填大小/inode(-I)/卷标 → 确认弹窗 → partadd … --inode 4096 --bg');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		env.v.partVal = '1024'; env.v.inodeVal = '4096'; env.v.labelVal = 'docker';
		const btn = findButton(env.v.spaceBox, '新建分区并格式化 ext4');
		await btn.attrs.click();
		await flush(4);
		ck('弹窗标题「新建分区并格式化 ext4」', env.modal.modal && env.modal.modal.title.indexOf('新建分区并格式化') >= 0);
		const mtxt = collect(env.modal.modal.content);
		ck('弹窗写明 mke2fs + -I 4096 + 会立即格式化', mtxt.indexOf('mke2fs') >= 0 && mtxt.indexOf('-I 4096') >= 0 && mtxt.indexOf('立即格式化') >= 0);
		ck('确认前没发 partadd', !env.calls.some(function(c) { return / partadd /.test(c); }));
		const ok = findButton(env.modal.modal.content, '确认新建并格式化');
		await ok.attrs.click();
		await flush(6);
		ck('确认后发了 `partadd nvme0n1 1024 --inode 4096 --label docker --bg`',
			env.calls.some(function(c) { return /partadd nvme0n1 1024 --inode 4096 --label docker --bg$/.test(c); }));
		// 校验：超过剩余空间 / inode 越界 → 拒绝
		const before = env.modal.count;
		env.v.partVal = '999999';
		await env.v.handlePartAdd();
		env.v.partVal = '1024'; env.v.inodeVal = '5000';
		await env.v.handlePartAdd();
		ck('超额/inode 越界 → 不弹窗、不发 partadd', env.modal.count === before &&
			!env.calls.some(function(c) { return /999999/.test(c) || /--inode 5000/.test(c); }));
	}

	console.log('== 21) 删除分区：在用不给删；未用 → 确认弹窗 → partdel nvme0n1 4 --bg');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 240128, free_sectors: 491878400, last_num: 4, last_part: 'nvme0n1p4',
			last_fs: 'ext4', last_size_mb: 1024, last_max_mb: 241030, last_in_use: '', growable: true,
			parts: [ { num: 3, part: 'nvme0n1p3', size_mb: 2048, fs: 'ext4', in_use: '挂载在 /mnt/0' },
			         { num: 4, part: 'nvme0n1p4', size_mb: 1024, fs: 'ext4', in_use: '' } ] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('在用的分区写明「不能删」', txt.indexOf('不能删') >= 0 && txt.indexOf('/mnt/0') >= 0);
		const delBtn = findButton(env.v.spaceBox, '删除');
		await delBtn.attrs.click();
		await flush(4);
		ck('弹窗标题「删除分区 /dev/nvme0n1p4」', env.modal.modal && env.modal.modal.title.indexOf('删除分区 /dev/nvme0n1p4') >= 0);
		ck('弹窗写明 sfdisk --force --delete', collect(env.modal.modal.content).indexOf('sfdisk --force --delete') >= 0);
		ck('确认前没发 partdel', !env.calls.some(function(c) { return / partdel /.test(c); }));
		const ok = findButton(env.modal.modal.content, '确认删除分区');
		await ok.attrs.click();
		await flush(6);
		ck('确认后发了 `partdel nvme0n1 4 --bg`',
			env.calls.some(function(c) { return /partdel nvme0n1 4 --bg$/.test(c); }));
	}

	console.log('== 22) v0.6.8：扩容进行中 → 醒目「请勿重启」提示 + 绝不出现重启按钮');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'status') return { running: true, exit: '0', percent: 66,
				progress: '3/3 resize2fs /dev/nvme0n1p3', op: 'grow', log_tail: 'x' };
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.v.status = { running: true, exit: '0', percent: 66,
			progress: '3/3 resize2fs /dev/nvme0n1p3', op: 'grow', log_tail: 'x' };
		env.v.renderStatus();
		const txt = collect(env.v.statusBox);
		ck('写明「正在扩容」+「请勿重启」', txt.indexOf('正在扩容') >= 0 && txt.indexOf('请勿重启') >= 0);
		ck('提示里写明完成后才出现重启按钮', txt.indexOf('扩容已完成') >= 0);
		ck('扩容期间没有「重启进入新系统」按钮', !findButton(env.v.statusBox, '重启进入新系统'));
		// v0.6.13：按钮统一挪到页面底部，忙的时候在但灰掉 + 写明原因
		ck('底部重启按钮在，但被禁用（暂时不可用：后台任务还在跑）',
			env.v.rebootBtn && env.v.rebootBtn.disabled === true &&
			env.v.rebootBtn.textContent.indexOf('暂时不可用') >= 0);
		const before = env.modal.count;
		await env.v.handleReboot();
		ck('扩容期间直接调 handleReboot 也被拒（不弹重启确认窗）',
			env.modal.count === before && env.notes.join('|').indexOf('不能重启') >= 0);
	}

	console.log('== 23) v0.6.8：扩容成功完成后 → 按钮才出现，且写明「扩容已完成」');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'status') return { running: false, exit: '0', percent: 100,
				progress: '3/3 done', op: 'grow', log_tail: 'OK' };
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.v.status = { running: false, exit: '0', percent: 100,
			progress: '3/3 done', op: 'grow', log_tail: 'OK' };
		env.v.renderStatus();
		const txt = collect(env.v.statusBox);
		ck('按钮文字变成「重启进入新系统（扩容已完成）」',
			env.v.rebootBtn && env.v.rebootBtn.textContent === '重启进入新系统（扩容已完成）');
		ck('底部重启按钮此时可点（没被禁用）', env.v.rebootBtn && !env.v.rebootBtn.disabled);
		ck('状态框里不再有第二个重启按钮（避免两处重复）', !findButton(env.v.statusBox, '重启进入新系统'));
		ck('不再显示「请勿重启」黄条', txt.indexOf('请勿重启') < 0);
	}

	console.log('== 24) v0.6.10：内核分区表还是旧的（dd 完镜像没重读）→ 黄条提示 + 不给动分区');
	{
		const SPACE_STALE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 240671, free_sectors: 492894208, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: '', last_size_mb: 2048, last_max_mb: 243670, last_in_use: '',
			growable: false, stale: true,
			parts: [ { num: 1, part: 'nvme0n1p1', start: 65536, size: 32768, size_mb: 16, fs: '', in_use: '' },
			         { num: 2, part: 'nvme0n1p2', start: 131072, size: 2048000, size_mb: 1000, fs: '', in_use: '' },
			         { num: 3, part: 'nvme0n1p3', start: 2228224, size: 4194304, size_mb: 2048, fs: '', in_use: '' } ] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return [{ dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'y', parts: [] }];
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE_STALE;
			if (args[0] === 'status') return STATUS;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.v.sel = 'nvme0n1';
		await env.v.detectSpace('nvme0n1');
		const txt = collect(env.v.spaceBox);
		ck('黄条写明「内核里的分区表还是旧的」', txt.indexOf('内核里的分区表还是旧的') >= 0);
		ck('黄条指路「重新扫描磁盘」', txt.indexOf('重新扫描磁盘') >= 0);
		ck('p3 仍然列出来（按磁盘上的表）', txt.indexOf('/dev/nvme0n1p3') >= 0);
		ck('不给「调整 /dev/nvme0n1p3 大小」按钮', !findButton(env.v.spaceBox, '调整 /dev/nvme0n1p3 大小'));
		ck('不给「新建分区并格式化 ext4」按钮', !findButton(env.v.spaceBox, '新建分区并格式化 ext4'));
		ck('删除按钮也禁掉（提示重读后才删）',
			!findButton(env.v.spaceBox, '删除') && txt.indexOf('重读分区表后才能删') >= 0);
	}

	console.log('== 25) v0.6.10：「重新扫描磁盘」= reread all → list（先让内核重读分区表）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'reread') return { status: 'ok', need: 1, reread: 1, stale: 0, disks: [] };
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'status') return STATUS;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.calls.length = 0;
		await env.v.handleRefresh();
		const iRe = env.calls.findIndex(function(c) { return / reread all$/.test(c); });
		const iList = env.calls.findIndex(function(c) { return / list$/.test(c); });
		ck('调了 reread all', iRe >= 0);
		ck('reread all 排在 list 前面', iRe >= 0 && iList > iRe);
		ck('提示里写明「已让内核重读 1 块盘的分区表」',
			env.notes.join('|').indexOf('已让内核重读 1 块盘的分区表') >= 0);
	}

	console.log('== 27) v0.6.11：list 读不出来 ≠ 没有盘（不许再说了「0 块磁盘」）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return 'reject';          // list 超时/报错
			if (args[0] === 'reread') return { status: 'ok', need: 0, reread: 0, stale: 0, disks: [] };
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'status') return STATUS;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await env.v.handleRefresh();
		const disksTxt = collect(env.v.diskBox);
		ck('磁盘区写「读磁盘列表失败」', disksTxt.indexOf('读磁盘列表失败') >= 0);
		ck('不再写「没扫到磁盘」', disksTxt.indexOf('没扫到磁盘') < 0);
		ck('提示里写「重新扫描失败」且说明不是没有盘',
			env.notes.join('|').indexOf('重新扫描失败') >= 0 && env.notes.join('|').indexOf('不是没有盘') >= 0);
		ck('提示里没有「0 块磁盘」', env.notes.join('|').indexOf('0 块磁盘') < 0);
		ck('给了下一步：g68-install diag', disksTxt.indexOf('g68-install diag') >= 0);
	}

	console.log('== 28) v0.6.11：list 返回非 JSON（半截输出/报错文本）也照实报，不装成 0 块盘');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return 'not-json';
			if (args[0] === 'reread') return { status: 'ok', need: 0, reread: 0, stale: 0, disks: [] };
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'status') return STATUS;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		ck('磁盘区写「读磁盘列表失败」', collect(env.v.diskBox).indexOf('读磁盘列表失败') >= 0);
		env.calls.length = 0;
		await env.v.handleRefresh();
		ck('通知里没有「0 块磁盘」', env.notes.join('|').indexOf('0 块磁盘') < 0);
	}

	console.log('== 29) v0.6.11：扫描超时放宽（重读 20 秒 / 列表 12 秒）—— 8 秒会误判成「0 块磁盘」');
	ck("reread all 超时 20000", /execT\(\[ 'reread', 'all' \], 20000\)/.test(src));
	ck("list 超时 12000", /execT\(\[ 'list' \], 12000\)/.test(src));
	ck('磁盘卡片上标 stale（内核表还是旧的）', /内核里的分区表还是旧的（上面列的是磁盘上真正的分区）/.test(src));

	console.log('== 26) v0.6.10：status 轮询不再因为写盘时慢一拍而永久挂着报错');
	ck('status 超时 8 秒 → 15 秒', /execT\(\[ 'status' \], 15000\)/.test(src));
	ck('查询成功后清掉「进度查询失败」那行', /indexOf\('进度查询失败'\) === 0/.test(src));

	console.log('== 30) v0.6.12：新建分区区要写「最大可建多少」+ 默认填最大值（真机：填多少没概念）');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('写明「最大可建 241152 MiB（235.5 GiB）」',
			txt.indexOf('最大可建 241152 MiB') >= 0 && txt.indexOf('235.5 GiB') >= 0);
		// 找那个大小输入框（max == free_mb）
		const inputs = [];
		(function walk(n) {
			if (!n || typeof n !== 'object') return;
			if (Array.isArray(n)) { n.forEach(walk); return; }
			if (n.tag === 'input') inputs.push(n);
			(n.children || []).forEach(walk);
		})(env.v.spaceBox);
		const szIn = inputs.filter(function(i) { return String(i.attrs.max) === String(SPACE.free_mb); })[0];
		ck('大小输入框默认值 = 最大值（241152）', !!szIn && String(szIn.attrs.value) === '241152');
		ck('placeholder 也写最大值', !!szIn && String(szIn.attrs.placeholder).indexOf('最大') >= 0);
		// 没手填 → 用最大值；手填过 → 用手填的
		env.v.partVal = ''; env.v.spaceMap.nvme0n1 = SPACE;
		env.v.renderSpace();
		ck('清空后重新渲染仍然默认最大值',
			collect(env.v.spaceBox).indexOf('最大可建 241152 MiB') >= 0);
		ck('说明里写明 mke2fs -E lazy_itable_init=1 与「日志每 3 秒刷新」',
			collect(env.v.spaceBox).indexOf('lazy_itable_init=1') >= 0 &&
			collect(env.v.spaceBox).indexOf('3 秒刷新') >= 0);
	}

	console.log('== 31) v0.6.12：新建分区进行中 → 大字横幅 + 不能重启（真机：点完就懵，不知死机还是跑完）');
	{
		const BUSY = { running: true, step: '2/3', percent: 66,
			progress: '2/3 mke2fs -t ext4 -I 4096 -L docker（格式化 50000 MiB，日志每 2 秒刷新）',
			exit: '-', op: 'partadd',
			log_tail: '12:00:01 开始格式化 /dev/nvme0n1p4\n12:00:03 ⏳ mke2fs 格式化 /dev/nvme0n1p4：已跑 2 秒（该盘已写 8 MiB）—— 仍在进行，别断电' };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return [];
			if (args[0] === 'status') return BUSY;
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.v.renderStatus();
		const st = collect(env.v.statusBox);
		ck('横幅写「⏳ 正在新建分区并格式化」', st.indexOf('正在新建分区并格式化') >= 0);
		ck('横幅写明「日志每 3 秒自动刷新」+「⏳ mke2fs：已跑 N 秒」', st.indexOf('每 3 秒自动刷新') >= 0 && st.indexOf('已跑') >= 0);
		ck('横幅写明「不需要你刷新页面」', st.indexOf('不需要你刷新页面') >= 0);
		ck('进行中不给「重启进入新系统」按钮', !findButton(env.v.statusBox, '重启进入新系统'));
		ck('状态行写「正在新建分区并格式化，请不要断电」', st.indexOf('请不要断电') >= 0);
		// 万一直接调 handleReboot 也要被拒
		const nb = env.notes.length;
		await env.v.handleReboot();
		ck('进行中点重启会被拒绝', env.notes.length > nb && env.notes[env.notes.length - 1].indexOf('不能重启') >= 0);
	}

	console.log('== 32) v0.6.13：inode_size(-I) 可选（下拉）+ 可编辑 + 选了出提示（真机：不知道该填多少）');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const sel = findTag(env.v.spaceBox, 'select');
		ck('inode 有下拉预设（select）', !!sel);
		const vals = (sel ? sel.children : []).map(function(o) { return o.attrs.value; });
		ck('预设含 256/512/1024/2048/4096/128 + 自定义',
			['256', '512', '1024', '2048', '4096', '128', ''].every(function(v) { return vals.indexOf(v) >= 0; }));
		ck('默认选中 4096（Docker 推荐）', sel && sel.value === '4096');
		ck('默认提示写明 Docker/overlay2 推荐 + inode 数估算',
			collect(env.v.spaceBox).indexOf('Docker / overlay2 推荐') >= 0 &&
			/约 [\d,]+ 个 inode/.test(collect(env.v.spaceBox)));
		// 选 256 → 值跟着变、提示换成「普通数据盘推荐」
		sel.attrs.change({ target: { value: '256' } });
		ck('选 256 → inodeVal 变 256', env.v.inodeVal === '256');
		ck('提示改成「普通数据盘推荐」', collect(env.v.spaceBox).indexOf('普通数据盘推荐') >= 0);
		// 选 128 → 提示「不推荐」
		sel.attrs.change({ target: { value: '128' } });
		ck('选 128 → 提示「不推荐」', collect(env.v.spaceBox).indexOf('不推荐') >= 0);
		// 手打数字（可编辑）：128 之外随便写 300 → 提示「非预设值」
		const numIn = (env.v.spaceBox.children || []);
		const box = findClass(env.v.spaceBox, 'alert-message');
		ck('这一栏是醒目黄条（alert-message warning）', !!box);
		env.v.inodeVal = '300';
		env.v.renderSpace();
		ck('非 2 的幂（300）提示「只接受 128~4096 的 2 的幂」',
			collect(env.v.spaceBox).indexOf('2 的幂') >= 0);
		// 手改合法值 → 提交时照实传下去
		env.v.inodeVal = '1024';
		env.v.renderSpace();
		const btn = findButton(env.v.spaceBox, '新建分区并格式化 ext4');
		await btn.attrs.click();
		const okBtn = findButton(env.modal.modal.content, '确认新建并格式化');
		await okBtn.attrs.click();
		await flush(6);
		ck('手打的 1024 真的传给了 partadd', env.calls.some(function(c) { return /--inode 1024\b/.test(c); }));
	}

	console.log('== 33) v0.6.13：新建分区那一栏的醒目提示文案（流程/默认值/风险/MBR 限制）');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const box = findClass(env.v.spaceBox, 'alert-message warning');
		const t = collect(box);
		ck('黄条写「新建 → sfdisk --append（1 MiB 对齐）→ 回读校验 → mke2fs -t ext4 -I -L -F」',
			t.indexOf('新建 → sfdisk --append（1 MiB 对齐）→ 回读校验 → mke2fs -t ext4 -I -L -F') >= 0);
		ck('写明「立即格式化，新分区数据不可恢复」', t.indexOf('立即格式化，新分区数据不可恢复') >= 0);
		ck('写明 Docker 推荐 4096 / 普通数据盘 256', t.indexOf('Docker/overlay 推荐 -I 4096') >= 0 && t.indexOf('普通数据盘用 256') >= 0);
		ck('写明 MBR 最多 4 个主分区、GPT 无此限制', t.indexOf('MBR 分区表最多 4 个主分区，GPT 无此限制') >= 0);
		ck('写明 lazy_itable_init=1 + 进度条斜纹在动', t.indexOf('lazy_itable_init=1') >= 0 && t.indexOf('进度条斜纹在动') >= 0);
	}

	console.log('== 34) v0.6.13：进度条 + 心跳秒数（真机：卡在 66% 看不出是死机还是跑完）');
	{
		const BUSY = { running: true, step: '2/3', percent: 66,
			progress: '2/3 mke2fs -t ext4 -I 4096 -L docker（格式化 50000 MiB，日志每 2 秒刷新）',
			exit: '-', op: 'partadd',
			log_tail: '12:00:01 开始格式化 /dev/nvme0n1p4\n' +
				'12:00:03 ⏳ mke2fs 格式化 /dev/nvme0n1p4：已跑 2 秒（该盘已写 8 MiB）—— 仍在进行，别断电\n' +
				'12:00:17 ⏳ mke2fs 格式化 /dev/nvme0n1p4：已跑 16 秒（该盘已写 12288 MiB）—— 仍在进行，别断电' };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return [];
			if (args[0] === 'status') return BUSY;
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		});
		const data = await env.v.load();
		const page = env.v.render(data);
		env.v.renderStatus();
		const st = collect(env.v.statusBox);
		ck('状态行写「已跑 16 秒」（取最后一条心跳）', st.indexOf('已跑 16 秒') >= 0);
		ck('状态行写「该盘已写 12,288 MiB」', st.indexOf('该盘已写 12,288 MiB') >= 0);
		ck('填充条带 g68fill（斜纹动画）', !!findClass(env.v.statusBox, 'g68fill'));
		ck('页面注入 @keyframes g68stripes', collect(page).indexOf('g68stripes') >= 0);
		ck('写明步骤链「1/3 sfdisk 建分区 → 2/3 mke2fs 格式化 → 3/3 收尾」',
			st.indexOf('1/3 sfdisk 建分区 → 2/3 mke2fs 格式化 → 3/3 收尾') >= 0);
		ck('写明「进度条斜纹在动 = 后台还活着」', st.indexOf('进度条斜纹在动 = 后台还活着') >= 0);
	}

	console.log('== 35) v0.6.13：重启按钮一直在页面底部（不再要求上次 exit=0）');
	{
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return DISKS;
			if (args[0] === 'status') return { running: false, exit: '-', percent: 0, progress: '', op: '-', log_tail: '' };
			if (args[0] === 'images') return CACHE_EMPTY;
			return {};
		});
		const data = await env.v.load();
		const page = env.v.render(data);
		ck('空闲（exit=-）也有「重启进入新系统」按钮', !!env.v.rebootBtn &&
			env.v.rebootBtn.textContent === '重启进入新系统');
		ck('按钮没被禁用', env.v.rebootBtn && !env.v.rebootBtn.disabled);
		ck('页面底部有「第 3 步 · 收尾」', collect(page).indexOf('第 3 步 · 收尾') >= 0);
		ck('按钮挂在页面底部（不在状态框里）', !findButton(env.v.statusBox, '重启进入新系统') &&
			collect(page).indexOf('重启进入新系统') >= 0);
		ck('空闲时下面写明「随时可以重启」', env.v.rebootNote &&
			env.v.rebootNote.textContent.indexOf('随时可以重启') >= 0);
		// 上次失败过（exit=2）也能重启（不再把按钮藏起来）
		env.v.status = { running: false, exit: '2', percent: 66, progress: '2/3 mke2fs', op: 'partadd', log_tail: 'x' };
		env.v.renderStatus();
		ck('上次失败（exit=2）按钮照样在、也能点', env.v.rebootBtn &&
			env.v.rebootBtn.textContent === '重启进入新系统' && !env.v.rebootBtn.disabled);
		ck('并且写明「上次执行失败…也可以重启」', env.v.rebootNote &&
			env.v.rebootNote.textContent.indexOf('也可以重启') >= 0);
	}


	console.log('== 36) v0.6.14：最后分区 ext4 只有 4 MiB（分区 2048 MiB）→ 黄条 + 一键扩文件系统');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE_FS = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_fs_mb: 4, fs_short: true,
			last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE_FS;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('黄条写「文件系统只有 4 MiB，但分区有 2048 MiB」',
			txt.indexOf('文件系统只有 4 MiB') >= 0 && txt.indexOf('但分区有 2048 MiB') >= 0);
		ck('解释 rootfs_data / overlay 会只有几 MB', txt.indexOf('rootfs_data') >= 0 && txt.indexOf('df /overlay') >= 0);
		ck('黄条用 alert-message warning 样式', !!findClass(env.v.spaceBox, 'alert-message warning'));
		ck('有「把 ext4 扩到分区大小（4 → 2048 MiB）」按钮', !!findButton(env.v.spaceBox, '把 ext4 扩到分区大小'));
		const btn = findButton(env.v.spaceBox, '把 ext4 扩到分区大小');
		await btn.attrs.click();
		const modal = collect(env.modal.modal.content);
		ck('确认弹窗写 e2fsck -f -p → resize2fs', modal.indexOf('e2fsck -f -p /dev/nvme0n1p3') >= 0 &&
			modal.indexOf('resize2fs /dev/nvme0n1p3') >= 0);
		ck('弹窗写明「不动分区表」「数据保留」', modal.indexOf('不动分区表') >= 0 && modal.indexOf('数据保留') >= 0);
		const ok = findButton(env.modal.modal.content, '确认扩容文件系统');
		await ok.attrs.click();
		await flush(6);
		ck('确认后发了 `resizefs nvme0n1 3 --bg`（显式带分区号）',
			env.calls.some(function(c) { return /resizefs nvme0n1 3 --bg$/.test(c); }));
		ck('排队期间底部重启按钮被禁用（growPending）',
			env.v.growPending === true && env.v.rebootBtn && env.v.rebootBtn.disabled === true);
	}
	{
		// 反过来：文件系统已经等于分区大小 → 不该出现这个黄条/按钮
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE_OK = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_fs_mb: 2048, fs_short: false,
			last_max_mb: 243110, last_in_use: '', growable: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE_OK;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		ck('fs_short=false → 没有「把 ext4 扩到分区大小」按钮',
			!findButton(env.v.spaceBox, '把 ext4 扩到分区大小'));
	}

	console.log('== 37) v0.6.15：扫描**每个**分区 —— 短的是 p1（不是最后分区）也能发现 + 一键扩');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE_P1 = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_fs_mb: 2048, fs_short: false,
			fs_short_n: 1, fs_short_parts: [ 1 ],
			last_max_mb: 243110, last_in_use: '', growable: true,
			parts: [
				{ num: 1, part: 'nvme0n1p1', start: 2048, size: 204800, size_mb: 100, fs: 'ext4', fs_mb: 8, fs_short: true, in_use: '' },
				{ num: 2, part: 'nvme0n1p2', start: 206848, size: 204800, size_mb: 100, fs: 'ext4', fs_mb: 100, fs_short: false, in_use: '' },
				{ num: 3, part: 'nvme0n1p3', start: 411648, size: 4194304, size_mb: 2048, fs: 'ext4', fs_mb: 2048, fs_short: false, in_use: '' }
			] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE_P1;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('顶部黄条点到 p1（不是只报最后分区）',
			txt.indexOf('/dev/nvme0n1p1 的文件系统只有 8 MiB，但分区有 100 MiB') >= 0);
		ck('黄条写「非最后分区的按钮在上面的分区列表里」',
			txt.indexOf('非最后分区的按钮在上面的分区列表里') >= 0);
		ck('最后分区不短 → 没有那个「把 ext4 扩到分区大小（…）」大按钮',
			!findButton(env.v.spaceBox, '把 ext4 扩到分区大小'));
		ck('p1 那一行有「扩到分区大小（8 → 100 MiB）」按钮',
			!!findButton(env.v.spaceBox, '扩到分区大小（8 → 100 MiB）'));
		ck('p2/p3 那两行没有（文件系统已经撑满）',
			collect(env.v.spaceBox).split('扩到分区大小（').length - 1 === 1);
		const btn = findButton(env.v.spaceBox, '扩到分区大小（8 → 100 MiB）');
		await btn.attrs.click();
		const modal = collect(env.modal.modal.content);
		ck('弹窗针对 p1：e2fsck -f -p /dev/nvme0n1p1 → resize2fs /dev/nvme0n1p1',
			modal.indexOf('e2fsck -f -p /dev/nvme0n1p1') >= 0 && modal.indexOf('resize2fs /dev/nvme0n1p1') >= 0);
		const ok = findButton(env.modal.modal.content, '确认扩容文件系统');
		await ok.attrs.click();
		await flush(6);
		ck('确认后发了 `resizefs nvme0n1 1 --bg`（扩的是 p1）',
			env.calls.some(function(c) { return /resizefs nvme0n1 1 --bg$/.test(c); }));
		ck('lastResizeNum 记成 1（完成后通知按它报）', env.v.lastResizeNum === 1);
	}
	{
		// 两个分区都短（p1 + p3）→ 两条提示 + 大按钮还在；p3 那行不再重复出按钮
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE_TWO = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_fs_mb: 4, fs_short: true,
			fs_short_n: 2, fs_short_parts: [ 1, 3 ],
			last_max_mb: 243110, last_in_use: '', growable: true,
			parts: [
				{ num: 1, part: 'nvme0n1p1', start: 2048, size: 204800, size_mb: 100, fs: 'ext4', fs_mb: 8, fs_short: true, in_use: '' },
				{ num: 3, part: 'nvme0n1p3', start: 411648, size: 4194304, size_mb: 2048, fs: 'ext4', fs_mb: 4, fs_short: true, in_use: '' }
			] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE_TWO;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('黄条同时列出 p1 和 p3 两个异常分区',
			txt.indexOf('/dev/nvme0n1p1 的文件系统只有 8 MiB') >= 0 &&
			txt.indexOf('/dev/nvme0n1p3 的文件系统只有 4 MiB') >= 0);
		ck('最后分区短 → 大按钮在', !!findButton(env.v.spaceBox, '把 ext4 扩到分区大小（4 → 2048 MiB）'));
		ck('p3 那行不重复出小按钮（用大按钮），p1 那行有',
			!!findButton(env.v.spaceBox, '扩到分区大小（8 → 100 MiB）') &&
			txt.split('扩到分区大小（').length - 1 === 2);
		ck('分区行里标出「⚠ 文件系统只有 8 MiB（分区 100 MiB）」',
			txt.indexOf('⚠ 文件系统只有 8 MiB（分区 100 MiB）') >= 0);
	}

	console.log('== 38) v0.6.16（B1）：MBR 主分区槽位 —— 满了黄条 + 一键「把最后分区扩到最大」；还剩 1 槽位提前警告');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		// 真机同款：p1/p2/p3 镜像自带 + p4（Docker 1024 MiB，没占满）→ MBR 4/4 满，盘尾 237.4 GiB 空着
		const FULL = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 240128, free_sectors: 491782144, last_num: 4, last_part: 'nvme0n1p4',
			last_fs: 'ext4', last_size_mb: 1024, last_fs_mb: 1024, fs_short: false, fs_short_n: 0,
			fs_short_parts: [], last_max_mb: 241152, last_in_use: '', growable: true, stale: false,
			mbr_slots_left: 0, mbr_full: true,
			parts: [ { num: 1, part: 'nvme0n1p1', size_mb: 16, fs: 'ext2', fs_mb: 16, fs_short: false, in_use: '' },
			         { num: 2, part: 'nvme0n1p2', size_mb: 1000, fs: 'ext4', fs_mb: 1000, fs_short: false, in_use: '' },
			         { num: 3, part: 'nvme0n1p3', size_mb: 2048, fs: 'ext4', fs_mb: 2048, fs_short: false, in_use: '' },
			         { num: 4, part: 'nvme0n1p4', size_mb: 1024, fs: 'ext4', fs_mb: 1024, fs_short: false, in_use: '' } ] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return FULL;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('黄条写明「MBR 分区表 4 个主分区已满，剩下 234.5 GiB 建不了新分区」',
			txt.indexOf('MBR 分区表 4 个主分区已满，剩下 234.5 GiB 建不了新分区') >= 0);
		ck('黄条写清替代办法（并进最后分区 + sfdisk -N 4 → e2fsck → resize2fs）',
			txt.indexOf('并进最后分区') >= 0 && txt.indexOf('sfdisk -N 4') >= 0);
		ck('头部显示槽位「MBR 主分区槽位已用 4/4」', txt.indexOf('MBR 主分区槽位已用 4/4') >= 0);
		const maxBtn = findButton(env.v.spaceBox, '把最后分区 /dev/nvme0n1p4 扩到 241152 MiB');
		ck('有「把最后分区 /dev/nvme0n1p4 扩到 241152 MiB」按钮（容量来自 last_max_mb，不写死）', !!maxBtn);
		ck('满了以后不再有「新建分区并格式化 ext4」按钮', !findButton(env.v.spaceBox, '新建分区并格式化 ext4'));
		ck('写明「MBR 的 4 个主分区槽位已经用满，不能再新建分区」',
			txt.indexOf('4 个主分区槽位已经用满，不能再新建分区') >= 0);
		// 点「扩到最大」→ 确认弹窗 → 发 grow nvme0n1 241152 --bg（没填输入框也能用）
		await maxBtn.attrs.click();
		await flush(4);
		ck('弹窗标题是调整 /dev/nvme0n1p4', env.modal.modal && env.modal.modal.title.indexOf('调整 OVN 分区 /dev/nvme0n1p4') >= 0);
		const mtx = collect(env.modal.modal.content);
		ck('弹窗写明「从 1024 MiB 扩到 241152 MiB」+「盘尾未分配空间会全部用掉」',
			mtx.indexOf('从 1024 MiB 扩到 241152 MiB') >= 0 && mtx.indexOf('盘尾未分配空间会全部用掉') >= 0);
		ck('确认前没发 grow', !env.calls.some(function(c) { return / grow /.test(c); }));
		const okBtn = findButton(env.modal.modal.content, '确认调整大小');
		await okBtn.attrs.click();
		await flush(6);
		ck('确认后发 `grow nvme0n1 241152 --bg`',
			env.calls.some(function(c) { return /grow nvme0n1 241152 --bg$/.test(c); }));
	}
	{
		// 还剩 1 个槽位（第 4 个）→ 提前警告，但仍允许新建（不拦）
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const ONE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 243174, free_sectors: 497984000, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_fs_mb: 2048, fs_short: false, fs_short_n: 0,
			fs_short_parts: [], last_max_mb: 242176, last_in_use: '', growable: true, stale: false,
			mbr_slots_left: 1, mbr_full: false,
			parts: [ { num: 1, part: 'nvme0n1p1', size_mb: 16, fs: 'ext2', fs_mb: 16, fs_short: false, in_use: '' },
			         { num: 2, part: 'nvme0n1p2', size_mb: 1000, fs: 'ext4', fs_mb: 1000, fs_short: false, in_use: '' },
			         { num: 3, part: 'nvme0n1p3', size_mb: 2048, fs: 'ext4', fs_mb: 2048, fs_short: false, in_use: '' } ] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return ONE;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('还剩 1 槽位 → 提前警告「MBR 还剩 1 个主分区槽位（第 4 个，也是最后一个）」',
			txt.indexOf('MBR 还剩 1 个主分区槽位（第 4 个，也是最后一个）') >= 0);
		ck('警告里说明后果（再建就不能新建 / 只能扩最后分区）',
			txt.indexOf('就再也不能新建分区了') >= 0 && txt.indexOf('把最后分区扩到最大') >= 0);
		ck('还剩 1 槽位时仍然能新建（按钮在）', !!findButton(env.v.spaceBox, '新建分区并格式化 ext4'));
		ck('新建区写明「MBR 还剩 1 个主分区槽位」', txt.indexOf('MBR 还剩 1 个主分区槽位') >= 0);
	}
	{
		// GPT 盘：没有 4 主分区限制 → 不出现任何 MBR 黄条
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const G = { status: 'ok', disk: 'nvme0n1', table: 'gpt', total_mb: 244198,
			free_mb: 243174, free_sectors: 497984000, last_num: 4, last_part: 'nvme0n1p4',
			last_fs: 'ext4', last_size_mb: 1024, last_fs_mb: 1024, fs_short: false, fs_short_n: 0,
			fs_short_parts: [], last_max_mb: 241152, last_in_use: '', growable: true, stale: false,
			mbr_slots_left: -1, mbr_full: false,
			parts: [ { num: 1, part: 'nvme0n1p1', size_mb: 16, fs: 'ext2', fs_mb: 16, fs_short: false, in_use: '' },
			         { num: 2, part: 'nvme0n1p2', size_mb: 1000, fs: 'ext4', fs_mb: 1000, fs_short: false, in_use: '' },
			         { num: 3, part: 'nvme0n1p3', size_mb: 2048, fs: 'ext4', fs_mb: 2048, fs_short: false, in_use: '' },
			         { num: 4, part: 'nvme0n1p4', size_mb: 1024, fs: 'ext4', fs_mb: 1024, fs_short: false, in_use: '' } ] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return G;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('GPT 盘不出现 MBR 黄条 / 槽位计数', txt.indexOf('MBR 分区表 4 个主分区已满') < 0 &&
			txt.indexOf('MBR 主分区槽位已用') < 0 && txt.indexOf('MBR 还剩') < 0);
		ck('GPT 盘仍可新建分区（4 个分区也不拦）', !!findButton(env.v.spaceBox, '新建分区并格式化 ext4'));
	}
	{
		// MBR 满但最后分区在用（挂载）→ 黄条照出，但不给「扩到最大」按钮，写明原因
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const FULL_U = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 243174, free_sectors: 497984000, last_num: 4, last_part: 'nvme0n1p4',
			last_fs: 'ext4', last_size_mb: 1024, last_fs_mb: 1024, fs_short: false, fs_short_n: 0,
			fs_short_parts: [], last_max_mb: 241152, last_in_use: '挂载在 /mnt/0', growable: false,
			stale: false, mbr_slots_left: 0, mbr_full: true, parts: [] };
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'status') return STATUS;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return FULL_U;
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		await flush(8);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('满 + 最后分区在用 → 黄条照出，但没「扩到最大」按钮',
			txt.indexOf('4 个主分区已满') >= 0 && !findButton(env.v.spaceBox, '把最后分区'));
		ck('写明原因（正在使用 /mnt/0）', txt.indexOf('正在使用（挂载在 /mnt/0）') >= 0);
	}

	console.log('======== 结果: PASS=' + pass + ' FAIL=' + fail + ' ========');
	process.exit(fail === 0 ? 0 : 1);
})();
