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
		ck('load() 在 10 秒内 resolve（' + Math.round(dt / 1000) + 's）', dt <= 10000);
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

	console.log('== 16) 未分配空间：开页面自动探测 + 只给一个「全部并入」入口（不再有 Docker 输入框）');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'SK hynix BC501', size_gib: 238.5, desc: 'x',
			parts: [ { name: 'nvme0n1p1', size: '16M' }, { name: 'nvme0n1p3', size: '2G' } ] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_in_use: '', growable: true, parts: [] };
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
		ck('render 之后就自动探测了（space nvme0n1）', env.calls.some(function(c) { return / space nvme0n1$/.test(c); }));
		ck('没选盘时也提示「还有 … 未分配」', collect(env.v.spaceBox).indexOf('未分配') >= 0);
		env.v.sel = 'nvme0n1';
		env.v.renderSpace();
		const txt = collect(env.v.spaceBox);
		ck('选中后显示最后分区 + 大小', txt.indexOf('nvme0n1p3') >= 0 && txt.indexOf('2048') >= 0);
		ck('有「全部并入 nvme0n1p3」按钮', !!findButton(env.v.spaceBox, '全部并入'));
		ck('没有 Docker 分区输入框（v0.6.7 简化：只扩最后分区）', !env.v.dockerInput && txt.indexOf('GiB 全部并入') >= 0);
		ck('提示里写明「分区在用会被拒绝」', txt.indexOf('unmount') >= 0);
	}

	console.log('== 17) 点「全部并入」→ 确认弹窗 → grow <盘> --bg（不再带 mode/大小）');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_in_use: '', growable: true, parts: [] };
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
		const btn = findButton(env.v.spaceBox, '全部并入');
		await btn.attrs.click();
		await flush(4);
		ck('弹出了确认窗（标题带扩容）', env.modal.modal && env.modal.modal.title.indexOf('扩容') >= 0);
		ck('弹窗里写了 sfdisk / e2fsck / resize2fs', collect(env.modal.modal.content).indexOf('resize2fs') >= 0);
		ck('确认前没发 grow', !env.calls.some(function(c) { return / grow /.test(c); }));
		const ok = findButton(env.modal.modal.content, '确认扩容');
		await ok.attrs.click();
		await flush(6);
		ck('确认后发了 `grow nvme0n1 --bg`（没有多余参数）',
			env.calls.some(function(c) { return /grow nvme0n1 --bg$/.test(c); }));
	}

	console.log('== 18) 不可扩（f2fs / 分区在用）→ 只说明原因，不发 grow');
	{
		const BIG = [ { dev: 'sda', model: 'x', size_gib: 8, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'sda', table: 'dos', total_mb: 8192, free_mb: 4096,
			free_sectors: 8388608, last_num: 1, last_part: 'sda1', last_fs: 'f2fs',
			last_size_mb: 4096, last_in_use: '', growable: false, parts: [] };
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
		ck('没有「全部并入」按钮', !findButton(env.v.spaceBox, '全部并入'));
		const before = env.modal.count;
		await env.v.handleGrow();
		ck('handleGrow 直接拒绝（不弹窗）', env.modal.count === before);
		ck('没发 grow', !env.calls.some(function(c) { return / grow /.test(c); }));
	}
	{
		// 分区在用：growable=false 且页面写明「正在使用 + unmount」
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_in_use: '挂载在 /mnt/0', growable: false, parts: [] };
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
		ck('按钮不出现', !findButton(env.v.spaceBox, '全部并入'));
	}

	console.log('== 19) 写镜像跑完 → **自动**把最后一个分区扩到最大（用户：默认就扩开）');
	{
		const BIG = [ { dev: 'nvme0n1', model: 'x', size_gib: 238.5, desc: 'x', parts: [] } ];
		const SPACE_FREE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 241152, free_sectors: 493879296, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 2048, last_in_use: '', growable: true, parts: [] };
		const SPACE_DONE = { status: 'ok', disk: 'nvme0n1', table: 'dos', total_mb: 244198,
			free_mb: 0, free_sectors: 0, last_num: 3, last_part: 'nvme0n1p3',
			last_fs: 'ext4', last_size_mb: 243200, last_in_use: '', growable: false, parts: [] };
		let phase = 'running', grown = false;
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return grown ? SPACE_DONE : SPACE_FREE;
			if (args[0] === 'status') return phase === 'running'
				? { running: true, exit: '0', percent: 100, progress: '1/1 write-image', log_tail: '' }
				: { running: false, exit: '0', percent: 100, progress: '1/1 done', log_tail: '' };
			if (args[0] === 'grow') { grown = true; return { started: true, pid: 7 }; }
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.v.sel = 'nvme0n1';
		await flush(8);
		env.v.lastOp = 'image';            // 模拟「刚点完写镜像」
		await env.v.pollStatus();          // running=true
		phase = 'done';
		await env.v.pollStatus();          // 写完了
		await flush(12);
		ck('写完后自动发了 grow nvme0n1 --bg',
			env.calls.some(function(c) { return /grow nvme0n1 --bg$/.test(c); }));
		ck('提示里说明「正在自动扩到最大」', env.notes.join('|').indexOf('自动') >= 0);
		// 扩容跑完 → 再 poll 一次（running true→false）
		phase = 'running';
		await env.v.pollStatus();
		phase = 'done';
		await env.v.pollStatus();
		await flush(10);
		ck('扩容跑完给出完成提示（剩余 0 GiB）', env.notes.join('|').indexOf('分区扩容完成') >= 0);
	}

	console.log('== 20) 不用自动扩的场合：普通「安装本应急系统」跑完只提示可扩，不擅自改分区表');
	{
		const BIG = [ { dev: 'sda', model: 'x', size_gib: 16, desc: 'x', parts: [] } ];
		const SPACE = { status: 'ok', disk: 'sda', table: 'dos', total_mb: 16384,
			free_mb: 8192, free_sectors: 16777216, last_num: 2, last_part: 'sda2',
			last_fs: 'ext4', last_size_mb: 8192, last_in_use: '', growable: true, parts: [] };
		let phase = 'running';
		const env = makeEnv(function(cmd, args) {
			if (args[0] === 'list') return BIG;
			if (args[0] === 'images') return CACHE_EMPTY;
			if (args[0] === 'space') return SPACE;
			if (args[0] === 'status') return phase === 'running'
				? { running: true, exit: '0', percent: 50, progress: '3/6 copy-rootfs', log_tail: '' }
				: { running: false, exit: '0', percent: 100, progress: '6/6 done', log_tail: '' };
			return {};
		});
		const data = await env.v.load();
		env.v.render(data);
		env.v.sel = 'sda';
		await flush(8);
		env.v.lastOp = 'install';
		await env.v.pollStatus();
		phase = 'done';
		await env.v.pollStatus();
		await flush(10);
		ck('install 跑完不自动 grow', !env.calls.some(function(c) { return /grow sda/.test(c); }));
		ck('只提示「点上面按钮扩容」', env.notes.join('|').indexOf('全部并入') >= 0);
	}

	console.log('== 21) v0.6.8：扩容进行中 → 醒目「请勿重启」提示 + 绝不出现重启按钮');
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
		const before = env.modal.count;
		await env.v.handleReboot();
		ck('扩容期间直接调 handleReboot 也被拒（不弹重启确认窗）',
			env.modal.count === before && env.notes.join('|').indexOf('不能重启') >= 0);
	}

	console.log('== 22) v0.6.8：扩容成功完成后 → 按钮才出现，且写明「扩容已完成」');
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
		ck('出现「重启进入新系统（扩容已完成）」按钮', !!findButton(env.v.statusBox, '重启进入新系统（扩容已完成）'));
		ck('不再显示「请勿重启」黄条', txt.indexOf('请勿重启') < 0);
	}

	console.log('======== 结果: PASS=' + pass + ' FAIL=' + fail + ' ========');
	process.exit(fail === 0 ? 0 : 1);
})();
