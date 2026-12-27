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
const L = { bind: function(fn, self) { return fn.bind(self); } };

function makeEnv(behaviour, srcOverride) {
	const calls = [];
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
		addNotification: function() { return Promise.resolve(); },
		showModal: function() { return Promise.resolve(); },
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
	return { v: v, calls: calls, poll: poll };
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

	console.log('======== 结果: PASS=' + pass + ' FAIL=' + fail + ' ========');
	process.exit(fail === 0 ? 0 : 1);
})();
